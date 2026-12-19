defmodule Amqhora.DB do
  @moduledoc false
  # A thin layer over Exqlite.Sqlite3: every call raises Amqhora.SQLiteError
  # on an error of SQLite, so that the operations read as a list of checks.
  # Parameters: nil, integers, booleans (1 and 0), floats, binaries as TEXT
  # and {:blob, binary} as BLOB. Rows come back as lists; TEXT and BLOB are
  # both binaries, so queries that must tell them apart select typeof().
  #
  # Prepared statements are cached per connection in the process dictionary
  # of the process that owns the connection (the container's server).
  #
  # For the tests of rollback, a function of the SQL text under the key
  # :amqhora_fault in that process dictionary makes a statement fail with
  # an SQLiteError when it returns true (test/faults_test.exs).

  alias Exqlite.Sqlite3
  alias Amqhora.SQLiteError

  @cache_limit 256

  @type conn :: reference()
  @type param :: nil | integer() | boolean() | float() | binary() | {:blob, binary()}

  @doc """
  Opens a connection as `Exqlite.Sqlite3.open/2` does and, unless
  `harden: false`, hardens it at once (`harden!/1`).
  """
  @spec open(String.t(), keyword()) :: {:ok, conn()} | {:error, term()}
  def open(path, opts) do
    {harden, opts} = Keyword.pop(opts, :harden, true)

    with {:ok, conn} <- Sqlite3.open(path, opts) do
      try do
        if harden, do: harden!(conn)
        {:ok, conn}
      rescue
        e in SQLiteError ->
          Sqlite3.close(conn)
          {:error, e.message}
      end
    end
  end

  @doc """
  Loads the extension of c_src/amqhora_sqlite.c into a connection:
  SQLITE_DBCONFIG_DEFENSIVE and sqlite3_limit (R10), double-quoted string
  literals as in SQLite's default build. Loading is switched on for that
  one statement only. The statement reads the schema, so a file that is no
  database, or whose schema is damaged, fails here (SQLiteError); `open`
  of a container hardens after it read the header, so that it reports
  such a file in the order of SPECIFICATION 5's flowchart.
  """
  @spec harden!(conn()) :: :ok
  def harden!(conn) do
    sql = "SELECT load_extension('#{String.replace(extension(), "'", "''")}')"
    :ok = Sqlite3.enable_load_extension(conn, true)
    loaded = Sqlite3.execute(conn, sql)
    :ok = Sqlite3.enable_load_extension(conn, false)

    case loaded do
      :ok -> :ok
      {:error, reason} -> raise SQLiteError, message: to_string(reason), statement: sql
    end
  end

  @doc """
  The path of the extension every connection loads, as load_extension takes
  it: the file's full name. The Makefile builds it as `amqhora_sqlite.so` on
  every platform, and SQLite tries the path as given before it appends its
  platform's suffix (`.dylib` on macOS), so the full name loads everywhere.
  """
  @spec extension() :: String.t()
  def extension, do: :amqhora |> :code.priv_dir() |> Path.join("amqhora_sqlite.so") |> to_string()

  @doc "Runs SQL without parameters, also several statements."
  @spec exec!(conn(), String.t()) :: :ok
  def exec!(conn, sql) do
    fault!(sql)

    case Sqlite3.execute(conn, sql) do
      :ok -> :ok
      {:error, reason} -> raise SQLiteError, message: to_string(reason), statement: sql
    end
  end

  @doc "All rows of a query."
  @spec all!(conn(), String.t(), [param()]) :: [list()]
  def all!(conn, sql, params \\ []) do
    stmt = statement!(conn, sql, params)

    try do
      fetch(conn, stmt, sql, [])
    after
      Sqlite3.reset(stmt)
    end
  end

  @doc "The first row of a query, or nil."
  @spec one!(conn(), String.t(), [param()]) :: list() | nil
  def one!(conn, sql, params \\ []) do
    stmt = statement!(conn, sql, params)

    try do
      case Sqlite3.step(conn, stmt) do
        {:row, row} -> row
        :done -> nil
        :busy -> raise SQLiteError, message: "database is locked", statement: sql
        {:error, reason} -> raise SQLiteError, message: to_string(reason), statement: sql
      end
    after
      Sqlite3.reset(stmt)
    end
  end

  @doc "The first column of the first row, or nil."
  @spec value!(conn(), String.t(), [param()]) :: term()
  def value!(conn, sql, params \\ []) do
    case one!(conn, sql, params) do
      [v | _] -> v
      nil -> nil
    end
  end

  @doc "Whether a query that selects a boolean gives true."
  @spec flag!(conn(), String.t(), [param()]) :: boolean()
  def flag!(conn, sql, params \\ []), do: value!(conn, sql, params) == 1

  @doc "Runs a statement that returns no rows; returns the number of rows it changed."
  @spec run!(conn(), String.t(), [param()]) :: non_neg_integer()
  def run!(conn, sql, params \\ []) do
    stmt = statement!(conn, sql, params)

    try do
      drain(conn, stmt, sql)
    after
      Sqlite3.reset(stmt)
    end

    {:ok, n} = Sqlite3.changes(conn)
    n
  end

  @doc "Forgets the cached statements of a connection (before closing it)."
  @spec forget(conn()) :: :ok
  def forget(conn) do
    case Process.get({__MODULE__, conn}) do
      nil ->
        :ok

      cache ->
        Enum.each(cache, fn {_sql, stmt} -> Sqlite3.release(conn, stmt) end)
        Process.delete({__MODULE__, conn})
        :ok
    end
  end

  defp drain(conn, stmt, sql) do
    case Sqlite3.step(conn, stmt) do
      {:row, _} -> drain(conn, stmt, sql)
      :done -> :ok
      :busy -> raise SQLiteError, message: "database is locked", statement: sql
      {:error, reason} -> raise SQLiteError, message: to_string(reason), statement: sql
    end
  end

  defp fetch(conn, stmt, sql, acc) do
    case Sqlite3.multi_step(conn, stmt, 256) do
      {:rows, rows} -> fetch(conn, stmt, sql, [rows | acc])
      {:done, rows} -> [rows | acc] |> Enum.reverse() |> Enum.concat()
      :busy -> raise SQLiteError, message: "database is locked", statement: sql
      {:error, reason} -> raise SQLiteError, message: to_string(reason), statement: sql
    end
  end

  defp fault!(sql) do
    case Process.get(:amqhora_fault) do
      nil -> :ok
      fault -> if fault.(sql), do: raise(SQLiteError, message: "injected fault", statement: sql)
    end
  end

  defp statement!(conn, sql, params) do
    fault!(sql)
    key = {__MODULE__, conn}
    cache = Process.get(key) || %{}

    stmt =
      case cache do
        %{^sql => stmt} ->
          stmt

        _ ->
          stmt =
            case Sqlite3.prepare(conn, sql) do
              {:ok, stmt} -> stmt
              {:error, reason} -> raise SQLiteError, message: to_string(reason), statement: sql
            end

          cache = if map_size(cache) >= @cache_limit, do: release_all(conn, cache), else: cache
          Process.put(key, Map.put(cache, sql, stmt))
          stmt
      end

    bind!(stmt, sql, params)
    stmt
  end

  defp release_all(conn, cache) do
    Enum.each(cache, fn {_sql, stmt} -> Sqlite3.release(conn, stmt) end)
    %{}
  end

  defp bind!(stmt, sql, params) do
    :ok = Sqlite3.reset(stmt)
    count = Sqlite3.bind_parameter_count(stmt)

    if count != length(params) do
      raise ArgumentError, "#{sql}: expected #{count} parameters, got #{length(params)}"
    end

    params
    |> Enum.with_index(1)
    |> Enum.each(fn {param, i} -> bind_one(stmt, i, param, sql) end)
  end

  # exqlite's bind functions raise on an error of SQLite
  defp bind_one(stmt, i, param, _sql) do
    case param do
      nil -> Sqlite3.bind_null(stmt, i)
      true -> Sqlite3.bind_integer(stmt, i, 1)
      false -> Sqlite3.bind_integer(stmt, i, 0)
      n when is_integer(n) -> Sqlite3.bind_integer(stmt, i, n)
      f when is_float(f) -> Sqlite3.bind_float(stmt, i, f)
      b when is_binary(b) -> Sqlite3.bind_text(stmt, i, b)
      {:blob, b} when is_binary(b) -> Sqlite3.bind_blob(stmt, i, b)
    end
  end
end

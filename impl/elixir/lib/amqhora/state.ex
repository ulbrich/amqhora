defmodule Amqhora.State do
  @moduledoc false
  # What a container's process holds: the connection, the sources of time,
  # IDs and random bytes, and what the format records (Info). Opening and
  # creating (rules R5, R8–R10), closing (R6), transactions and the helpers
  # every operation shares. The data key, which unlock and lock change,
  # lives in the process dictionary of the container's process (key/0).

  alias Amqhora.{DB, Error, ID, Info, Schema}

  @application_id 0x414D5131
  @schema_version 1
  @format_version "1.0"
  @package_version "0.1.0-dev.1"
  @default_chunk_size 4 * 1024 * 1024
  @max_chunk_size 64 * 1024 * 1024
  # the largest time a container may record, in ms (what Dart's DateTime covers)
  @max_time 8_640_000_000_000_000

  defstruct [
    :conn,
    :path,
    :clock,
    :ids,
    :random,
    :info,
    argon_memory: 64 * 1024,
    argon_passes: 3,
    read_only: false,
    full_sync: false,
    wal_on_close: false
  ]

  @type t :: %__MODULE__{}

  def application_id, do: @application_id
  def schema_version, do: @schema_version
  def format_version, do: @format_version
  def package_version, do: @package_version
  def default_chunk_size, do: @default_chunk_size
  def max_chunk_size, do: @max_chunk_size

  # --- sources ---

  @doc "The time of the container's clock, Unix ms."
  def now(%__MODULE__{clock: clock}), do: clock.()

  @doc "The next ID of the container's ID source."
  def next_id(%__MODULE__{ids: ids}) do
    case ids.() do
      <<_::128>> = id -> id
      other -> raise ArgumentError, "the ID source gave #{inspect(other)}, not 16 bytes"
    end
  end

  @doc "n bytes of the container's random source."
  def random(%__MODULE__{random: random}, n) do
    case random.(n) do
      bytes when byte_size(bytes) == n -> bytes
      other -> raise ArgumentError, "the random source gave #{inspect(other)}, not #{n} bytes"
    end
  end

  # --- the data key (process dictionary of the container's process) ---

  def key, do: Process.get(:amqhora_key)
  def put_key(key), do: Process.put(:amqhora_key, key)

  # --- create, open, close ---

  @doc false
  def default_sources(clock \\ fn -> System.os_time(:millisecond) end) do
    # UUIDv7 of the container's clock, also of one a test fixed
    ids = fn ->
      id = ID.uuid_v7(clock.(), Process.get(:amqhora_last_id))
      Process.put(:amqhora_last_id, id)
      id
    end

    %{clock: clock, ids: ids, random: &:crypto.strong_rand_bytes/1}
  end

  @doc "Creates a container at path (\":memory:\" for one in memory); raises on failure."
  def create!(path, opts) do
    chunk_size = Keyword.get(opts, :chunk_size, @default_chunk_size)
    created_by = Keyword.get(opts, :created_by, "amqhora-elixir " <> @package_version)
    document_type = Keyword.get(opts, :document_type)

    unless is_integer(chunk_size) and chunk_size in 1..@max_chunk_size do
      raise ArgumentError, "chunk size #{inspect(chunk_size)} is not between 1 and #{@max_chunk_size}"
    end

    unless Amqhora.Validation.valid_text?(created_by, 1024) and is_binary(created_by) do
      raise ArgumentError, "created-by is longer than 1024 bytes or not valid UTF-8"
    end

    unless document_type == nil or Amqhora.Validation.valid_media_type?(document_type) do
      raise ArgumentError, "document type #{inspect(document_type)} is not a media type"
    end

    memory? = path == ":memory:"

    unless memory? do
      case File.open(path, [:write, :exclusive]) do
        {:ok, f} -> File.close(f)
        {:error, reason} -> raise File.Error, reason: reason, action: "create", path: path
      end
    end

    try do
      st = connect!(path, [create: true] ++ opts)

      try do
        initialize!(st, chunk_size, created_by, document_type)
      rescue
        e ->
          close_connection(st)
          reraise e, __STACKTRACE__
      end
    rescue
      e ->
        unless memory? do
          for f <- [path, path <> "-journal", path <> "-wal", path <> "-shm"], do: File.rm(f)
        end

        reraise e, __STACKTRACE__
    end
  end

  @doc "Opens the container at path; raises on failure."
  def open!(path, opts) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} -> fail!(:not_a_container, "#{path} is a directory")
      {:ok, _} -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "open", path: path
    end

    st = connect!(path, opts)

    try do
      info = check_container!(st)
      %{st | info: info, wal_on_close: not st.read_only}
    rescue
      e in Amqhora.SQLiteError ->
        close_connection(st)

        if String.contains?(e.message, "malformed"),
          do: fail!(:corrupt, "SQLite finds damage: " <> e.message),
          else: reraise(e, __STACKTRACE__)

      e ->
        close_connection(st)
        reraise e, __STACKTRACE__
    end
  end

  defp connect!(path, opts) do
    # Amqhora.Testing's option for the tests of rollback (Amqhora.DB)
    if fault = Keyword.get(opts, :fault), do: Process.put(:amqhora_fault, fault)
    read_only = Keyword.get(opts, :read_only, false)
    full_sync = Keyword.get(opts, :full_sync, false)
    memory? = path == ":memory:"
    abs = if memory?, do: nil, else: Path.expand(path)
    mode = if read_only, do: [:readonly], else: [:readwrite]
    mode = if memory?, do: [:readwrite, :create], else: mode

    # a new container is hardened at once, an existing one after its
    # header was read (check_container!)
    conn =
      case DB.open(if(memory?, do: ":memory:", else: abs), mode: mode, harden: Keyword.get(opts, :create, false)) do
        {:ok, conn} -> conn
        {:error, reason} -> raise Amqhora.SQLiteError, message: to_string(reason)
      end

    defaults = if clock = Keyword.get(opts, :clock), do: default_sources(clock), else: default_sources()
    sources = Map.merge(defaults, Map.new(Keyword.take(opts, [:clock, :ids, :random])))
    {argon_memory, argon_passes} = Keyword.get(opts, :argon2, {64 * 1024, 3})

    unless Amqhora.KdfParams.valid_cost?(argon_memory, argon_passes) do
      raise ArgumentError, "the Argon2id cost is 8 KiB to 1 GiB and 1 to 16 passes"
    end

    st = %__MODULE__{
      conn: conn,
      path: abs,
      clock: sources.clock,
      ids: sources.ids,
      random: sources.random,
      argon_memory: argon_memory,
      argon_passes: argon_passes,
      read_only: read_only,
      full_sync: full_sync
    }

    # Settings every connection needs; SQLite does not store them in the
    # file. DB.open set SQLITE_DBCONFIG_DEFENSIVE and sqlite3_limit (R10);
    # as in the Kotlin library, the connection also takes the rest of what
    # SQLite's guide for untrusted files recommends: cell_size_check and no
    # memory mapping.
    pragmas =
      [
        "foreign_keys = ON",
        "trusted_schema = OFF",
        "secure_delete = ON",
        "busy_timeout = 5000",
        "cell_size_check = ON",
        "mmap_size = 0"
      ] ++
        if(full_sync, do: ["fullfsync = ON", "checkpoint_fullfsync = ON"], else: []) ++
        if read_only, do: ["query_only = ON"], else: []

    try do
      Enum.each(pragmas, &DB.exec!(conn, "PRAGMA " <> &1))
      st
    rescue
      e ->
        Exqlite.Sqlite3.close(conn)
        reraise e, __STACKTRACE__
    end
  end

  defp initialize!(st, chunk_size, created_by, document_type) do
    if DB.value!(st.conn, "SELECT count(*) FROM sqlite_schema") != 0 do
      raise ArgumentError, "a new container needs an empty database"
    end

    now = now(st)

    meta =
      %{
        "format" => "amqhora",
        "format_version" => @format_version,
        "min_reader_version" => @format_version,
        "container_id" => ID.to_string(next_id(st)),
        "created_at" => Integer.to_string(now),
        "created_by" => created_by,
        "chunk_size" => Integer.to_string(chunk_size)
      }
      |> then(&if document_type, do: Map.put(&1, "document_type", document_type), else: &1)

    # no effect inside a transaction, so before it; the schema repeats it
    DB.exec!(st.conn, "PRAGMA auto_vacuum = INCREMENTAL")

    if DB.value!(st.conn, "PRAGMA auto_vacuum") != 2 do
      raise Amqhora.SQLiteError, message: "auto_vacuum is not incremental"
    end

    write(st, fn ->
      DB.exec!(st.conn, Schema.sql())

      meta
      |> Enum.sort()
      |> Enum.each(fn {k, v} -> DB.run!(st.conn, "INSERT INTO meta (key, value) VALUES (?, ?)", [k, v]) end)

      DB.run!(
        st.conn,
        "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES (?, NULL, 'root', '', ?, ?, ?)",
        [{:blob, ID.root()}, now, now, now]
      )
    end)

    %{st | info: read_info!(meta), wal_on_close: st.path != nil}
  end

  # checks that the database is a container this library can read, in the
  # order of SPECIFICATION 5's flowchart, and returns its Info
  defp check_container!(st) do
    app_id =
      try do
        DB.value!(st.conn, "PRAGMA application_id")
      rescue
        e in Amqhora.SQLiteError ->
          if String.contains?(e.message, "not a database"),
            do: fail!(:not_a_container, "not a database"),
            else: reraise(e, __STACKTRACE__)
      end

    if app_id != @application_id, do: fail!(:not_a_container, "wrong application ID #{app_id}")
    version = DB.value!(st.conn, "PRAGMA user_version")

    cond do
      version > @schema_version -> fail!(:unsupported_version, "schema version #{version} is newer than 1")
      version != @schema_version -> fail!(:not_a_container, "unknown schema version #{version}")
      true -> :ok
    end

    DB.harden!(st.conn)
    Schema.check!(st.conn)
    quick_check!(st.conn)
    meta = read_meta!(st.conn)
    info = read_info!(meta)

    if compare_versions(info.min_reader_version, @format_version) == :gt do
      fail!(:unsupported_version, "the container needs a reader for version #{info.min_reader_version}")
    end

    info
  end

  @doc false
  # PRAGMA quick_check, table by table if the file has a virtual table
  def quick_check!(conn) do
    for q <- integrity_checks(conn, "quick_check") do
      case DB.value!(conn, q) do
        "ok" -> :ok
        other -> fail!(:corrupt, "PRAGMA quick_check: #{other}")
      end
    end

    :ok
  end

  @doc false
  def integrity_checks(conn, pragma) do
    virtual =
      DB.flag!(
        conn,
        "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'table' AND sql LIKE 'create virtual%')"
      )

    if virtual do
      names =
        DB.all!(
          conn,
          "SELECT name FROM sqlite_schema WHERE type = 'table' AND sql NOT LIKE 'create virtual%' ORDER BY name"
        )

      [
        "PRAGMA #{pragma}(sqlite_schema)"
        | Enum.map(names, fn [n] -> "PRAGMA #{pragma}(\"#{String.replace(n, "\"", "\"\"")}\")" end)
      ]
    else
      ["PRAGMA " <> pragma]
    end
  end

  defp read_meta!(conn) do
    rows = DB.all!(conn, "SELECT key, value FROM meta")

    Enum.reduce(rows, %{}, fn [k, v], acc ->
      if String.valid?(k) and String.valid?(v),
        do: Map.put(acc, k, v),
        else: fail!(:not_a_container, "meta has text that is not valid UTF-8")
    end)
  end

  defp read_info!(meta) do
    broken = fn key -> fail!(:not_a_container, "meta.#{key} is missing or malformed") end
    if meta["format"] != "amqhora", do: broken.("format")
    format_version = meta["format_version"]
    if not version?(format_version), do: broken.("format_version")
    min_reader = Map.get(meta, "min_reader_version", format_version)
    if not version?(min_reader), do: broken.("min_reader_version")

    container_id =
      case ID.parse(meta["container_id"] || "") do
        {:ok, id} -> id
        :error -> broken.("container_id")
      end

    created_at = meta["created_at"] || ""
    if not Regex.match?(~r/\A-?[0-9]+\z/, created_at), do: broken.("created_at")
    created = String.to_integer(created_at)
    if created > @max_time or created < -@max_time, do: broken.("created_at")
    chunk = meta["chunk_size"] || ""
    if not Regex.match?(~r/\A[0-9]+\z/, chunk), do: broken.("chunk_size")
    chunk_size = String.to_integer(chunk)
    if chunk_size < 1 or chunk_size > @max_chunk_size, do: broken.("chunk_size")

    %Info{
      container_id: container_id,
      format_version: format_version,
      min_reader_version: min_reader,
      created_at: created,
      created_by: meta["created_by"] || "",
      document_type: meta["document_type"],
      chunk_size: chunk_size
    }
  end

  defp version?(v), do: is_binary(v) and Regex.match?(~r/\A[0-9]+(\.[0-9]+)*\z/, v)

  @doc false
  def compare_versions(a, b) do
    pa = String.split(a, ".")
    pb = String.split(b, ".")
    n = max(length(pa), length(pb))
    pad = fn l -> l ++ List.duplicate("", n - length(l)) end

    Enum.zip(pad.(pa), pad.(pb))
    |> Enum.reduce_while(:eq, fn {x, y}, _ ->
      x = String.trim_leading(x, "0")
      y = String.trim_leading(y, "0")

      cond do
        byte_size(x) != byte_size(y) -> {:halt, if(byte_size(x) > byte_size(y), do: :gt, else: :lt)}
        x > y -> {:halt, :gt}
        x < y -> {:halt, :lt}
        true -> {:cont, :eq}
      end
    end)
  end

  @doc "Closes the connection and switches a file in WAL mode back (R6)."
  def close(%__MODULE__{} = st) do
    put_key(nil)
    Amqhora.Search.close_index()
    close_connection(st)
    if st.wal_on_close and st.path, do: switch_from_wal(st.path)
    :ok
  end

  defp close_connection(st) do
    DB.forget(st.conn)
    Exqlite.Sqlite3.close(st.conn)
  end

  # switches the file back from WAL to DELETE if no other connection has
  # it open; never waits
  defp switch_from_wal(path) do
    case DB.open(path, mode: [:readwrite]) do
      {:ok, conn} ->
        try do
          if String.downcase(to_string(DB.value!(conn, "PRAGMA journal_mode"))) == "wal" do
            DB.value!(conn, "PRAGMA journal_mode = DELETE")
          end
        rescue
          _ -> :ok
        after
          Exqlite.Sqlite3.close(conn)
        end

      _ ->
        :ok
    end
  end

  # --- transactions ---

  @doc "Runs fun in a write transaction (BEGIN IMMEDIATE); rolls back if it raises."
  def write(%__MODULE__{} = st, fun), do: transaction(st, "BEGIN IMMEDIATE", fun)

  @doc """
  Fails as SQLite refuses a write on a read-only connection, for writes
  that do not start with a write transaction (a streamed write, import).
  """
  def refuse_read_only!(%__MODULE__{read_only: read_only}) do
    if Process.get(:amqhora_reading), do: raise(ArgumentError, "a read transaction cannot write")
    if read_only, do: raise(Amqhora.SQLiteError, message: "attempt to write a readonly database")
    :ok
  end

  @doc """
  Runs fun in one read transaction in which the calls of the container
  from fun run (Amqhora.read_transaction/2); returns fun's result.
  """
  def read_transaction(%__MODULE__{} = st, fun) do
    if Process.get(:amqhora_reading) do
      fun.()
    else
      read(st, fn ->
        Process.put(:amqhora_reading, st)

        try do
          fun.()
        after
          Process.delete(:amqhora_reading)
        end
      end)
    end
  end

  @doc "Runs fun in a read transaction, so that it sees one state."
  def read(%__MODULE__{} = st, fun), do: transaction(st, "BEGIN DEFERRED", fun)

  defp transaction(st, begin, fun) do
    if Process.get(:amqhora_reading),
      do: in_read_transaction(begin, fun),
      else: new_transaction(st, begin, fun)
  end

  defp in_read_transaction("BEGIN IMMEDIATE", _fun), do: raise(ArgumentError, "a read transaction cannot write")
  defp in_read_transaction(_begin, fun), do: fun.()

  defp new_transaction(st, begin, fun) do
    DB.exec!(st.conn, begin)

    try do
      drop_stale_key(st)
      result = fun.()
      DB.exec!(st.conn, "COMMIT")
      result
    rescue
      e ->
        rollback(st)
        reraise e, __STACKTRACE__
    catch
      kind, reason ->
        rollback(st)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp rollback(st) do
    case Exqlite.Sqlite3.transaction_status(st.conn) do
      {:ok, :transaction} -> Exqlite.Sqlite3.execute(st.conn, "ROLLBACK")
      _ -> :ok
    end
  end

  @doc false
  # forgets the data key if no wrapping holds it any more (another
  # connection rekeyed, SPECIFICATION 2.11)
  def drop_stale_key(st) do
    case key() do
      nil ->
        :ok

      %{key_id: key_id} ->
        unless DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)", [{:blob, key_id}]) do
          put_key(nil)
        end
    end
  end

  # --- checks ---

  @doc "Raises an Amqhora.Error with code."
  @spec fail!(Error.code(), String.t()) :: no_return()
  def fail!(code, message \\ ""), do: raise(Error.new(code, message))

  @doc "A check: raises an Amqhora.Error with code unless ok."
  def ensure!(ok, code, message \\ "") do
    if ok, do: :ok, else: fail!(code, message)
  end

  @doc "ID_TAKEN, HARD_DELETED: the checks of a new ID."
  def check_new_id!(st, id) do
    ensure!(not id_used?(st, id), :id_taken, "ID #{ID.hex(id)} is in use")
    ensure!(not id_buried?(st, id), :hard_deleted, "ID #{ID.hex(id)} was hard-deleted")
  end

  def id_used?(st, id) do
    DB.flag!(
      st.conn,
      "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) " <>
        "OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)",
      [{:blob, id}]
    )
  end

  def id_buried?(st, id), do: DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)", [{:blob, id}])

  @doc "NOT_ENCRYPTED, LOCKED: the data key is needed."
  def require_key!(st) do
    if key() == nil do
      encrypted = DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM encryption_keys)")
      ensure!(encrypted, :not_encrypted, "the container has no password or key")
      fail!(:locked, "the container is locked")
    end

    :ok
  end

  @doc false
  # IDs read from a row (nil for none): 16 bytes each, else the file is
  # damaged (G4); a read-only open does not check CHECK constraints, and
  # not every column that holds an ID has one
  def stored_ids!(ids) do
    Enum.each(ids, fn
      nil -> :ok
      <<_::binary-16>> -> :ok
      id -> fail!(:corrupt, "a stored ID has #{if is_binary(id), do: byte_size(id), else: 0} bytes")
    end)
  end

  @doc "CORRUPT unless every text is valid UTF-8 (R10)."
  def stored_text!(texts) do
    Enum.each(List.wrap(texts), fn
      nil -> :ok
      t -> ensure!(String.valid?(t), :corrupt, "stored text is not valid UTF-8")
    end)
  end
end

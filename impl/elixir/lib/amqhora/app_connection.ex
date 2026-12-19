defmodule Amqhora.AppConnection do
  @moduledoc false
  # Amqhora.open_app_connection/2: the app's own exqlite connection on an
  # open container's file (SPECIFICATION 5, "Writing app tables through your
  # own connection"), with the settings of R3, R4 and a busy timeout of 5 s.

  alias Amqhora.{Container, DB}
  alias Exqlite.Sqlite3

  @busy_timeout 5000

  def busy_timeout, do: @busy_timeout

  @doc false
  # The file, whether the container is read-only and full_sync; raises
  # ArgumentError for a container in memory or wal: true on a read-only one.
  def target!(c, wal) do
    case Container.run(c, &{&1.path, &1.read_only, &1.full_sync}) do
      {:ok, {nil, _, _}} ->
        raise ArgumentError, "a container in memory has no file to connect to"

      {:ok, {_, true, _}} when wal ->
        raise ArgumentError, "a read-only container cannot put its file in WAL mode"

      {:ok, target} ->
        {:ok, target}

      error ->
        error
    end
  end

  def open(c, opts) do
    wal = Keyword.get(opts, :wal, false)

    with {:ok, {path, read_only, full_sync}} <- target!(c, wal),
         {:ok, conn} <- DB.open(path, mode: if(read_only, do: [:readonly], else: [:readwrite])) do
      try do
        :ok = Sqlite3.set_busy_timeout(conn, @busy_timeout)

        pragmas =
          ["foreign_keys = ON", "trusted_schema = OFF"] ++
            if(read_only, do: ["query_only = ON"], else: []) ++
            if full_sync, do: ["fullfsync = ON", "checkpoint_fullfsync = ON"], else: []

        Enum.each(pragmas, &DB.exec!(conn, "PRAGMA " <> &1))
        if wal, do: wal!(conn)
        DB.forget(conn)
        {:ok, conn}
      rescue
        e in Amqhora.SQLiteError ->
          DB.forget(conn)
          Sqlite3.close(conn)
          {:error, e}
      end
    else
      {:error, reason} when is_binary(reason) or is_atom(reason) ->
        {:error, %Amqhora.SQLiteError{message: to_string(reason)}}

      error ->
        error
    end
  end

  @doc false
  # Switches the connection's file to WAL and reads at once: only a read
  # opens the WAL and takes the lock that tells a closing connection this
  # one is there (R6).
  def wal!(conn) do
    mode = DB.value!(conn, "PRAGMA journal_mode = WAL")

    if String.downcase(to_string(mode)) != "wal" do
      raise Amqhora.SQLiteError, message: "the file stays in journal mode #{mode}"
    end

    DB.value!(conn, "SELECT count(*) FROM meta")
    :ok
  end
end

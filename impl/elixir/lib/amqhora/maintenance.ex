defmodule Amqhora.Maintenance do
  @moduledoc """
  Keeping a container healthy: checking it and removing unused content.

  `check/2` returns a list of `Amqhora.Problem`s, each with a `kind`:

    * `:integrity` – `PRAGMA integrity_check` reports damage of the file
    * `:foreign_key` – a row refers to a row that does not exist
    * `:unreachable_node` – a node the root does not reach
    * `:orphaned_blob` – content no version uses (`collect_garbage/1` removes it)
    * `:damaged_content` – chunks missing, of the wrong size or not matching the hash
    * `:missing_index` – an index that only speeds things up is missing
    * `:missing_extension_table` – the register names a table that does not exist
    * `:unregistered_extension_table` – a table `x_…` the register does not name
    * `:extension_foreign_key` – a foreign key of an extension table that breaks R12
    * `:invalid_text` – text in a core table that is not UTF-8 (R10)
  """

  use Amqhora.Bang, except: [:missing_indexes]

  alias Amqhora.{Container, Content, DB, Rows, Schema, State}
  import Amqhora, only: [ok: 1]

  # SPECIFICATION 2.11: a format byte, the key_id, the nonce and the tag
  @sealed_overhead 1 + 16 + 24 + 16

  @text_sql """
  SELECT 'container_properties.key', lower(hex(key)), CAST(key AS BLOB) FROM container_properties
  UNION ALL SELECT 'container_properties.value', lower(hex(key)), CAST(value AS BLOB) FROM container_properties
  UNION ALL SELECT 'nodes.name', lower(hex(id)), CAST(name AS BLOB) FROM nodes WHERE typeof(name) = 'text'
  UNION ALL SELECT 'nodes.role', lower(hex(id)), CAST(role AS BLOB) FROM nodes WHERE typeof(role) = 'text'
  UNION ALL SELECT 'versions.media_type', lower(hex(id)), CAST(media_type AS BLOB) FROM versions
  UNION ALL SELECT 'versions.comment', lower(hex(id)), CAST(comment AS BLOB) FROM versions
    WHERE typeof(comment) = 'text'
  UNION ALL SELECT 'versions.created_by', lower(hex(id)), CAST(created_by AS BLOB) FROM versions
    WHERE typeof(created_by) = 'text'
  UNION ALL SELECT 'node_properties.key', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(key AS BLOB)
    FROM node_properties
  UNION ALL SELECT 'node_properties.value', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(value AS BLOB)
    FROM node_properties WHERE typeof(value) = 'text'
  UNION ALL SELECT 'extension_tables.purpose', lower(hex(name)), CAST(purpose AS BLOB) FROM extension_tables
  UNION ALL SELECT 'extension_tables.owner', lower(hex(name)), CAST(owner AS BLOB) FROM extension_tables
    WHERE typeof(owner) = 'text'
  UNION ALL SELECT 'encryption_keys.kdf_params', lower(hex(id)), CAST(kdf_params AS BLOB) FROM encryption_keys
    WHERE typeof(kdf_params) = 'text'
  UNION ALL SELECT 'encryption_keys.label', lower(hex(id)), CAST(label AS BLOB) FROM encryption_keys
    WHERE typeof(label) = 'text'
  UNION ALL SELECT 'signatures.signer', lower(hex(id)), CAST(signer AS BLOB) FROM signatures
    WHERE typeof(signer) = 'text'
  UNION ALL SELECT 'tombstones.version', lower(hex(id)), CAST(version AS BLOB) FROM tombstones
    WHERE typeof(version) = 'text'
  """

  @unregistered_sql """
  SELECT CAST('table ' || name AS BLOB) FROM sqlite_schema AS t
  WHERE type = 'table' AND substr(name, 1, 2) = 'x_'
    AND name NOT IN (SELECT name FROM extension_tables)
    AND NOT EXISTS (SELECT 1 FROM sqlite_schema AS v WHERE v.type = 'table' AND v.rootpage = 0
      AND t.name IN (v.name || '_data', v.name || '_idx', v.name || '_content', v.name || '_docsize',
        v.name || '_config'))
  ORDER BY name
  """

  @extension_fk_sql """
  WITH f AS (
    SELECT t.name AS tbl, k.id, k.seq, k."table" AS parent, k."from" AS col, k."to" AS target, k.on_delete
    FROM sqlite_schema AS t, pragma_foreign_key_list(t.name) AS k
    WHERE t.type = 'table' AND t.rootpage <> 0
      AND (substr(t.name, 1, 2) = 'x_' OR substr(t.name, 1, 6) = 'cache_')
      AND NOT (substr(k."table", 1, 2) = 'x_' OR substr(k."table", 1, 6) = 'cache_'))
  SELECT CAST('table ' || tbl || ': foreign key (' || group_concat(col, ', ') || ') to ' || parent AS BLOB)
  FROM f GROUP BY tbl, id
  HAVING max(on_delete <> 'CASCADE' OR (target IS NOT NULL AND lower(target) IS NOT
      (SELECT lower(name) FROM pragma_table_info(parent) WHERE pk = seq + 1)))
    OR count(*) <> (SELECT count(*) FROM pragma_table_info(parent) WHERE pk > 0)
  ORDER BY tbl, id DESC
  """

  @doc """
  Writes a copy of the container to `path` without what should not travel
  with a shared file (SPECIFICATION R11): the trash, soft-deleted versions,
  tombstones, unused content, container signatures, every derived `cache_`
  table such as the search index and, unless `history: true`, every version
  but the current one of each file. The copy gets a new container ID from
  the ID source: it was never shared, so it has nothing to merge with.
  Deleted content is overwritten and the copy is vacuumed, so its free pages
  hold nothing. Sealed values stay sealed with the same keys.

  `path` must not exist (`File.Error` with reason `:eexist`, before an ID
  is taken). The copy is built under a temporary name next to `path`, which
  holds an empty file meanwhile, and renamed into place at the end; on
  failure nothing is left behind.
  """
  @spec clean_copy(Container.t(), Path.t(), keyword()) :: :ok | {:error, Exception.t()}
  def clean_copy(c, path, opts \\ []) do
    check_options!(opts, [:history])
    history = Keyword.get(opts, :history, false) == true
    ok(Container.run(c, &write_clean_copy!(&1, path, history)))
  end

  defp check_options!(opts, allowed) do
    for {k, _} <- opts, k not in allowed, do: raise(ArgumentError, "unknown option #{inspect(k)}")
  end

  defp write_clean_copy!(st, path, history) do
    # the name is ours from now on
    File.open!(path, [:write, :exclusive]) |> File.close()
    temporary = path <> "." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower) <> ".tmp"

    try do
      DB.run!(st.conn, "VACUUM INTO ?", [temporary])

      conn =
        case DB.open(temporary, mode: [:readwrite]) do
          {:ok, conn} -> conn
          {:error, reason} -> raise Amqhora.SQLiteError, message: to_string(reason)
        end

      try do
        for p <- ["foreign_keys = ON", "trusted_schema = OFF", "secure_delete = ON"], do: DB.exec!(conn, "PRAGMA " <> p)
        copy = %{st | conn: conn, path: temporary}
        State.write(copy, fn -> clean!(copy, history) end)
        DB.forget(conn)
        DB.exec!(conn, "VACUUM")
      after
        DB.forget(conn)
        Exqlite.Sqlite3.close(conn)
      end

      File.rename!(temporary, path)
      :ok
    rescue
      e ->
        for f <- [temporary, temporary <> "-journal", temporary <> "-wal", temporary <> "-shm"], do: File.rm(f)
        File.rm(path)
        reraise e, __STACKTRACE__
    end
  end

  # removes from a copy what a clean copy leaves out and gives it a new
  # container ID, inside the caller's transaction
  defp clean!(st, history) do
    conn = st.conn
    # the trash goes as a whole, also what was protected inside it
    protected = DB.all!(conn, "SELECT id FROM nodes WHERE is_deletable = 0 ORDER BY id")
    DB.run!(conn, "UPDATE nodes SET is_deletable = 1 WHERE is_deletable = 0")
    DB.run!(conn, "DELETE FROM nodes WHERE deleted_at IS NOT NULL")
    for [id] <- protected, do: DB.run!(conn, "UPDATE nodes SET is_deletable = 0 WHERE id = ?", [{:blob, id}])

    for [file] <- DB.all!(conn, "SELECT id FROM nodes WHERE type = 'file' ORDER BY id") do
      gone =
        DB.all!(
          conn,
          "SELECT v.id FROM versions v JOIN nodes n ON n.id = v.node_id WHERE v.node_id = ? " <>
            "AND (v.deleted_at IS NOT NULL OR (? AND v.id IS NOT n.head_version_id)) ORDER BY v.id",
          [{:blob, file}, not history]
        )

      Content.remove_versions!(st, file, Enum.map(gone, &hd/1))
    end

    DB.run!(conn, "DELETE FROM signatures WHERE scope = 'container'")
    DB.run!(conn, "DELETE FROM tombstones")
    DB.run!(conn, "DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)")
    drop_derived_tables!(conn)
    DB.run!(conn, "UPDATE meta SET value = ? WHERE key = 'container_id'", [Amqhora.ID.to_string(State.next_id(st))])
  end

  @doc false
  # drops every cache_ table, the search index included: derived data may
  # hold text of what a clean copy leaves out (R11); virtual tables first,
  # with their shadow tables
  def drop_derived_tables!(conn) do
    DB.forget(conn)

    case DB.value!(
           conn,
           "SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE 'cache\\_%' ESCAPE '\\' " <>
             "ORDER BY sql NOT LIKE 'CREATE VIRTUAL%', name LIMIT 1"
         ) do
      nil ->
        DB.forget(conn)

      name ->
        DB.forget(conn)
        DB.exec!(conn, "DROP TABLE \"" <> String.replace(name, "\"", "\"\"") <> "\"")
        drop_derived_tables!(conn)
    end
  end

  @doc "Deletes content that no version uses any more."
  def collect_garbage(c), do: ok(Container.run(c, &Content.gc_blobs/1))

  @doc """
  Fixes what can be fixed without losing anything a user made: creates
  missing optimisation indexes, rebuilds the indexes, and removes content no
  version uses and rows that belong to nothing (chunks, properties,
  previews and signatures whose owner is gone). Returns what `check/2`
  still finds afterwards: damaged content and broken nodes or versions need
  a backup.
  """
  @spec repair(Container.t(), keyword()) :: {:ok, [Amqhora.Problem.t()]} | {:error, Exception.t()}
  def repair(c, opts \\ []) do
    check_options!(opts, [:content])

    repaired =
      Container.run(c, fn st ->
        State.write(st, fn ->
          create = for name <- missing_indexes(st.conn), do: elem(Schema.canonical()[name], 1)

          Enum.each(
            create ++
              [
                "REINDEX",
                "DELETE FROM blob_chunks WHERE blob_hash NOT IN (SELECT hash FROM blobs)",
                "DELETE FROM node_properties WHERE node_id NOT IN (SELECT id FROM nodes)",
                "DELETE FROM previews WHERE node_id NOT IN (SELECT id FROM nodes)",
                "DELETE FROM signatures WHERE version_id IS NOT NULL AND version_id NOT IN (SELECT id FROM versions)",
                "DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)"
              ],
            &DB.exec!(st.conn, &1)
          )
        end)
      end)

    with {:ok, _} <- repaired, do: check(c, opts)
  end

  @doc """
  Gives the space of deleted data back to the file system (incremental
  vacuum) and returns how many bytes the file shrank by. Deleted data is
  overwritten as it is deleted (secure_delete), so this is about size, not
  privacy. It changes nothing a reader sees.
  """
  @spec compact(Container.t()) :: {:ok, non_neg_integer()} | {:error, Exception.t()}
  def compact(c) do
    Container.run(c, fn st ->
      # PRAGMA incremental_vacuum would write in the read transaction
      if Process.get(:amqhora_reading), do: raise(ArgumentError, "a read transaction cannot compact")
      page_size = DB.value!(st.conn, "PRAGMA page_size")
      before = DB.value!(st.conn, "PRAGMA page_count")
      DB.exec!(st.conn, "PRAGMA incremental_vacuum")
      (before - DB.value!(st.conn, "PRAGMA page_count")) * page_size
    end)
  end

  @doc """
  Checks the container and returns the problems it finds; with `content:
  true` it also reads every blob and checks its chunks and hash (a sealed
  one's hash only while unlocked), which reads the whole file. The default
  is `content: false`, as in the other libraries.
  """
  @spec check(Container.t(), keyword()) :: {:ok, [Amqhora.Problem.t()]} | {:error, Exception.t()}
  def check(c, opts \\ []) do
    check_options!(opts, [:content])
    content = Keyword.get(opts, :content, false)
    Container.run(c, fn st -> State.read(st, fn -> problems(st, content) end) end)
  end

  defp problems(st, content) do
    conn = st.conn

    integrity =
      for q <- State.integrity_checks(conn, "integrity_check"),
          [line] <- DB.all!(conn, q),
          line != "ok",
          do: problem(:integrity, line)

    tables = DB.all!(conn, "SELECT name FROM sqlite_schema WHERE type = 'table' AND rootpage <> 0 ORDER BY name")

    foreign =
      Enum.flat_map(tables, fn [table] ->
        try do
          for [child, rowid, parent] <-
                DB.all!(conn, "SELECT \"table\", rowid, parent FROM pragma_foreign_key_check(?)", [table]) do
            problem(:foreign_key, "#{lossy(child)} row #{rowid || "null"} refers to a missing #{lossy(parent)}")
          end
        rescue
          Amqhora.SQLiteError ->
            [problem(:foreign_key, "#{lossy(table)} has a foreign key to columns that are not unique")]
        end
      end)

    unreachable =
      for [id] <-
            DB.all!(
              conn,
              "WITH RECURSIVE down(id) AS (SELECT id FROM nodes WHERE parent_id IS NULL" <>
                Rows.child_step() <> ") SELECT id FROM nodes WHERE id NOT IN (SELECT id FROM down) ORDER BY id"
            ),
          do: problem(:unreachable_node, "node #{node_text(id)}")

    orphaned =
      for [hash] <-
            DB.all!(
              conn,
              "SELECT hash FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash) ORDER BY hash"
            ),
          do: problem(:orphaned_blob, "blob #{hex(hash)}")

    missing = for name <- missing_indexes(conn), do: problem(:missing_index, "index #{name}")

    missing_tables =
      for [name] <-
            DB.all!(
              conn,
              "SELECT name FROM extension_tables WHERE name NOT IN (SELECT name FROM sqlite_schema WHERE type = 'table') ORDER BY name"
            ),
          do: problem(:missing_extension_table, "table #{lossy(name)}")

    unregistered = for [d] <- DB.all!(conn, @unregistered_sql), do: problem(:unregistered_extension_table, lossy(d))
    extension_fk = for [d] <- DB.all!(conn, @extension_fk_sql), do: problem(:extension_foreign_key, lossy(d))

    invalid =
      for [column, row, text] <- DB.all!(conn, @text_sql), not String.valid?(text) do
        column <> " of " <> row <> " is not UTF-8"
      end
      |> Enum.sort()
      |> Enum.map(&problem(:invalid_text, &1))

    damaged =
      if content do
        for [hash, size, sealed, compressed] <-
              DB.all!(
                conn,
                "SELECT hash, size, encryption IS NOT NULL, compression IS NOT NULL FROM blobs ORDER BY hash"
              ),
            damage = blob_damage(st, hash, size, sealed == 1, compressed == 1),
            damage != nil,
            do: problem(:damaged_content, "blob #{hex(hash)}: #{damage}")
      else
        []
      end

    integrity ++
      foreign ++
      unreachable ++ orphaned ++ missing ++ missing_tables ++ unregistered ++ extension_fk ++ invalid ++ damaged
  end

  @doc false
  # the optimisation indexes the file lacks, in the order of the schema
  def missing_indexes(conn) do
    for name <- Schema.optimisation_indexes(),
        not DB.flag!(conn, "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'index' AND name = ?)", [name]),
        do: name
  end

  # a newer format version for compressed content: reading reports it
  defp blob_damage(_st, _hash, _size, _sealed, true), do: nil

  defp blob_damage(st, hash, size, sealed, false) do
    key = if sealed, do: State.key(), else: nil
    overhead = if sealed, do: @sealed_overhead, else: 0
    rows = DB.all!(st.conn, "SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [{:blob, hash}])

    result =
      rows
      |> Enum.with_index()
      |> Enum.reduce_while({[], 0}, fn {[seq, chunk_size, data], i}, {acc, total} ->
        cond do
          seq != i ->
            {:halt, {:damage, "chunk #{i} is missing"}}

          byte_size(data) != chunk_size + overhead ->
            {:halt, {:damage, "chunk #{i} has the wrong size"}}

          key != nil ->
            case Amqhora.Sealing.try_open_chunk(hash, seq, data) do
              {:ok, plain} -> {:cont, {[plain | acc], total + chunk_size}}
              :error -> {:halt, {:damage, "chunk #{i} does not open"}}
            end

          true ->
            {:cont, {[data | acc], total + chunk_size}}
        end
      end)

    case result do
      {:damage, d} ->
        d

      {_, total} when total != size ->
        "the chunks hold #{total} bytes, not #{size}"

      _ when sealed and key == nil ->
        nil

      {parts, _} ->
        content = parts |> Enum.reverse() |> IO.iodata_to_binary()
        digest = if sealed, do: Amqhora.Sealing.content_mac(content), else: :crypto.hash(:sha256, content)
        if digest == hash, do: nil, else: "the content does not match its hash"
    end
  end

  defp problem(kind, detail), do: %Amqhora.Problem{kind: kind, detail: detail}
  defp lossy(bytes), do: String.replace_invalid(bytes, "�")
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  # an ID in its text form with dashes, as the other libraries write it;
  # hex if the stored ID is not 16 bytes
  defp node_text(<<_::128>> = id), do: Amqhora.ID.to_string(id)
  defp node_text(bytes), do: hex(bytes)
end

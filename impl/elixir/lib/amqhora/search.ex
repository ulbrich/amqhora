defmodule Amqhora.SearchHit do
  @moduledoc """
  One node a search found: `version` is the file's current version (nil for
  folders and files without content), `path` the path as the view
  `live_nodes` gives it (a sealed name as `{32 hex digits}`), `snippet` the
  best-matching part of a column with the match in `[` and `]`.
  """
  defstruct [:node, :version, :path, :snippet]

  @type t :: %__MODULE__{}
end

defmodule Amqhora.Search do
  @moduledoc """
  Full-text search over names, the node properties `title`, `description`,
  `purpose` and `tags`, and the content of text files (SPECIFICATION 2.14).

  The index is the derived FTS5 table `cache_search`, which any tool can
  query. The library keeps nothing up to date while writing: a search
  first brings the index up to date. Sealed names and content, and nodes in
  the trash, are never indexed. An index this connection did not build or
  refresh, or that another connection may have written since, is not
  trusted: it is dropped and built again, so a damaged table in someone
  else's file is never read.

  A container opened read-only keeps its index in a temporary database of
  its own instead, which it never shares: the file is never written and its
  own `cache_search` never read.
  """

  use Amqhora.Bang, except: [:default_limit, :max_limit]

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{Container, DB, SearchHit, State}

  @doc "The number of hits apps ask for when they have no reason to ask for another."
  def default_limit, do: 50
  @doc "The most hits one query returns."
  def max_limit, do: 1000

  @max_query_bytes 4096
  @max_indexed_content 16 * 1024 * 1024

  @ddl "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, " <>
         "node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')"

  @shadow_tables ~w(cache_search_data cache_search_idx cache_search_content cache_search_docsize cache_search_config)

  # sqlite3_errstr of every result code but SQLITE_ERROR: a query error with
  # another message is SQLite refusing the query (INVALID_QUERY)
  @other_errors [
    "internal logic error",
    "access permission denied",
    "query aborted",
    "database is locked",
    "database table is locked",
    "out of memory",
    "attempt to write a readonly database",
    "interrupted",
    "disk I/O error",
    "database disk image is malformed",
    "unknown operation",
    "database or disk is full",
    "unable to open database file",
    "locking protocol",
    "constraint failed",
    "datatype mismatch",
    "bad parameter or other API misuse",
    "authorization denied",
    "column index out of range",
    "file is not a database"
  ]

  @doc """
  The nodes that match `query`, FTS5's MATCH syntax (terms, "phrases",
  AND, OR, NOT, prefix*, column filters), best first (FTS5's rank, then
  node ID), at most `limit` (1 to 1,000) of them. `:invalid_query` for an
  empty or blank query, one over 4,096 bytes or not UTF-8, a limit out of
  range, or a query FTS5 refuses. The refresh and the query run in one
  transaction; a refused query rolls the refresh back too.
  """
  @spec query(Container.t(), String.t(), pos_integer()) :: Amqhora.result([SearchHit.t()])
  def query(c, query, limit \\ 50) do
    Container.run(c, fn st ->
      ensure!(
        is_binary(query) and String.trim(query, " ") != "" and byte_size(query) <= @max_query_bytes and
          String.valid?(query),
        :invalid_query,
        "a query has 1 to #{@max_query_bytes} bytes of UTF-8 and is not blank"
      )

      ensure!(is_integer(limit) and limit in 1..1000, :invalid_query, "the limit is not between 1 and 1000")
      with_index!(st, &hits!(st, &1, query, limit))
    end)
  end

  @doc "Brings the index up to date, creating it if needed; `query/3` does this by itself."
  @spec refresh(Container.t()) :: :ok | {:error, Exception.t()}
  def refresh(c), do: Amqhora.ok(Container.run(c, &with_index!(&1, fn _index -> :ok end)))

  @doc """
  Removes the index from the file; the next search builds it again. On a
  container opened read-only it fails as every write does.
  """
  @spec drop(Container.t()) :: :ok | {:error, Exception.t()}
  def drop(c) do
    Container.run(c, fn st ->
      put_trusted(nil)

      try do
        State.write(st, fn -> drop_tables!(st) end)
      after
        DB.forget(st.conn)
      end
    end)
    |> Amqhora.ok()
  end

  # the hits of a query on the cache_search of index, with their paths
  defp hits!(st, index, query, limit) do
    rows =
      try do
        DB.all!(
          index,
          "SELECT node_id, version_id, snippet(cache_search, -1, '[', ']', '…', 10) FROM cache_search " <>
            "WHERE cache_search MATCH ? ORDER BY rank, node_id LIMIT ?",
          [query, limit]
        )
      rescue
        e in Amqhora.SQLiteError ->
          if e.message in @other_errors,
            do: reraise(e, __STACKTRACE__),
            else: fail!(:invalid_query, "SQLite refuses the query: " <> e.message)
      end

    for [node, version, snippet] <- rows,
        [path] <- [DB.one!(st.conn, "SELECT path FROM live_nodes WHERE id = ?", [{:blob, node}])] do
      %SearchHit{node: node, version: version, path: lossy(path), snippet: lossy(snippet)}
    end
  end

  defp lossy(nil), do: ""
  defp lossy(text), do: String.replace_invalid(text, "�")

  # --- the index ---

  # whether this connection trusts the index: the data_version it last saw
  # it at, or nil
  defp trusted, do: Process.get(:amqhora_search_version)
  defp put_trusted(version), do: Process.put(:amqhora_search_version, version)

  # brings the search index up to date, then runs fun with the connection
  # that holds it, in the same transaction. On a container that may be
  # written, that is cache_search in the file, in one write transaction.
  defp with_index!(%State{read_only: true} = st, fun), do: with_private_index!(st, fun)

  defp with_index!(st, fun) do
    was = trusted()
    put_trusted(nil)

    {result, version} =
      try do
        State.write(st, fn ->
          version = DB.value!(st.conn, "PRAGMA data_version")
          ddl = DB.value!(st.conn, "SELECT sql FROM sqlite_schema WHERE name = 'cache_search'")
          trusted = was != nil and was == version and ddl == @ddl

          unless trusted do
            Process.put(:amqhora_search_rebuilt, true)
            drop_tables!(st)
            DB.exec!(st.conn, @ddl)
          end

          update!(st, st.conn, trusted)
          {fun.(st.conn), version}
        end)
      after
        # statements prepared before the table was made again
        if Process.delete(:amqhora_search_rebuilt), do: DB.forget(st.conn)
      end

    # commits of this connection do not change data_version
    put_trusted(version)
    result
  end

  # with_index! on a container opened read-only: the index is cache_search
  # in a temporary database of its own, opened by the first search and
  # closed with the container (close_index/0), so the file is never written
  # and its own cache_search never read. It is brought up to date in a read
  # transaction of the container whenever PRAGMA data_version shows that
  # another connection committed. Nothing else writes it, so it is updated
  # row by row, never rebuilt.
  defp with_private_index!(st, fun) do
    index = Process.get(:amqhora_search_index) || open_index!()
    was = trusted()
    put_trusted(nil)

    {result, version} =
      State.read(st, fn ->
        version = DB.value!(st.conn, "PRAGMA data_version")
        DB.exec!(index, "BEGIN")

        try do
          if was != version, do: update!(st, index, true)
          result = fun.(index)
          DB.exec!(index, "COMMIT")
          {result, version}
        rescue
          e ->
            Exqlite.Sqlite3.execute(index, "ROLLBACK")
            reraise e, __STACKTRACE__
        catch
          kind, reason ->
            Exqlite.Sqlite3.execute(index, "ROLLBACK")
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
      end)

    put_trusted(version)
    result
  end

  # a temporary database with an empty cache_search; its empty name makes
  # SQLite keep it in memory and spill it to a temporary file of its own
  defp open_index! do
    {:ok, index} = DB.open("", mode: [:readwrite, :create], harden: false)

    try do
      DB.exec!(index, @ddl)
    rescue
      e ->
        Exqlite.Sqlite3.close(index)
        reraise e, __STACKTRACE__
    end

    Process.put(:amqhora_search_index, index)
    index
  end

  @doc false
  # closes the temporary database of a read-only container's index, if it
  # was opened; State.close/1 calls it
  def close_index do
    case Process.delete(:amqhora_search_index) do
      nil ->
        :ok

      index ->
        DB.forget(index)
        Exqlite.Sqlite3.close(index)
        :ok
    end
  end

  defp drop_tables!(st) do
    DB.exec!(st.conn, "DROP TABLE IF EXISTS cache_search")
    for t <- @shadow_tables, do: DB.exec!(st.conn, "DROP TABLE IF EXISTS " <> t)
    :ok
  end

  # writes the rows of the cache_search of index that differ from what
  # should be indexed; with incremental false the table is empty
  defp update!(st, index, incremental) do
    want = docs(st)

    {have, extra} =
      if incremental do
        index
        |> DB.all!("SELECT rowid, node_id, version_id, name, title, description, purpose, tags FROM cache_search")
        |> Enum.reduce({%{}, []}, fn [rowid, node, version | texts], {have, extra} ->
          if is_binary(node) and Map.has_key?(want, node) and not Map.has_key?(have, node) do
            {Map.put(have, node, %{rowid: rowid, version: version, texts: Enum.map(texts, &(&1 || ""))}), extra}
          else
            {have, [rowid | extra]}
          end
        end)
      else
        {%{}, []}
      end

    for rowid <- Enum.reverse(extra), do: DB.run!(index, "DELETE FROM cache_search WHERE rowid = ?", [rowid])

    for {id, d} <- Enum.sort(want) do
      old = Map.get(have, id)

      cond do
        old != nil and old.version == d.version and old.texts == d.texts ->
          :ok

        old != nil and old.version == d.version ->
          DB.run!(
            index,
            "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ? WHERE rowid = ?",
            d.texts ++ [old.rowid]
          )

        old != nil ->
          DB.run!(
            index,
            "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ?, content = ?, " <>
              "version_id = ? WHERE rowid = ?",
            d.texts ++ [content(st, d.version), blob(d.version), old.rowid]
          )

        true ->
          DB.run!(
            index,
            "INSERT INTO cache_search (name, title, description, purpose, tags, content, node_id, version_id) " <>
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            d.texts ++ [content(st, d.version), {:blob, id}, blob(d.version)]
          )
      end
    end

    :ok
  end

  defp blob(nil), do: nil
  defp blob(b), do: {:blob, b}

  # what should be indexed, without content: every node that is not in the
  # trash, not the root and has a plain name
  defp docs(st) do
    prop = fn key ->
      "(SELECT value FROM node_properties WHERE node_id = l.id AND key = '#{key}' AND typeof(value) = 'text')"
    end

    st.conn
    |> DB.all!(
      "SELECT l.id, l.name, l.head_version_id, #{prop.("title")}, #{prop.("description")}, #{prop.("purpose")}, " <>
        "#{prop.("tags")} FROM live_nodes l WHERE l.type <> 'root' AND typeof(l.name) = 'text'"
    )
    |> Map.new(fn [id, name, version | props] ->
      State.stored_ids!([id, version])
      State.stored_text!(name)
      {id, %{version: version, texts: [name | Enum.map(props, &valid_or_empty/1)]}}
    end)
  end

  defp valid_or_empty(text), do: if(is_binary(text) and String.valid?(text), do: text, else: "")

  # the content of a version if it is plain text of at most 16 MiB in valid
  # UTF-8 with a textual media type, else empty
  defp content(_st, nil), do: ""

  defp content(st, version) do
    v = Amqhora.Content.version!(st, version)

    if v.sealed or v.size > @max_indexed_content or not textual?(v.media_type) do
      ""
    else
      text = Amqhora.Content.read_blob!(st, v)
      if String.valid?(text), do: text, else: ""
    end
  end

  # text/*, JSON, XML, YAML, JavaScript, TOML, or a +json or +xml type
  defp textual?(media_type) do
    t =
      media_type
      |> String.split(";", parts: 2)
      |> hd()
      |> String.replace(~r/\A[ \t]+|[ \t]+\z/, "")
      |> String.downcase()

    t in ~w(application/json application/xml application/yaml application/javascript application/toml) or
      String.starts_with?(t, "text/") or String.ends_with?(t, "+json") or String.ends_with?(t, "+xml")
  end
end

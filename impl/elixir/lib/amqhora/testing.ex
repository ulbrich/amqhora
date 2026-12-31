defmodule Amqhora.Testing do
  @moduledoc """
  What tests and benchmarks need and apps do not: containers with a fixed
  clock, ID source, random source and Argon2id cost, and the canonical dump
  of the conformance tests (conformance/README.md).

  Options of `create/2` and `open/2`, besides the ordinary ones:

    * `:clock` – a function returning the time in Unix milliseconds
    * `:ids` – a function returning the next 16-byte ID (default: UUIDv7s
      of the clock, as `uuid_v7_source/1` gives)
    * `:random` – a function of `n` returning `n` random bytes
    * `:argon2` – `{memory_kib, passes}` for new passwords

  The functions run in the container's process.
  """

  use Amqhora.Bang, except: [:dump_state, :hex_id, :lossy, :uuid_v7_source]

  alias Amqhora.{Container, DB, ID, Rows, State}

  @doc """
  An ID source for `:ids` that gives UUIDv7s for the times of `clock` (a
  function returning Unix milliseconds), each greater than the one before,
  as a container's default source does with the system clock.
  """
  @spec uuid_v7_source((-> integer())) :: (-> ID.t())
  def uuid_v7_source(clock) do
    fn ->
      id = ID.uuid_v7(clock.(), Process.get(:amqhora_last_id))
      Process.put(:amqhora_last_id, id)
      id
    end
  end

  @doc "`Amqhora.create/2` with the options above."
  def create(path, opts \\ []), do: Amqhora.create_with(path, opts)

  @doc "`Amqhora.open/2` with the options above."
  def open(path, opts \\ []), do: Amqhora.open_with(path, opts)

  @doc "Writes a copy of the container's file to path with `VACUUM INTO`."
  @spec vacuum_into(Container.t(), Path.t()) :: :ok | {:error, Exception.t()}
  def vacuum_into(c, path), do: Amqhora.ok(Container.run(c, &DB.run!(&1.conn, "VACUUM INTO ?", [path])))

  @doc """
  The canonical dump: the container's state as the conformance tests
  write it, a map with string keys that `JSON.encode!/1` turns into their
  JSON.
  """
  @spec dump(Container.t()) :: {:ok, map()} | {:error, Exception.t()}
  def dump(c), do: Container.run(c, fn st -> State.read(st, fn -> dump_state(st) end) end)

  @doc false
  def dump_state(st) do
    %{
      "nodes" => dump_nodes(st),
      "versions" => dump_versions(st),
      "blobs" => dump_blobs(st),
      "tombstones" => dump_tombstones(st),
      "properties" => dump_properties(st),
      "node_properties" => dump_node_properties(st),
      "extension_tables" => dump_extensions(st),
      "previews" => dump_previews(st),
      "signatures" => dump_signatures(st),
      "keys" => dump_keys(st),
      "unlocked" => State.key() != nil
    }
  end

  defp hex(nil), do: nil
  defp hex(b), do: Base.encode16(b, case: :lower)

  defp dump_nodes(st) do
    st
    |> Rows.nodes("ORDER BY id")
    |> Enum.map(fn n ->
      %{
        "id" => hex(n.id),
        "parent" => hex(n.parent),
        "type" => Atom.to_string(n.kind),
        "name" => if(not n.name_sealed or State.key() != nil, do: n.name, else: nil),
        "name_sealed" => n.name_sealed,
        "name_mac" => hex(n.name_mac),
        "head" => hex(n.head),
        "is_writable" => n.is_writable,
        "is_deletable" => n.is_deletable,
        "keep_copies" => if(n.keep_copies == :all, do: nil, else: n.keep_copies),
        "change_count" => n.change_count,
        "created_at" => n.created_at,
        "updated_at" => n.updated_at,
        "changed_at" => n.changed_at,
        "deleted_at" => n.deleted_at
      }
    end)
  end

  defp dump_versions(st) do
    st
    |> Amqhora.Content.versions("ORDER BY v.id")
    |> Enum.map(fn v ->
      %{
        "id" => hex(v.id),
        "node" => hex(v.file),
        "parent" => hex(v.parent),
        "version" => v.version,
        "blob" => v.hash,
        "media_type" => v.media_type,
        "comment" => empty_nil(v.comment),
        "created_by" => empty_nil(v.created_by),
        "created_at" => v.created_at,
        "deleted_at" => v.deleted_at,
        "sealed" => v.sealed
      }
    end)
  end

  defp empty_nil(""), do: nil
  defp empty_nil(v), do: v

  defp dump_blobs(st) do
    st.conn
    |> DB.all!(
      "SELECT b.hash, b.size, b.encryption IS NOT NULL, c.size FROM blobs b " <>
        "LEFT JOIN blob_chunks c ON c.blob_hash = b.hash ORDER BY b.hash, c.seq"
    )
    |> Enum.chunk_by(&hd/1)
    |> Enum.map(fn [[hash, size, sealed, _] | _] = rows ->
      %{
        "hash" => hex(hash),
        "size" => size,
        "chunks" => for([_, _, _, chunk] <- rows, chunk != nil, do: chunk),
        "sealed" => sealed == 1
      }
    end)
  end

  defp dump_tombstones(st) do
    st.conn
    |> DB.all!("SELECT id, kind, node_id, version FROM tombstones ORDER BY id")
    |> Enum.map(fn [id, kind, node, version] ->
      State.stored_text!(version)
      %{"id" => hex(id), "kind" => kind, "node" => hex(node), "version" => version}
    end)
  end

  defp dump_properties(st) do
    st.conn
    |> DB.all!("SELECT key, value FROM container_properties ORDER BY key")
    |> Enum.map(fn [k, v] ->
      State.stored_text!([k, v])
      %{"key" => k, "value" => v}
    end)
  end

  defp dump_node_properties(st) do
    st.conn
    |> DB.all!("SELECT node_id, key, value, typeof(value) = 'text' FROM node_properties ORDER BY node_id, key")
    |> Enum.map(fn [node, key, value, text] ->
      %{"node" => hex(node), "key" => lossy(key), "value" => if(text == 1, do: lossy(value), else: nil)}
    end)
  end

  defp dump_extensions(st) do
    st.conn
    |> DB.all!("SELECT name, purpose, owner, changed_at FROM extension_tables ORDER BY name")
    |> Enum.map(fn [name, purpose, owner, changed] ->
      %{
        "name" => lossy(name),
        "purpose" => lossy(purpose),
        "owner" => if(owner == nil, do: nil, else: lossy(owner)),
        "changed_at" => changed
      }
    end)
  end

  defp dump_previews(st) do
    st.conn
    |> DB.all!(
      "SELECT node_id, max_px, media_type, data, created_at, encryption IS NOT NULL FROM previews ORDER BY node_id, max_px"
    )
    |> Enum.map(fn [node, max_px, media_type, data, created, sealed] ->
      {hash, size} = Amqhora.Sealing.preview_digest(st, node, max_px, data, sealed == 1)

      %{
        "node" => hex(node),
        "max_px" => max_px,
        "media_type" => media_type,
        "hash" => hash,
        "size" => size,
        "created_at" => created,
        "sealed" => sealed == 1
      }
    end)
  end

  defp dump_signatures(st) do
    st.conn
    |> DB.all!(
      "SELECT id, scope, version_id, scheme, signer, public_key, payload, created_at FROM signatures ORDER BY id"
    )
    |> Enum.map(fn [id, scope, version, scheme, signer, public_key, payload, created] ->
      State.stored_text!(signer)

      %{
        "id" => hex(id),
        "scope" => scope,
        "version" => hex(version),
        "scheme" => scheme,
        "signer" => empty_nil(signer),
        "public_key" => hex(public_key),
        "payload" => lossy(payload),
        "created_at" => created
      }
    end)
  end

  defp dump_keys(st) do
    st.conn
    |> DB.all!("SELECT id, key_id, kdf, label, created_at FROM encryption_keys ORDER BY id")
    |> Enum.map(fn [id, key_id, kdf, label, created] ->
      State.stored_text!(label)
      %{"id" => hex(id), "key_id" => hex(key_id), "kdf" => kdf, "label" => label, "created_at" => created}
    end)
  end

  @doc """
  The canonical raw dump (conformance/README.md, "Raw dump"): every row of
  every table but SQLite's own and the derived `cache_…` ones, each column
  as SQLite's `quote()` gives it; `meta.created_by` is left out.
  """
  @spec raw_dump(Container.t()) :: {:ok, String.t()} | {:error, Exception.t()}
  def raw_dump(c) do
    Container.run(c, fn st ->
      tables =
        DB.all!(
          st.conn,
          "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' " <>
            "AND name NOT LIKE 'cache\\_%' ESCAPE '\\' ORDER BY name"
        )

      Enum.map_join(tables, fn [table] ->
        columns = DB.all!(st.conn, "SELECT name FROM pragma_table_info(?) ORDER BY cid", [table])
        quoted = Enum.map(columns, fn [col] -> "quote(\"" <> String.replace(col, "\"", "\"\"") <> "\")" end)
        where = if table == "meta", do: " WHERE key <> 'created_by'", else: ""

        rows =
          DB.all!(
            st.conn,
            "SELECT " <>
              Enum.join(quoted, " || ',' || ") <>
              " FROM \"" <> table <> "\"" <> where <> " ORDER BY " <> Enum.join(quoted, ", ")
          )

        table <> "\n" <> Enum.map_join(rows, fn [r] -> " " <> r <> "\n" end)
      end)
    end)
  end

  @doc false
  # text for people (R10): each maximal invalid subpart becomes U+FFFD
  def lossy(bytes), do: String.replace_invalid(bytes, "�")

  @doc false
  def hex_id(id), do: ID.hex(id)
end

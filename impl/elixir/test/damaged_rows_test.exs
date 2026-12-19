defmodule Amqhora.DamagedRowsTest do
  # A read-only open does not check CHECK constraints (SPECIFICATION R10),
  # so a row whose values lie outside the schema's domain reaches the reads.
  # Each read that touches such a value gives CORRUPT; no read crashes,
  # fails with a driver's error or hands the value on as if it were valid.
  # Every library runs the same table (Go's damaged_rows_test.go).
  use ExUnit.Case, async: true

  alias Amqhora.{Encryption, Error, Extensions, ID, NodeProperties, Previews, Properties, Signatures, Testing, Trash}

  @root ID.root()

  @node_reads [:node, :children, :export, :merge]
  @root_reads [:node, :export, :merge]
  @version_reads [:versions, :merge]
  @content_reads [:read, :stream, :export, :merge]
  @sig_reads [:sigs, :verify, :merge]
  @key_reads [:keys, :unlock, :merge]

  # {name, damage, target, corrupt, ok}; target is the node the damage is in
  @cases [
    # nodes
    {"a type outside the domain", ["UPDATE nodes SET type = 'weird' WHERE name = 'f'"], :f, @node_reads, []},
    {"is_writable 2", ["UPDATE nodes SET is_writable = 2 WHERE name = 'f'"], :f, @node_reads, []},
    {"is_writable -1", ["UPDATE nodes SET is_writable = -1 WHERE name = 'f'"], :f, @node_reads, []},
    {"is_deletable 2", ["UPDATE nodes SET is_deletable = 2 WHERE name = 'f'"], :f, @node_reads, []},
    {"keep_copies -1", ["UPDATE nodes SET keep_copies = -1 WHERE name = 'f'"], :f, @node_reads, []},
    {"a name that is a number", ["UPDATE nodes SET name = 5 WHERE name = 'f'"], :f, @node_reads, []},
    {"a name that is a real", ["UPDATE nodes SET name = 1.5 WHERE name = 'f'"], :f, @node_reads, []},
    {"an empty name", ["UPDATE nodes SET name = '' WHERE name = 'f'"], :f, @node_reads, []},
    {"a name with a slash", ["UPDATE nodes SET name = 'a/b' WHERE name = 'f'"], :f, @node_reads, []},
    {"the name ..", ["UPDATE nodes SET name = '..' WHERE name = 'f'"], :f, @node_reads, []},
    {"a name with a line feed", ["UPDATE nodes SET name = 'a' || char(10) || 'b' WHERE name = 'f'"], :f, @node_reads,
     []},
    {"a name of 256 bytes", ["UPDATE nodes SET name = printf('%.256c', 'n') WHERE name = 'f'"], :f, @node_reads, []},
    {"a sealed name without name_mac", ["UPDATE nodes SET name = x'0102' WHERE name = 'f'"], :f, @node_reads, []},
    {"a sealed name with a name_mac of 1 byte", ["UPDATE nodes SET name = x'0102', name_mac = x'01' WHERE name = 'f'"],
     :f, @node_reads, []},
    {"a plain name with a name_mac", ["UPDATE nodes SET name_mac = zeroblob(32) WHERE name = 'f'"], :f, @node_reads,
     []},
    {"a node ID of 1 byte", ["UPDATE nodes SET id = x'01' WHERE name = 'f'"], :f, [:children, :export, :merge], []},
    {"a folder without a parent", ["UPDATE nodes SET parent_id = NULL WHERE name = 'd'"], :d, [:node, :merge], []},
    {"a folder with a head",
     ["UPDATE nodes SET head_version_id = (SELECT head_version_id FROM nodes WHERE name = 'f') WHERE name = 'd'"], :d,
     @node_reads, []},
    {"a folder with keep_copies 5", ["UPDATE nodes SET keep_copies = 5 WHERE name = 'd'"], :d, @node_reads, []},
    {"a root in the trash", ["UPDATE nodes SET deleted_at = 1 WHERE type = 'root'"], :root, @root_reads, []},
    {"a root with a name", ["UPDATE nodes SET name = 'r' WHERE type = 'root'"], :root, @root_reads, []},
    {"times at the limits of 64 bits",
     [
       "UPDATE nodes SET created_at = 9223372036854775807, updated_at = -9223372036854775808, " <>
         "changed_at = 9223372036854775807, deleted_at = -9223372036854775808 WHERE name = 'g2'",
       "UPDATE nodes SET created_at = -9223372036854775808, updated_at = 9223372036854775807, " <>
         "changed_at = -9223372036854775808 WHERE name = 'f'",
       "UPDATE versions SET created_at = 9223372036854775807, deleted_at = -9223372036854775808 " <>
         "WHERE parent_id IS NULL"
     ], :f, [], [:node, :children, :versions, :read, :merge]},
    # versions
    {"a version 1.0", ["UPDATE versions SET version = '1.0' WHERE parent_id IS NULL"], :f, @version_reads, []},
    {"a version x", ["UPDATE versions SET version = 'x' WHERE parent_id IS NULL"], :f, @version_reads, []},
    {"a media type without a slash", ["UPDATE versions SET media_type = 'text'"], :f, @version_reads, []},
    {"a comment that is a number", ["UPDATE versions SET comment = 5"], :f, @version_reads, []},
    {"a comment of 64 KiB + 1", ["UPDATE versions SET comment = printf('%.65537c', 'c')"], :f, @version_reads, []},
    {"an author that is a number", ["UPDATE versions SET created_by = 5"], :f, @version_reads, []},
    {"an author of 1 KiB + 1", ["UPDATE versions SET created_by = printf('%.1025c', 'a')"], :f, @version_reads, []},
    # blobs and chunks
    {"a blob of size -1", ["UPDATE blobs SET size = -1"], :f, [:versions, :read, :stream, :export, :merge], []},
    {"a hash of 1 byte",
     [
       "UPDATE blob_chunks SET blob_hash = x'01' WHERE blob_hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
       "UPDATE blobs SET hash = x'01' WHERE hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
       "UPDATE versions SET blob_hash = x'01' WHERE parent_id IS NULL"
     ], :f, @version_reads, []},
    {"a compression outside the domain", ["UPDATE blobs SET compression = 'gzip'"], :f, @content_reads, []},
    {"an encryption outside the domain", ["UPDATE blobs SET encryption = 'rot13'"], :f,
     [:versions, :read, :stream, :export, :merge], []},
    {"a chunk with seq -1", ["UPDATE blob_chunks SET seq = -1"], :f, @content_reads, []},
    {"a chunk of size 0", ["UPDATE blob_chunks SET size = 0"], :f, @content_reads, []},
    {"a chunk of size -1", ["UPDATE blob_chunks SET size = -1"], :f, @content_reads, []},
    {"a chunk of 64 MiB + 1", ["UPDATE blob_chunks SET size = 67108865"], :f, @content_reads, []},
    # properties
    {"an empty node property key", ["UPDATE node_properties SET key = ''"], :f, [:props, :merge], []},
    {"a node property key of 256 bytes", ["UPDATE node_properties SET key = printf('%.256c', 'k')"], :f,
     [:props, :merge], []},
    {"a node property of 64 KiB + 1", ["UPDATE node_properties SET value = printf('%.65537c', 'v')"], :f,
     [:props, :merge], []},
    {"an empty container property key", ["UPDATE container_properties SET key = ''"], :f, [:cprops, :merge], []},
    {"a container property of 64 KiB + 1", ["UPDATE container_properties SET value = printf('%.65537c', 'v')"], :f,
     [:cprops, :merge], []},
    # previews
    {"a preview of 8 px", ["UPDATE previews SET max_px = 8"], :f, [:previews, :merge], []},
    {"a preview as GIF", ["UPDATE previews SET media_type = 'image/gif'"], :f, [:previews, :merge], []},
    {"a preview's encryption outside the domain", ["UPDATE previews SET encryption = 'rot13'"], :f, [:previews, :merge],
     []},
    # signatures
    {"a signature's scope outside the domain", ["UPDATE signatures SET scope = 'file'"], :f, @sig_reads, []},
    {"a signature's scheme outside the domain", ["UPDATE signatures SET scheme = 'rsa'"], :f, @sig_reads, []},
    {"a container signature with a version", ["UPDATE signatures SET scope = 'container'"], :f, @sig_reads, []},
    {"an ed25519 public key of 31 bytes", ["UPDATE signatures SET public_key = substr(public_key, 2)"], :f, @sig_reads,
     []},
    {"an ed25519 signature of 63 bytes", ["UPDATE signatures SET signature = substr(signature, 2)"], :f, @sig_reads,
     []},
    {"a signer of 1 KiB + 1", ["UPDATE signatures SET signer = printf('%.1025c', 's')"], :f, @sig_reads, []},
    # tombstones
    {"a tombstone's kind outside the domain", ["UPDATE tombstones SET kind = 'file'"], :f, [:merge], []},
    {"a version tombstone without a file", ["UPDATE tombstones SET kind = 'version'"], :f, [:merge], []},
    {"a node tombstone with a file", ["UPDATE tombstones SET node_id = id"], :f, [:merge], []},
    {"a tombstone ID of 1 byte", ["UPDATE tombstones SET id = x'01'"], :f, [:merge], []},
    # extension tables
    {"an extension table name outside the domain", ["UPDATE extension_tables SET name = 'Notes'"], :f, [:ext, :merge],
     []},
    {"an empty extension purpose", ["UPDATE extension_tables SET purpose = ''"], :f, [:ext, :merge], []},
    {"an empty extension owner", ["UPDATE extension_tables SET owner = ''"], :f, [:ext, :merge], []},
    # encryption keys
    {"a kdf outside the domain", ["UPDATE encryption_keys SET kdf = 'scrypt'"], :f, @key_reads, []},
    {"argon2id without kdf_params", ["UPDATE encryption_keys SET kdf = 'argon2id'"], :f, @key_reads, []},
    {"raw with kdf_params", ["UPDATE encryption_keys SET kdf_params = '{}'"], :f, @key_reads, []},
    {"a wrapping ID of 1 byte", ["UPDATE encryption_keys SET id = x'01'"], :f, @key_reads, []},
    {"a key ID of 1 byte", ["UPDATE encryption_keys SET key_id = x'01'"], :f, @key_reads, []},
    {"a key label of 1 KiB + 1", ["UPDATE encryption_keys SET label = printf('%.1025c', 'l')"], :f, @key_reads, []}
  ]

  # a read the case does not name may succeed or fail with any of the
  # format's codes
  @all_reads [
    :node,
    :children,
    :versions,
    :read,
    :stream,
    :export,
    :merge,
    :check,
    :dump,
    :props,
    :cprops,
    :previews,
    :sigs,
    :verify,
    :keys,
    :unlock,
    :ext
  ]

  @key :binary.copy(<<0>>, 32)

  setup_all do
    dir = Path.join(System.tmp_dir!(), "amqhora-damaged-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    base = Path.join(dir, "base.amqhora")
    empty = Path.join(dir, "empty.amqhora")
    :ok = Amqhora.close(Amqhora.create!(base))
    # the same container, for merges that read every row
    File.cp!(base, empty)
    c = Amqhora.open!(base)
    d = Amqhora.create_folder!(c, @root, "d")
    f = Amqhora.create_file!(c, d, "f")
    {:ok, _} = Amqhora.write(c, f, "one", media_type: "text/plain", comment: "c", author: "a")
    {:ok, head} = Amqhora.write(c, f, "two")
    :ok = NodeProperties.set(c, f, "k", "v")
    :ok = Properties.set(c, "ck", "cv")
    :ok = Previews.set(c, f, <<0x89, "PNG\r\n", 0x1A, "\n", "t">>, 64)
    {:ok, sig} = Signatures.sign_version(c, f, head, :binary.copy(<<0>>, 32), "s")
    :ok = Extensions.register(c, "x_notes", "notes", "app")
    g = Amqhora.create_file!(c, @root, "g")
    :ok = Trash.delete(c, g)
    :ok = Trash.purge(c, g)
    g2 = Amqhora.create_file!(c, @root, "g2")
    :ok = Trash.delete(c, g2)
    {:ok, _} = Encryption.add_key(c, @key, "app")
    :ok = Amqhora.close(c)
    %{dir: dir, base: base, empty: empty, d: d, f: f, sig: sig}
  end

  for {{name, damage, target, corrupt, ok}, i} <- Enum.with_index(@cases) do
    test "read-only with #{name}", ctx do
      path = Path.join(ctx.dir, "damaged-#{unquote(i)}.amqhora")
      File.cp!(ctx.base, path)
      damage!(path, unquote(damage))

      {node, parent} =
        case unquote(target) do
          :f -> {ctx.f, ctx.d}
          :d -> {ctx.d, @root}
          :root -> {@root, @root}
        end

      r = Amqhora.open!(path, read_only: true)

      try do
        wrong =
          for read <- @all_reads,
              got = outcome(fn -> run(read, r, path, node, parent, ctx) end),
              not expected?(read, got, unquote(corrupt), unquote(ok)),
              do: "#{read}: #{inspect(got)}"

        assert wrong == []
      after
        Amqhora.close(r)
      end
    end
  end

  defp expected?(read, got, corrupt, ok) do
    cond do
      read in corrupt -> got == :corrupt
      read in ok -> got == :ok
      true -> is_atom(got)
    end
  end

  defp run(:node, r, _, node, _, _), do: Amqhora.node(r, node)
  defp run(:children, r, _, _, parent, _), do: Amqhora.children(r, parent)
  defp run(:versions, r, _, _, _, ctx), do: Amqhora.versions(r, ctx.f)
  defp run(:read, r, _, _, _, ctx), do: Amqhora.read(r, ctx.f)

  defp run(:stream, r, _, _, _, ctx) do
    with {:ok, s} <- Amqhora.stream(r, ctx.f), do: {:ok, Enum.to_list(s)}
  end

  defp run(:export, r, _, _, _, ctx) do
    out = Path.join(ctx.dir, "export-#{System.unique_integer([:positive])}.zip")

    try do
      Amqhora.Exchange.export_to(r, out, :zip)
    after
      File.rm(out)
    end
  end

  # into a copy that holds only the root, so that the merge reads every row
  defp run(:merge, _, path, _, _, ctx) do
    from = Amqhora.open!(path, read_only: true)
    into = Path.join(ctx.dir, "into-#{System.unique_integer([:positive])}.amqhora")
    File.cp!(ctx.empty, into)

    try do
      with :ok <- Encryption.unlock_with_key(from, @key) do
        w = Amqhora.open!(into)

        try do
          Amqhora.merge(w, from)
        after
          Amqhora.close(w)
        end
      end
    after
      Amqhora.close(from)
      File.rm(into)
    end
  end

  defp run(:check, r, _, _, _, _), do: Amqhora.Maintenance.check(r, content: true)
  defp run(:dump, r, _, _, _, _), do: Testing.dump(r)
  defp run(:props, r, _, _, _, ctx), do: NodeProperties.all(r, ctx.f)
  defp run(:cprops, r, _, _, _, _), do: Properties.all(r)
  defp run(:previews, r, _, _, _, ctx), do: Previews.all(r, ctx.f)
  defp run(:sigs, r, _, _, _, _), do: Signatures.all(r)
  defp run(:verify, r, _, _, _, ctx), do: Signatures.verify(r, ctx.sig)
  defp run(:keys, r, _, _, _, _), do: Encryption.keys(r)
  defp run(:unlock, r, _, _, _, _), do: Encryption.unlock_with_key(r, @key)
  defp run(:ext, r, _, _, _, _), do: Extensions.all(r)

  # :ok, a format's code, or {:other, reason} for anything else
  defp outcome(read) do
    case read.() do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, %Error{code: code}} -> code
      other -> {:other, other}
    end
  rescue
    e in Error -> e.code
    e -> {:raised, e}
  catch
    kind, value -> {kind, value}
  end

  # damages the file with CHECK constraints, foreign keys and the triggers
  # set aside, then puts the triggers back
  defp damage!(path, damage) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'")
      {:ok, triggers} = Exqlite.Sqlite3.fetch_all(conn, stmt)
      :ok = Exqlite.Sqlite3.release(conn, stmt)

      statements =
        ["PRAGMA foreign_keys = 0", "PRAGMA ignore_check_constraints = 1"] ++
          Enum.map(triggers, fn [name, _] -> "DROP TRIGGER #{name}" end) ++
          damage ++ Enum.map(triggers, fn [_, sql] -> sql end)

      for s <- statements, do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end
end

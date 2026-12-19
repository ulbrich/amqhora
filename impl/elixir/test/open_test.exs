defmodule Amqhora.OpenTest do
  # Creating and opening beyond container_test.exs: what the info and the
  # options record, damaged and foreign files (rules R8–R10), read-only
  # opening, full sync, file names and another writer (Go's
  # container_test.go, readonly_test.go, fullsync_internal_test.go;
  # TypeScript's open.test.ts).
  use ExUnit.Case, async: true

  alias Amqhora.{Encryption, Error, ID, Testing}

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-open-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp code({:error, %Error{code: code}}), do: code
  defp code({:ok, c}), do: Amqhora.close(c) && :ok
  defp code(other), do: other

  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp one(conn, sql) do
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, sql)
    {:row, [v]} = Exqlite.Sqlite3.step(conn, stmt)
    :ok = Exqlite.Sqlite3.release(conn, stmt)
    v
  end

  defp created(dir) do
    path = Path.join(dir, "c-#{System.unique_integer([:positive])}.amqhora")
    :ok = Amqhora.close(Amqhora.create!(path))
    path
  end

  defp read_only_error?({:error, %Amqhora.SQLiteError{} = e}), do: Amqhora.SQLiteError.read_only?(e)
  defp read_only_error?(_), do: false

  defp unreadable do
    Stream.resource(fn -> flunk("the source was read") end, fn _ -> {:halt, nil} end, fn _ -> :ok end)
  end

  describe "creating" do
    test "records the info: the clock's time, the creator, the document type, the chunk size" do
      at = 1_796_725_800_000

      {:ok, c} =
        Testing.create(":memory:",
          clock: fn -> at end,
          created_by: "ExampleApp 2.3.0",
          document_type: "application/vnd.example.project"
        )

      info = Amqhora.info!(c)

      assert %{info | container_id: nil} == %Amqhora.Info{
               container_id: nil,
               format_version: Amqhora.format_version(),
               min_reader_version: Amqhora.format_version(),
               created_at: at,
               created_by: "ExampleApp 2.3.0",
               document_type: "application/vnd.example.project",
               chunk_size: Amqhora.default_chunk_size()
             }

      assert <<^at::48, _::80>> = info.container_id
      plain = Amqhora.create!(":memory:")
      assert %{document_type: nil, created_by: created_by} = Amqhora.info!(plain)
      assert created_by == "amqhora-elixir " <> Amqhora.package_version()
    end

    test "refuses options no container can have, and leaves no file", %{dir: dir} do
      path = Path.join(dir, "refused.amqhora")

      for opts <- [
            [chunk_size: Amqhora.max_chunk_size() + 1],
            [chunk_size: 1.5],
            [chunk_size: 0],
            [created_by: <<0xFF>>],
            [created_by: String.duplicate("x", 1025)],
            [document_type: "no type"]
          ] do
        assert_raise ArgumentError, fn -> Amqhora.create(path, opts) end
        assert_raise ArgumentError, fn -> Amqhora.create(":memory:", opts) end
      end

      for cost <- [{8, 0}, {7, 1}, {8, 17}, {1_048_577, 1}] do
        assert_raise ArgumentError, fn -> Testing.open(created(dir), argon2: cost) end
        assert_raise ArgumentError, fn -> Testing.create(":memory:", argon2: cost) end
      end

      refute File.exists?(path)
      c = Amqhora.create!(path, chunk_size: Amqhora.max_chunk_size(), created_by: String.duplicate("x", 1024))
      :ok = Amqhora.close(c)
    end

    test "leaves nothing when it fails after the file exists", %{dir: dir} do
      sub = Path.join(dir, "failing")
      File.mkdir_p!(sub)

      assert_raise RuntimeError, "no IDs", fn ->
        Testing.create(Path.join(sub, "c.amqhora"), ids: fn -> raise "no IDs" end)
      end

      assert File.ls!(sub) == []
    end

    test "takes a path with URI characters as a plain path", %{dir: dir} do
      sub = Path.join(dir, "uri")
      File.mkdir_p!(sub)
      path = Path.join(sub, "q?#% a.amqhora")
      :ok = Amqhora.close(Amqhora.create!(path))
      :ok = Amqhora.close(Amqhora.open!(path))
      assert File.ls!(sub) == ["q?#% a.amqhora"]
      uri = Path.join(sub, "file:x.amqhora")
      :ok = Amqhora.close(Amqhora.create!(uri))
      assert File.exists?(uri)
      :ok = Amqhora.close(Amqhora.open!(uri, read_only: true))
    end
  end

  describe "opening a damaged or foreign file" do
    test "finds damaged meta: not a container", %{dir: dir} do
      for sql <- [
            "UPDATE meta SET value = 'x' WHERE key = 'chunk_size'",
            "UPDATE meta SET value = '67108865' WHERE key = 'chunk_size'",
            "DELETE FROM meta WHERE key = 'container_id'",
            "UPDATE meta SET value = 'soon' WHERE key = 'created_at'",
            "UPDATE meta SET value = '8640000000000001' WHERE key = 'created_at'",
            "UPDATE meta SET value = ' 1' WHERE key = 'created_at'",
            "UPDATE meta SET value = 'one' WHERE key = 'min_reader_version'",
            "UPDATE meta SET value = '1.' WHERE key = 'format_version'",
            "UPDATE meta SET value = 'Amqhora' WHERE key = 'format'",
            "DROP TABLE meta"
          ] do
        path = created(dir)
        sql!(path, sql)
        assert code(Amqhora.open(path)) == :not_a_container, sql
      end

      # extra keys, also ones that only look like a known key, do not count
      path = created(dir)
      sql!(path, "INSERT INTO meta (key, value) VALUES ('﻿min_reader_version', '99')")
      assert code(Amqhora.open(path)) == :ok
    end

    test "checks the header", %{dir: dir} do
      for {sql, want} <- [
            {"PRAGMA application_id = 1", :not_a_container},
            {"PRAGMA user_version = 2", :unsupported_version},
            {"PRAGMA user_version = 0", :not_a_container}
          ] do
        path = created(dir)
        sql!(path, sql)
        assert code(Amqhora.open(path)) == want, sql
      end
    end

    test "refuses schema objects of others and a changed schema (R9, R12)", %{dir: dir} do
      for sql <- [
            "CREATE TRIGGER evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
            "DROP TABLE encryption_keys",
            "DROP TRIGGER nodes_tombstone",
            "CREATE TRIGGER sqliteXevil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
            "PRAGMA writable_schema = ON; INSERT INTO sqlite_schema VALUES ('trigger', 'sqlite_evil', 'nodes', 0, " <>
              "'CREATE TRIGGER sqlite_evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END')",
            "ALTER TABLE nodes ADD COLUMN extra TEXT",
            "CREATE INDEX x_nodes_created ON nodes(created_at)",
            "CREATE TABLE app_data (k TEXT)",
            "DROP TABLE extension_tables",
            "CREATE INDEX cache_nodes_created ON nodes(created_at)",
            "DROP TRIGGER nodes_tombstone; CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes BEGIN SELECT 1; END",
            # U+00A0 instead of a space: one unknown column name to SQLite
            "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, 'node_id, blob_hash', " <>
              "'node_id,' || char(160) || 'blob_hash') WHERE name = 'versions_immutable'"
          ] do
        path = created(dir)
        sql!(path, sql)
        assert code(Amqhora.open(path)) == :not_a_container, sql
      end

      path = created(dir)

      sql!(
        path,
        "CREATE TABLE x_app_data (k TEXT); CREATE INDEX x_app_data_k ON x_app_data(k); " <>
          "CREATE TABLE x_app_log (id INTEGER PRIMARY KEY AUTOINCREMENT, t TEXT); " <>
          "INSERT INTO x_app_log (t) VALUES ('x'); ANALYZE; " <>
          "CREATE TABLE cache_thumbs (k TEXT); CREATE INDEX cache_thumbs_k ON cache_thumbs(k); " <>
          "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, " <>
          "node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2'); " <>
          "INSERT INTO cache_search (name) VALUES ('x')"
      )

      assert code(Amqhora.open(path)) == :ok
    end

    test "finds damaged pages: CORRUPT", %{dir: dir} do
      path = Path.join(dir, "pages.amqhora")
      c = Amqhora.create!(path)
      for i <- 0..199, do: Amqhora.create_folder!(c, @root, "folder #{i}")
      :ok = Amqhora.close(c)
      b = File.read!(path)
      <<_::binary-16, page_size::16, _::binary>> = b

      damaged =
        Enum.reduce(2..(div(byte_size(b), page_size) - 1)//2, b, fn page, acc ->
          from = (page - 1) * page_size + 100
          n = page_size - 100
          <<head::binary-size(^from), _::binary-size(^n), tail::binary>> = acc
          head <> :binary.copy(<<0xAB>>, n) <> tail
        end)

      File.write!(path, damaged)
      assert code(Amqhora.open(path)) == :corrupt
    end

    # PRAGMA quick_check checks CHECK constraints only on a connection that
    # may write: a read-only open does not find a broken one (R10)
    test "finds a broken CHECK constraint only when it may write", %{dir: dir} do
      path = Path.join(dir, "ro-check.amqhora")
      c = Amqhora.create!(path)
      {:ok, _} = Amqhora.create_file(c, @root, "a.txt", content: "hello", media_type: "text/plain")
      :ok = Amqhora.close(c)
      sql!(path, ["PRAGMA ignore_check_constraints = 1", "UPDATE blobs SET size = -1"])
      assert code(Amqhora.open(path)) == :corrupt
      assert code(Amqhora.open(path, read_only: true)) == :ok
    end

    test "finds a broken CHECK constraint behind a trigger: CORRUPT", %{dir: dir} do
      path = Path.join(dir, "check.amqhora")
      c = Amqhora.create!(path)
      Amqhora.create_file!(c, @root, "a.txt", content: "x", media_type: "text/plain")
      :ok = Amqhora.close(c)
      {:ok, conn} = Exqlite.Sqlite3.open(path)
      trigger = one(conn, "SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'")
      :ok = Exqlite.Sqlite3.close(conn)

      sql!(path, [
        "PRAGMA ignore_check_constraints = ON",
        "DROP TRIGGER versions_immutable",
        "UPDATE versions SET version = '1.0'",
        trigger
      ])

      assert code(Amqhora.open(path)) == :corrupt
    end
  end

  describe "read-only opening" do
    test "reads and unlocks, refuses every change, and never touches the file", %{dir: dir} do
      path = Path.join(dir, "ro.amqhora")
      {:ok, c} = Testing.create(path, chunk_size: 4, argon2: {8, 1})
      f = Amqhora.create_file!(c, @root, "a", content: "text", media_type: "text/plain")
      {:ok, _} = Encryption.add_password(c, "pw")
      s = Amqhora.create_file!(c, @root, "s", content: "sealed text", sealing: :sealed)
      {:ok, app} = Amqhora.open_app_connection(c)
      :ok = Exqlite.Sqlite3.execute(app, "CREATE TABLE x_t (v TEXT)")
      :ok = Exqlite.Sqlite3.close(app)
      :ok = Amqhora.close(c)
      before = File.read!(path)
      mtime = File.stat!(path, time: :posix).mtime
      r = Amqhora.open!(path, read_only: true)
      assert Amqhora.read_only?(r)
      assert Amqhora.read!(r, f) == "text"
      assert length(Amqhora.children!(r, @root)) == 2

      for {what, run} <- [
            rename: fn -> Amqhora.rename(r, f, "b") end,
            create_folder: fn -> Amqhora.create_folder(r, @root, "x") end,
            properties: fn -> Amqhora.Properties.set(r, "k", "v") end,
            write: fn -> Amqhora.write(r, f, "new") end,
            set_keep_copies: fn -> Amqhora.set_keep_copies(r, f, 1) end,
            trash: fn -> Amqhora.Trash.delete(r, f) end,
            copy: fn -> Amqhora.copy(r, f, @root, "c") end,
            compact: fn -> Amqhora.Maintenance.compact(r) end,
            collect_garbage: fn -> Amqhora.Maintenance.collect_garbage(r) end
          ] do
        assert read_only_error?(run.()), "#{what}"
      end

      :ok = Encryption.unlock(r, "pw")
      assert Amqhora.read!(r, s) == "sealed text"
      assert Amqhora.stream!(r, s) |> Enum.join() == "sealed text"
      # the app's connection is read-only too, and cannot switch to WAL
      {:ok, ro} = Amqhora.open_app_connection(r)
      assert one(ro, "SELECT count(*) FROM x_t") == 0
      assert {:error, _} = Exqlite.Sqlite3.execute(ro, "INSERT INTO x_t VALUES ('a')")
      assert {:error, _} = Exqlite.Sqlite3.execute(ro, "CREATE TABLE x_u (a)")
      :ok = Exqlite.Sqlite3.close(ro)
      assert_raise ArgumentError, fn -> Amqhora.open_app_connection(r, wal: true) end
      :ok = Amqhora.close(r)
      assert File.read!(path) == before
      assert File.stat!(path, time: :posix).mtime == mtime
      for extra <- ["-journal", "-wal", "-shm"], do: refute(File.exists?(path <> extra), extra)
    end

    test "fails a write with SQLite's error before its own checks and before it reads the source", %{dir: dir} do
      path = Path.join(dir, "ro-write.amqhora")
      c = Amqhora.create!(path)
      f = Amqhora.create_file!(c, @root, "a.txt")
      :ok = Amqhora.close(c)
      r = Amqhora.open!(path, read_only: true)
      missing = ID.parse!("00000000-0000-0000-0000-0000000000ff")

      for {what, run} <- [
            {"streamed write", fn -> Amqhora.write(r, f, {:stream, unreadable()}) end},
            {"streamed create_file", fn -> Amqhora.create_file(r, @root, "c", content: {:stream, unreadable()}) end},
            {"write to a missing file", fn -> Amqhora.write(r, missing, {:stream, unreadable()}) end},
            {"write with a bad media type", fn -> Amqhora.write(r, f, {:stream, unreadable()}, media_type: "bad") end},
            {"create in a missing folder",
             fn -> Amqhora.create_file(r, missing, "c", content: {:stream, unreadable()}) end},
            {"create with a taken name",
             fn -> Amqhora.create_file(r, @root, "a.txt", content: {:stream, unreadable()}, media_type: "bad") end},
            {"write from memory to a missing file", fn -> Amqhora.write(r, missing, "x", media_type: "bad") end},
            {"create from memory in a missing folder", fn -> Amqhora.create_file(r, missing, "c", content: "x") end},
            {"create_folder with a bad name", fn -> Amqhora.create_folder(r, @root, "a/b") end}
          ] do
        assert read_only_error?(run.()), what
      end
    end

    test "leaves a file in WAL mode as it is", %{dir: dir} do
      path = created(dir)
      sql!(path, "PRAGMA journal_mode = WAL")
      before = File.read!(path)
      # bytes 18 and 19 of the header: 2 in WAL mode
      assert <<_::binary-18, 2, 2, _::binary>> = before
      r = Amqhora.open!(path, read_only: true)
      assert Amqhora.children!(r, @root) == []
      :ok = Amqhora.close(r)
      assert File.read!(path) == before
      :ok = Amqhora.close(Amqhora.open!(path))
      assert <<_::binary-18, 1, _::binary>> = File.read!(path), "the container did not switch the file back (R6)"
    end

    test "fails for a missing file with the file system's error", %{dir: dir} do
      assert {:error, %File.Error{reason: :enoent}} = Amqhora.open(Path.join(dir, "missing.amqhora"), read_only: true)
    end
  end

  test "full sync reaches the container's connection and every app connection", %{dir: dir} do
    for on <- [false, true] do
      path = Path.join(dir, "sync-#{on}.amqhora")
      want = if on, do: 1, else: 0

      check = fn c, what ->
        {:ok, app} = Amqhora.open_app_connection(c)

        for pragma <- ["fullfsync", "checkpoint_fullfsync"] do
          own = Amqhora.Container.run!(c, &Amqhora.DB.value!(&1.conn, "PRAGMA #{pragma}"))
          assert own == want, "#{what}: #{pragma}"
          assert one(app, "PRAGMA #{pragma}") == want, "#{what}, app: #{pragma}"
        end

        :ok = Exqlite.Sqlite3.close(app)
      end

      c = Amqhora.create!(path, full_sync: on)
      check.(c, "create")
      :ok = Amqhora.close(c)
      o = Amqhora.open!(path, full_sync: on)
      check.(o, "open")
      :ok = Amqhora.close(o)
    end
  end

  test "another connection that writes is waited for", %{dir: dir} do
    path = created(dir)
    {:ok, conn} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(conn, "BEGIN IMMEDIATE")
    me = self()

    spawn(fn ->
      Process.sleep(300)
      :ok = Exqlite.Sqlite3.execute(conn, "COMMIT")
      send(me, :committed)
    end)

    c = Amqhora.open!(path)
    started = System.monotonic_time(:millisecond)
    Amqhora.create_folder!(c, @root, "after the lock")
    assert System.monotonic_time(:millisecond) - started >= 100, "did not wait"
    assert_receive :committed
    :ok = Exqlite.Sqlite3.close(conn)
    :ok = Amqhora.close(c)
  end

  test "closing forgets the data key", %{dir: dir} do
    path = Path.join(dir, "key.amqhora")
    {:ok, c} = Testing.create(path, argon2: {8, 1})
    {:ok, _} = Encryption.add_key(c, :binary.copy(<<7>>, 32))
    assert Encryption.unlocked?(c)
    :ok = Amqhora.close(c)
    refute Encryption.unlocked?(c)
    {:ok, again} = Testing.open(path, argon2: {8, 1})
    refute Encryption.unlocked?(again)
  end

  # Rule R10: every connection the library opens is defensive and bounded,
  # in memory, in a file, read-only and the app's own connection; and reads
  # double-quoted strings as SQLite's default build does (the extension of
  # c_src/amqhora_sqlite.c)
  test "every connection is defensive and bounded, and reads double-quoted strings", %{dir: dir} do
    path = Path.join(dir, "r10.amqhora")
    {:ok, c} = Amqhora.create(path)
    :ok = Amqhora.close(c)

    connections = [
      fn -> Amqhora.create(":memory:") end,
      fn -> Amqhora.open(path) end,
      fn -> Amqhora.open(path, read_only: true) end
    ]

    for open <- connections do
      {:ok, c} = open.()

      result =
        Amqhora.Container.run!(c, fn st ->
          sql = fn s ->
            try do
              {:ok, Amqhora.DB.all!(st.conn, s, [])}
            rescue
              e in Amqhora.SQLiteError -> {:error, e.message}
            end
          end

          # defensive: writable_schema stays off
          {:ok, _} = sql.("PRAGMA writable_schema = ON")

          %{
            writable_schema: sql.("PRAGMA writable_schema"),
            long_value: sql.("SELECT length(zeroblob(268435457))"),
            limit_value: sql.("SELECT length(zeroblob(268435456))"),
            long_sql: sql.("SELECT 1 -- " <> String.duplicate("x", 1_048_576)),
            double_quoted: sql.(~s|SELECT "word"|)
          }
        end)

      assert %{
               writable_schema: {:ok, [[0]]},
               long_value: {:error, too_big},
               limit_value: {:ok, [[268_435_456]]},
               long_sql: {:error, too_long},
               double_quoted: {:ok, [["word"]]}
             } = result

      assert too_big =~ "too big"
      assert too_long =~ "too long" or too_long =~ "too big"
      :ok = Amqhora.close(c)
    end

    {:ok, c} = Amqhora.open(path)
    {:ok, db} = Amqhora.open_app_connection(c)
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA writable_schema = ON")
    assert one(db, "PRAGMA writable_schema") == 0
    assert one(db, ~s|SELECT "word"|) == "word"
    assert {:error, _} = Exqlite.Sqlite3.execute(db, "UPDATE sqlite_schema SET sql = sql WHERE name = 'nodes'")
    Exqlite.Sqlite3.close(db)
    :ok = Amqhora.close(c)
  end
end

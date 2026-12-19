defmodule Amqhora.RobustnessTest do
  # Failures inside operations and damaged files: create and open failing
  # at every statement, sources that raise, damaged sizes, blobs and
  # chains, untrusted depth, and the limits the schema holds against an
  # app's own connection (Go's faults_internal_test.go, robustness_test.go,
  # hardening_test.go, labels_internal_test.go; TypeScript's
  # robustness.test.ts).
  # Runs on its own, after the other modules: its tests do thousands of
  # SQLite calls each, and exqlite runs every call on a dirty scheduler, so
  # beside the other modules on a busy machine they starved past ExUnit's
  # 60 seconds.
  use ExUnit.Case, async: false

  alias Amqhora.{Container, Encryption, Error, ID, Testing, Trash}

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-robust-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp code({:error, %Error{code: code}}), do: code
  defp code(other), do: other

  # runs SQL on a plain connection without foreign keys, as another program would
  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp app_sql(db, sql, values) do
    {:ok, stmt} = Exqlite.Sqlite3.prepare(db, sql)

    try do
      :ok = Exqlite.Sqlite3.bind(stmt, values)
      Exqlite.Sqlite3.step(db, stmt)
    after
      Exqlite.Sqlite3.release(db, stmt)
    end
  end

  defp raw(c), do: elem(Testing.raw_dump(c), 1)

  defp in_transaction?(c), do: Container.run!(c, &Exqlite.Sqlite3.transaction_status(&1.conn)) != {:ok, :idle}

  # a fault function that fails statement at and sends it to the test
  defp fault_at(at) do
    me = self()
    counter = :counters.new(1, [])

    fn sql ->
      :counters.add(counter, 1, 1)

      if :counters.get(counter, 1) == at do
        send(me, {:failed, sql})
        true
      else
        false
      end
    end
  end

  defp failed_statement do
    receive do
      {:failed, sql} -> sql
    after
      0 -> nil
    end
  end

  test "create and open failing at every statement leave no file, or a container that opens as before", %{dir: dir} do
    path = Path.join(dir, "c.amqhora")
    {:ok, c} = Testing.create(path, argon2: {8, 1})
    {:ok, _} = Encryption.add_password(c, "pw")
    Amqhora.create_file!(c, @root, "a.txt", content: "a")
    want = raw(c)
    :ok = Amqhora.close(c)

    steps = [
      {:create, fn at -> Testing.create(Path.join(dir, "new-#{at}.amqhora"), argon2: {8, 1}, fault: fault_at(at)) end},
      {:open, fn at -> Testing.open(path, argon2: {8, 1}, fault: fault_at(at)) end},
      {:open_read_only, fn at -> Testing.open(path, argon2: {8, 1}, read_only: true, fault: fault_at(at)) end}
    ]

    for {name, step} <- steps do
      Enum.reduce_while(1..10_000, nil, fn at, _ ->
        result = step.(at)
        failed = failed_statement()

        case result do
          {:ok, opened} ->
            :ok = Amqhora.close(opened)
            if failed == nil, do: {:halt, assert(at > 1, "#{name}: no statement ran")}, else: {:cont, nil}

          {:error, _} ->
            assert failed != nil, "#{name}: #{inspect(result)} without a failed statement"

            if name == :create do
              refute File.exists?(Path.join(dir, "new-#{at}.amqhora")),
                     "#{name}: statement #{at} (#{failed}) failed, and the file was left"
            else
              {:ok, again} = Testing.open(path, argon2: {8, 1})
              assert raw(again) == want, "#{name}: statement #{at} (#{failed})"
              :ok = Amqhora.close(again)
            end

            {:cont, nil}
        end
      end)
    end
  end

  test "a source that raises changes nothing" do
    {:ok, failing} = Agent.start_link(fn -> false end)
    check = fn -> if Agent.get(failing, & &1), do: raise("a source failed") end
    ids = :counters.new(1, [])

    {:ok, c} =
      Testing.create(":memory:",
        argon2: {8, 1},
        clock: fn ->
          check.()
          1_700_000_000_000
        end,
        ids: fn ->
          check.()
          :counters.add(ids, 1, 1)
          <<0x0190F5E27B1C7D3E8F00::80, :counters.get(ids, 1)::48>>
        end,
        random: fn n ->
          check.()
          :binary.copy(<<7>>, n)
        end
      )

    {:ok, _} = Encryption.add_password(c, "pw")
    f = Amqhora.create_file!(c, @root, "f")
    before = raw(c)
    Agent.update(failing, fn _ -> true end)

    for run <- [
          fn -> Amqhora.create_folder(c, @root, "x") end,
          fn -> Amqhora.write(c, f, "x", sealing: :sealed) end,
          fn -> Amqhora.write(c, f, {:stream, ["x"]}, sealing: :sealed) end,
          fn -> Amqhora.rename(c, f, "g") end,
          fn -> Trash.delete(c, f) end
        ] do
      assert_raise RuntimeError, "a source failed", run
      refute in_transaction?(c)
    end

    Agent.update(failing, fn _ -> false end)
    assert raw(c) == before
    Amqhora.create_folder!(c, @root, "x")
    Amqhora.write!(c, f, "x", sealing: :sealed)
  end

  describe "damaged content" do
    test "of a size beyond the content is CORRUPT, without reading that much", %{dir: dir} do
      path = Path.join(dir, "size.amqhora")
      c = Amqhora.create!(path)
      f = Amqhora.create_file!(c, @root, "f", content: "x")
      {:ok, db} = Amqhora.open_app_connection(c)
      :ok = Exqlite.Sqlite3.execute(db, "UPDATE blobs SET size = 1 << 50")
      assert code(Amqhora.read(c, f)) == :corrupt
      :ok = Exqlite.Sqlite3.close(db)
    end

    test "of a missing blob is CORRUPT", %{dir: dir} do
      path = Path.join(dir, "missing.amqhora")
      c = Amqhora.create!(path)
      f = Amqhora.create_file!(c, @root, "f", content: "x")
      :ok = Amqhora.close(c)
      sql!(path, "DELETE FROM blobs")
      c = Amqhora.open!(path)
      assert code(Amqhora.versions(c, f)) == :corrupt
      assert code(Amqhora.read(c, f)) == :corrupt
      assert code(Amqhora.stream(c, f)) == :corrupt
    end

    test "that is compressed needs a newer library", %{dir: dir} do
      path = Path.join(dir, "deflate.amqhora")
      c = Amqhora.create!(path)
      f = Amqhora.create_file!(c, @root, "f", content: "x")
      sql!(path, "UPDATE blobs SET compression = 'deflate'")
      assert code(Amqhora.read(c, f)) == :unsupported_version
      assert code(Amqhora.stream(c, f)) == :unsupported_version
    end
  end

  # a read-only open does not check CHECK constraints, so a damaged node row
  # reaches the reads (G4): an ID that is not 16 bytes, a name that is
  # neither text nor bytes, a flag that is not 0 or 1
  for {what, damage} <- [
        {"a short ID", "UPDATE nodes SET id = x'01' WHERE name = 'e'"},
        {"a name that is a number", "UPDATE nodes SET name = 5 WHERE name = 'e'"},
        {"a flag of 2", "UPDATE nodes SET is_deletable = 2 WHERE name = 'e'"}
      ] do
    test "a node row with #{what} is CORRUPT when read", %{dir: dir} do
      path = Path.join(dir, "row.amqhora")
      c = Amqhora.create!(path)
      Amqhora.create_file!(c, @root, "e")
      :ok = Amqhora.close(c)
      sql!(path, ["PRAGMA ignore_check_constraints = 1", "PRAGMA foreign_keys = 0", unquote(damage)])
      c = Amqhora.open!(path, read_only: true)
      assert code(Amqhora.children(c, @root)) == :corrupt
      assert code(Amqhora.all_children(c, @root)) == :corrupt
      :ok = Amqhora.close(c)
    end
  end

  # columns without a CHECK on their length: such an ID is damage (G4) to
  # every read and to a merge in either direction, also when opened to write
  test "an ID of another length in a column without a CHECK is CORRUPT", %{dir: dir} do
    base = Path.join(dir, "base.amqhora")
    c = Amqhora.create!(base)
    f = Amqhora.create_file!(c, @root, "f", content: "one")
    {:ok, _} = Amqhora.write(c, f, "two")
    {:ok, _} = Amqhora.Signatures.sign_version(c, f, Amqhora.node!(c, f).head, :binary.copy(<<1>>, 32))
    :ok = Amqhora.NodeProperties.set(c, f, "k", "v")
    :ok = Amqhora.close(c)

    for {damage, reads} <- [
          {"UPDATE versions SET parent_id = x'01' WHERE parent_id IS NOT NULL",
           [&Amqhora.versions(&1, f), &Amqhora.read(&1, f)]},
          {"UPDATE signatures SET version_id = x'01'", [&Amqhora.Signatures.all/1]},
          {"UPDATE nodes SET head_version_id = x'01' WHERE parent_id IS NOT NULL",
           [&Amqhora.Search.query(&1, "one"), &Amqhora.node(&1, f)]},
          {"UPDATE node_properties SET node_id = x'01'", []}
        ] do
      path = Path.join(dir, "short-#{System.unique_integer([:positive])}.amqhora")
      File.cp!(base, path)
      {:ok, conn} = Exqlite.Sqlite3.open(path)
      {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'")
      {:ok, triggers} = Exqlite.Sqlite3.fetch_all(conn, stmt)
      :ok = Exqlite.Sqlite3.release(conn, stmt)
      Exqlite.Sqlite3.close(conn)
      # the triggers set aside while the damage is done
      sql!(
        path,
        ["PRAGMA foreign_keys = 0"] ++
          Enum.map(triggers, fn [name, _] -> "DROP TRIGGER #{name}" end) ++
          [damage] ++ Enum.map(triggers, fn [_, sql] -> sql end)
      )

      d = Amqhora.open!(path)
      for read <- reads, do: assert(code(read.(d)) == :corrupt, damage)
      other = Amqhora.open!(base)
      assert code(Amqhora.merge(d, other)) == :corrupt, damage
      assert code(Amqhora.merge(other, d)) == :corrupt, damage
      Enum.each([d, other], &Amqhora.close/1)
    end
  end

  test "a sealed name reads as empty while the container is locked", %{dir: dir} do
    path = Path.join(dir, "sealed.amqhora")
    c = Amqhora.create!(path)
    f = Amqhora.create_file!(c, @root, "a")
    :ok = Amqhora.close(c)

    sql!(path, [
      "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, created_at) " <>
        "VALUES (randomblob(16), randomblob(16), 'raw', x'00', 0)",
      "UPDATE nodes SET name = randomblob(70), name_mac = randomblob(32) WHERE type = 'file'"
    ])

    c = Amqhora.open!(path)
    assert %{name_sealed: true, name: ""} = Amqhora.node!(c, f)

    for run <- [
          fn -> Amqhora.path_of(c, f) end,
          fn -> Amqhora.node_at(c, "a") end,
          fn -> Amqhora.create_file(c, @root, "b") end,
          fn -> Amqhora.rename(c, f, "b") end
        ] do
      assert code(run.()) == :locked
    end

    assert Enum.any?(Testing.dump!(c)["nodes"], &(&1["name_sealed"] and &1["name"] == nil and &1["name_mac"] != nil))
  end

  defp deep_id(k), do: <<0x7F, 0::88, k::32>>

  # a chain of folders below the root: node k is k levels deep
  defp deep_chain_into(path, levels) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(conn, "BEGIN")

    {:ok, stmt} =
      Exqlite.Sqlite3.prepare(
        conn,
        "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " <>
          "VALUES (?, ?, 'folder', 'd', 0, 0, 0)"
      )

    for k <- levels..1//-1 do
      :ok = Exqlite.Sqlite3.bind(stmt, [{:blob, deep_id(k)}, {:blob, if(k == 1, do: @root, else: deep_id(k - 1))}])
      :done = Exqlite.Sqlite3.step(conn, stmt)
      :ok = Exqlite.Sqlite3.reset(stmt)
    end

    :ok = Exqlite.Sqlite3.release(conn, stmt)
    :ok = Exqlite.Sqlite3.execute(conn, "COMMIT")
    :ok = Exqlite.Sqlite3.close(conn)
  end

  test "a tree 10,000 levels deep fails a copy with NESTED_TOO_DEEP and changes nothing", %{dir: dir} do
    path = Path.join(dir, "deep.amqhora")
    :ok = Amqhora.close(Amqhora.create!(path))
    deep_chain_into(path, 10_000)
    c = Amqhora.open!(path)
    before = raw(c)
    assert code(Amqhora.copy(c, deep_id(1), @root, "copy")) == :nested_too_deep
    assert raw(c) == before
    # walks down the tree end on such a tree too
    :ok = Trash.delete!(c, deep_id(1))
    assert {:ok, true} = Trash.contains?(c, deep_id(10_000))
  end

  test "a chain of parents that does not end has no path: CORRUPT", %{dir: dir} do
    path = Path.join(dir, "cycle.amqhora")
    :ok = Amqhora.close(Amqhora.create!(path))
    deep_chain_into(path, 257)

    sql!(
      path,
      "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES " <>
        "(X'7f0000000000000000000000ffff0001', X'7f0000000000000000000000ffff0002', 'folder', 'a', 0, 0, 0), " <>
        "(X'7f0000000000000000000000ffff0002', X'7f0000000000000000000000ffff0001', 'folder', 'b', 0, 0, 0)"
    )

    c = Amqhora.open!(path)
    assert length(String.split(Amqhora.path_of!(c, deep_id(255)), "/")) == 255
    assert code(Amqhora.path_of(c, deep_id(256))) == :corrupt
    assert code(Amqhora.path_of(c, deep_id(257))) == :corrupt
    cycle = ID.parse!("7f0000000000000000000000ffff0001")
    assert code(Amqhora.path_of(c, cycle)) == :corrupt
    # a copy walks down without recursion and finds the loop
    assert code(Amqhora.copy(c, cycle, @root, "copy")) == :corrupt
  end

  test "a version that is its own parent prunes as keeping every version does", %{dir: dir} do
    kept =
      for keep <- ["NULL", "9223372036854775807"] do
        path = Path.join(dir, "self-#{keep}.amqhora")
        c = Amqhora.create!(path)
        f = Amqhora.create_file!(c, @root, "f")
        :ok = Amqhora.set_keep_copies!(c, f, :all)
        v = for k <- 0..3, do: Amqhora.write!(c, f, "v#{k}")
        :ok = Amqhora.close(c)

        sql!(path, [
          "UPDATE versions SET parent_id = id WHERE id = X'#{ID.hex(Enum.at(v, 1))}'",
          "UPDATE nodes SET keep_copies = #{keep} WHERE id = X'#{ID.hex(f)}'"
        ])

        r = Amqhora.open!(path)
        Amqhora.write!(r, f, "new")
        now = Enum.map(Amqhora.versions!(r, f), & &1.id)
        :ok = Amqhora.close(r)
        Enum.map(v, &(&1 in now))
      end

    assert [same, same] = kept
  end

  test "version strings are found next to many tombstones, and those of hard-deleted versions are never used again" do
    c = Amqhora.create!(":memory:")
    file = Amqhora.create_file!(c, @root, "a.txt")
    label = fn v -> Amqhora.version!(c, v).version end
    write = fn s -> Amqhora.write!(c, file, s) end
    :ok = Amqhora.set_keep_copies!(c, file, 0)
    write.("0")

    head =
      Enum.reduce(2..1000, nil, fn i, _ ->
        head = write.(Integer.to_string(i))
        assert label.(head) == Integer.to_string(i)
        head
      end)

    assert length(Testing.dump!(c)["tombstones"]) == 999
    :ok = Amqhora.set_keep_copies!(c, file, :all)
    next = write.("next")
    assert label.(next) == "1001"
    :ok = Amqhora.set_head!(c, file, head)
    b1 = write.("b1")
    :ok = Amqhora.set_head!(c, file, head)
    b2 = write.("b2")
    assert [label.(b1), label.(b2)] == ["1000.1.1", "1000.2.1"]
    :ok = Amqhora.set_head!(c, file, head)
    :ok = Trash.delete_version!(c, file, b1)
    :ok = Trash.delete_version!(c, file, b2)
    :ok = Trash.empty!(c)
    assert label.(write.("b3")) == "1000.3.1", "branches of hard-deleted versions count"
    # the incremented string of a head without a child, but hard-deleted
    :ok = Amqhora.set_head!(c, file, next)
    after_next = write.("after")
    assert label.(after_next) == "1002"
    :ok = Amqhora.set_head!(c, file, next)
    :ok = Trash.delete_version!(c, file, after_next)
    :ok = Trash.empty!(c)
    branch = write.("branch")
    assert label.(branch) == "1001.1.1"
    assert label.(write.("on")) == "1001.1.2"
    # a head with a child branches below it
    :ok = Amqhora.set_head!(c, file, branch)
    assert label.(write.("again")) == "1001.1.1.1.1"
  end

  test "an app's own connection cannot break the limits of the format's tables (R13)", %{dir: dir} do
    path = Path.join(dir, "limits.amqhora")
    c = Amqhora.create!(path)
    {:ok, db} = Amqhora.open_app_connection(c)
    f = Amqhora.create_file!(c, @root, "a.txt", content: "a", media_type: "text/plain")
    [[hash]] = Container.run!(c, &Amqhora.DB.all!(&1.conn, "SELECT blob_hash FROM versions"))

    insert =
      "INSERT INTO versions (id, node_id, version, blob_hash, media_type, comment, created_by, created_at) " <>
        "VALUES (randomblob(16), ?, '9', ?, ?, ?, ?, 0)"

    long = &String.duplicate("x", &1)

    for [media_type, comment, author] <- [
          ["text/" <> long.(251), "", ""],
          ["plain", "", ""],
          ["text/plain", long.(65_537), ""],
          ["text/plain", "", long.(1025)]
        ] do
      assert {:error, message} = app_sql(db, insert, [{:blob, f}, {:blob, hash}, media_type, comment, author])
      assert message =~ "CHECK constraint failed"
    end

    assert :done = app_sql(db, insert, [{:blob, f}, {:blob, hash}, "text/" <> long.(250), long.(65_536), long.(1024)])

    assert {:error, message} =
             app_sql(
               db,
               "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, label, created_at) " <>
                 "VALUES (randomblob(16), randomblob(16), 'raw', x'00', ?, 0)",
               [long.(1025)]
             )

    assert message =~ "CHECK constraint failed"

    assert {:error, message} =
             app_sql(
               db,
               "INSERT INTO signatures (id, scope, scheme, signer, payload, signature, created_at) " <>
                 "VALUES (randomblob(16), 'container', 'cms', ?, x'00', x'00', 0)",
               [long.(1025)]
             )

    assert message =~ "CHECK constraint failed"
    assert Amqhora.read!(c, f) == "a"
    :ok = Exqlite.Sqlite3.close(db)
  end

  test "an app's rows go with the node they reference when it is purged", %{dir: dir} do
    path = Path.join(dir, "cascade.amqhora")
    c = Amqhora.create!(path)
    {:ok, db} = Amqhora.open_app_connection(c)

    :ok =
      Exqlite.Sqlite3.execute(
        db,
        "CREATE TABLE x_acme_uploads (node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, " <>
          "owner TEXT NOT NULL) STRICT"
      )

    file = Amqhora.create_file!(c, @root, "report.pdf")
    :done = app_sql(db, "INSERT INTO x_acme_uploads VALUES (?, ?)", [{:blob, file}, "jane"])
    :ok = Amqhora.close(c)
    r = Amqhora.open!(path)
    :ok = Trash.delete!(r, file)
    :ok = Trash.purge!(r, file)
    :ok = Amqhora.close(r)
    assert {:row, [0]} = app_sql(db, "SELECT count(*) FROM x_acme_uploads", [])
    :ok = Exqlite.Sqlite3.close(db)
  end

  test "a streamed write draws its IDs before the checks" do
    ids = :counters.new(1, [])

    {:ok, c} =
      Testing.create(":memory:",
        ids: fn ->
          :counters.add(ids, 1, 1)
          <<0x0190F5E27B1C7D3E8F00::80, :counters.get(ids, 1)::48>>
        end
      )

    missing = ID.parse!("0190f5e27b1c7d3e8f00ffffffffffff")
    before = :counters.get(ids, 1)
    assert code(Amqhora.create_file(c, missing, "f", content: {:stream, ["x"]})) == :not_found
    assert :counters.get(ids, 1) - before == 2, "streamed create_file"
    before = :counters.get(ids, 1)
    assert code(Amqhora.write(c, missing, {:stream, ["x"]})) == :not_found
    assert :counters.get(ids, 1) - before == 1, "streamed write"
  end

  test "format versions compare by number" do
    for {a, b, want} <- [
          {"1.0", "1.0", :eq},
          {"1.0", "1", :eq},
          {"1.2", "1.10", :lt},
          {"99999999999999999999", "1.0", :gt},
          {"01.0", "1.0", :eq}
        ] do
      assert Amqhora.State.compare_versions(a, b) == want, "#{a} #{b}"
    end
  end

  test "the last number of a version string increments" do
    for {a, b} <- [{"1", "2"}, {"9", "10"}, {"1.2.9", "1.2.10"}, {"1.99", "1.100"}, {"19.1.1", "19.1.2"}] do
      assert Amqhora.Content.increment_label(a) == b
    end
  end
end

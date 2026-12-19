defmodule Amqhora.MergeMaintenanceExtraTest do
  # What the conformance tests cannot reach in merging and maintenance,
  # beyond merge_test.exs and maintenance_test.exs: writing nothing when
  # nothing differs, keys taken and given back, damaged copies, opaque
  # values, the guards put back, speed on deep and large copies; check and
  # repair on damaged files, the optimisation indexes, and maintenance in a
  # read transaction (ported from the TypeScript, Go and Rust libraries'
  # tests).
  # Runs on its own, after the other modules: its tests do thousands of
  # SQLite calls each, and exqlite runs every call on a dirty scheduler, so
  # beside the other modules on a busy machine they starved past ExUnit's
  # 60 seconds.
  use ExUnit.Case, async: false

  alias Amqhora.{Container, DB, Encryption, Error, ID, Maintenance, Signatures, Testing}

  @root ID.root()
  @cheap [argon2: {8, 1}]
  @max_depth Amqhora.Validation.max_depth()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-mm-extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    counter = :counters.new(1, [])

    new_path = fn ->
      :counters.add(counter, 1, 1)
      Path.join(dir, "m#{:counters.get(counter, 1)}.amqhora")
    end

    %{dir: dir, new_path: new_path}
  end

  # --- helpers ---

  defp code({:error, %Error{code: code}}), do: code
  defp code(:ok), do: :ok
  defp code({:ok, _}), do: :ok
  defp code(other), do: other

  defp create!(path, opts \\ []), do: elem(Testing.create(path, Keyword.merge(@cheap, opts)), 1)
  defp open!(path, opts \\ []), do: elem(Testing.open(path, Keyword.merge(@cheap, opts)), 1)

  # a copy of c's file, opened anew (locked)
  defp copy_of(c, new_path) do
    path = new_path.()
    :ok = Testing.vacuum_into(c, path)
    open!(path)
  end

  defp exec!(c, sql), do: Container.run!(c, fn st -> DB.exec!(st.conn, sql) end)
  defp run!(c, sql, params), do: Container.run!(c, fn st -> DB.run!(st.conn, sql, params) end)
  defp query!(c, sql, params \\ []), do: Container.run!(c, fn st -> DB.all!(st.conn, sql, params) end)

  defp total_changes(c), do: hd(hd(query!(c, "SELECT total_changes()")))

  defp dump(c), do: elem(Testing.dump(c), 1)

  # the SQLite type and hex bytes of the value a query selects as v
  defp raw_value(c, query) do
    [[t, h]] = query!(c, "SELECT typeof(v), hex(v) FROM (#{query})")
    "#{t} #{h}"
  end

  # statements behind the library's back, with foreign keys and CHECK
  # constraints off and the trigger on moves dropped
  defp damage!(c, statements) do
    [[trigger]] = query!(c, "SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'")

    for q <-
          [
            "PRAGMA foreign_keys = 0",
            "PRAGMA ignore_check_constraints = 1",
            "DROP TRIGGER nodes_parent_update"
          ] ++
            List.wrap(statements) ++
            [trigger, "PRAGMA ignore_check_constraints = 0", "PRAGMA foreign_keys = 1"] do
      exec!(c, q)
    end
  end

  # runs SQL on a connection of its own, as another program would
  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp schema_sql(path) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for [name, sql] <- DB.all!(conn, "SELECT name, sql FROM sqlite_schema WHERE sql IS NOT NULL"),
          into: %{},
          do: {name, sql |> String.split() |> Enum.join(" ")}
    after
      DB.forget(conn)
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp kinds({:ok, problems}), do: Enum.map(problems, & &1.kind)

  # ID k with a tag in the first byte
  defp id(k, tag \\ 0x7F), do: <<tag, 0::88, k::32>>

  defp names(c, parent) do
    {:ok, children} = Amqhora.children(c, parent)
    children |> Enum.map(& &1.name) |> Enum.sort()
  end

  # --- merge ---

  describe "merge" do
    test "writes nothing when merging itself or an identical copy", %{new_path: new_path} do
      c = create!(":memory:")
      png = <<0x89, "PNG\r\n", 0x1A, "\n", "0123456789">>

      for i <- 0..4 do
        {:ok, f} = Amqhora.create_file(c, @root, "f#{i}")
        for w <- 0..3, do: {:ok, _} = Amqhora.write(c, f, "#{i} #{w}", media_type: "text/plain")
        :ok = Amqhora.Previews.set(c, f, png, 16)
      end

      {:ok, gone} = Amqhora.create_file(c, @root, "gone")
      :ok = Amqhora.Trash.purge(c, gone)
      :ok = Amqhora.Properties.set(c, "k", "v")
      # a merge keeps only content a version uses
      :ok = Maintenance.collect_garbage(c)
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      before = total_changes(a)
      plain = dump(a)
      assert {:ok, []} = Amqhora.merge(a, a)
      assert {:ok, []} = Amqhora.merge(a, b)
      assert total_changes(a) == before
      assert dump(a) == plain
    end

    test "merges edited copies: the locked one takes the key, and the guards are back after it",
         %{new_path: new_path} do
      c = create!(new_path.())
      {:ok, _} = Encryption.add_password(c, "pw")
      {:ok, f} = Amqhora.create_file(c, @root, "notes.md", sealed_name: true)
      {:ok, _} = Amqhora.write(c, f, "base", media_type: "text/markdown", sealing: :sealed)
      {:ok, folder} = Amqhora.create_folder(c, @root, "Plain")
      x = copy_of(c, new_path)
      # stays locked
      y_path = new_path.()
      :ok = Testing.vacuum_into(c, y_path)
      y = open!(y_path)
      :ok = Amqhora.close(c)
      :ok = Encryption.unlock(x, "pw")
      {:ok, _} = Amqhora.write(x, f, "from X", media_type: "text/markdown", sealing: :sealed)
      {:ok, _} = Amqhora.create_file(x, folder, "a.txt")
      {:ok, _} = Amqhora.create_file(y, folder, "a.txt")

      assert {:ok, [%{kind: :renamed, id: renamed}]} = Amqhora.merge(y, x)
      assert Encryption.unlocked?(y), "y did not take the key of x"
      assert {:ok, "from X"} = Amqhora.read(y, f)
      assert names(y, folder) == ["a (2).txt", "a.txt"]
      assert {:ok, %{name: "a (2).txt"}} = Amqhora.node(y, renamed)
      assert {:ok, []} = Amqhora.merge(y, x)

      other = create!(":memory:")
      assert code(Amqhora.merge(y, other)) == :other_container
      :ok = Amqhora.close(other)
      :ok = Amqhora.close(y)
      # the guards the merge set aside are back: the schema check on open passes
      z = open!(y_path)
      :ok = Encryption.unlock(z, "pw")
      assert {:ok, []} = Maintenance.check(z)
      :ok = Amqhora.close(z)
    end

    test "refuses two locked copies and two data keys, and gives back a key it took when it fails",
         %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      {:ok, _} = Encryption.add_password(a, "pw")
      :ok = Encryption.lock(a)
      assert code(Amqhora.merge(b, a)) == :locked
      # a data key of its own
      {:ok, _} = Encryption.add_password(b, "pw")
      assert code(Amqhora.merge(b, a)) == :wrong_key
      :ok = Encryption.unlock(a, "pw")
      :ok = Encryption.lock(b)
      assert code(Amqhora.merge(b, a)) == :wrong_key
      refute Encryption.unlocked?(b), "a failed merge left b unlocked"

      # the same key, but content in d that the merge cannot copy: e takes d's key, then gives it back
      d = copy_of(a, new_path)
      :ok = Encryption.unlock(d, "pw")
      e = copy_of(a, new_path)
      {:ok, _} = Amqhora.write(d, f, "only in d", media_type: "text/plain")
      damage!(d, "DELETE FROM blob_chunks")
      before = dump(e)
      assert code(Amqhora.merge(e, d)) == :corrupt
      refute Encryption.unlocked?(e), "a failed merge left e unlocked"
      assert dump(e) == before
    end

    test "refuses a copy whose root is damaged, after OTHER_CONTAINER and before WRONG_KEY", %{new_path: new_path} do
      cases = [
        {"tombstone", "INSERT INTO tombstones (id, kind) VALUES (zeroblob(16), 'node')"},
        {"missing", "UPDATE nodes SET id = x'01000000000000000000000000000099' WHERE id = zeroblob(16)"},
        {"not root",
         "UPDATE nodes SET type = 'folder', parent_id = x'01000000000000000000000000000001' WHERE id = zeroblob(16)"},
        {"parent", "UPDATE nodes SET parent_id = x'01000000000000000000000000000001' WHERE id = zeroblob(16)"}
      ]

      for {name, stmt} <- cases do
        c = create!(":memory:")
        {:ok, f} = Amqhora.create_file(c, @root, "f")
        {:ok, _} = Amqhora.write(c, f, "x", media_type: "text/plain")

        if name in ["not root", "parent"] do
          # a folder for the root to hang from
          exec!(
            c,
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " <>
              "VALUES (x'01000000000000000000000000000001', zeroblob(16), 'folder', 'up', 1, 1, 1)"
          )
        end

        a = copy_of(c, new_path)
        b = copy_of(c, new_path)
        damage!(b, stmt)
        dump_a = dump(a)
        dump_b = dump(b)
        assert code(Amqhora.merge(a, b)) == :corrupt, name
        assert code(Amqhora.merge(b, a)) == :corrupt, name
        assert dump(a) == dump_a, name
        assert dump(b) == dump_b, name
        other = create!(":memory:")
        assert code(Amqhora.merge(b, other)) == :other_container, name
        :ok = Amqhora.close(other)
        {:ok, _} = Encryption.add_password(a, "pw")
        {:ok, _} = Encryption.add_password(b, "pw")
        assert code(Amqhora.merge(a, b)) == :corrupt, name
        assert code(Amqhora.merge(b, a)) == :corrupt, name
        Enum.each([a, b, c], &Amqhora.close/1)
      end
    end

    test "merges node properties of any type the same way in both directions", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      {:ok, g} = Amqhora.create_file(c, @root, "g")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)

      prop = fn x, node, k, v ->
        run!(x, "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", [{:blob, node}, k, v])
      end

      prop.(a, f, "k", "1")
      prop.(a, f, "only-a", "a")
      prop.(a, f, "n", 7)
      prop.(a, f, "mixed", {:blob, <<1>>})
      prop.(a, g, "k", "a")
      prop.(b, f, "k", "2")
      prop.(b, f, "only-b", "b")
      prop.(b, f, "n", 6.5)
      prop.(b, f, "mixed", "text")
      prop.(b, g, "k", "b")
      :ok = Amqhora.Trash.purge(b, g)
      x = copy_of(a, new_path)
      y = copy_of(b, new_path)
      {:ok, _} = Amqhora.merge(x, b)
      {:ok, _} = Amqhora.merge(y, a)

      props = fn k ->
        for [n, key, v] <-
              query!(k, "SELECT lower(hex(node_id)), key, quote(value) FROM node_properties ORDER BY 1, 2"),
            do: "#{n} #{key}=#{v}"
      end

      h = ID.hex(f)
      want = ["#{h} k='2'", "#{h} mixed=X'01'", "#{h} n=7", "#{h} only-a='a'", "#{h} only-b='b'"]
      assert props.(x) == want
      assert props.(y) == want
    end

    test "keeps the compression of content it copies", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      {:ok, _} = Amqhora.write(b, f, "abc", media_type: "text/plain")
      exec!(b, "UPDATE blobs SET compression = 'deflate'")
      {:ok, _} = Amqhora.merge(a, b)
      assert [["deflate"]] = query!(a, "SELECT compression FROM blobs")
      assert code(Amqhora.read(a, f)) == :unsupported_version
    end

    test "drops a signature whose payload is not UTF-8", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      {:ok, v} = Amqhora.write(c, f, "abc", media_type: "text/plain")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      {:ok, sid} = Signatures.sign_version(b, f, v, <<0::256>>)
      exec!(b, "UPDATE signatures SET payload = x'ff'")
      # a never had the signature: nothing to report there; b loses it
      assert {:ok, []} = Amqhora.merge(a, b)
      assert {:ok, []} = Signatures.all(a)
      assert {:ok, [%{kind: :unsigned, id: ^sid}]} = Amqhora.merge(b, a)
      assert {:ok, []} = Signatures.all(b)
    end

    test "keeps the intact row of a signature in both copies, whichever way it merges", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      {:ok, v} = Amqhora.write(c, f, "abc", media_type: "text/plain")
      {:ok, sid} = Signatures.sign_version(c, f, v, <<0::256>>, "signer")
      {:ok, want} = Signatures.all(c)

      for intact_into <- [true, false] do
        intact = copy_of(c, new_path)
        damaged = copy_of(c, new_path)
        run!(damaged, "UPDATE signatures SET payload = CAST(x'ff' || payload AS BLOB) WHERE id = ?", [{:blob, sid}])
        {into, from} = if intact_into, do: {intact, damaged}, else: {damaged, intact}
        assert {:ok, []} = Amqhora.merge(into, from)
        assert {:ok, ^want} = Signatures.all(into)
        changes = total_changes(into)
        assert {:ok, []} = Amqhora.merge(into, from)
        assert total_changes(into) == changes, "merging again wrote"
      end
    end

    test "copies opaque values byte for byte in both directions", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      {:ok, v} = Amqhora.write(c, f, "abc", media_type: "text/plain")
      {:ok, _} = Encryption.add_password(c, "pw")
      bad = "CAST(x'61ff' AS TEXT)"

      cases = [
        {"role",
         fn b ->
           run!(b, "UPDATE nodes SET role = #{bad}, changed_at = changed_at + 1000 WHERE id = ?", [{:blob, f}])
         end, "SELECT role AS v FROM nodes WHERE id = x'#{ID.hex(f)}'"},
        {"node property value",
         fn b -> run!(b, "INSERT INTO node_properties VALUES (?, 'k', #{bad})", [{:blob, f}]) end,
         "SELECT value AS v FROM node_properties"},
        {"signer",
         fn b ->
           {:ok, _} = Signatures.sign_version(b, f, v, <<0::256>>, "s")
           exec!(b, "UPDATE signatures SET signer = #{bad}")
         end, "SELECT signer AS v FROM signatures"},
        {"label", fn b -> exec!(b, "UPDATE encryption_keys SET label = #{bad}") end,
         "SELECT label AS v FROM encryption_keys"},
        {"kdf_params",
         fn b ->
           {:ok, _} = Encryption.add_password(b, "pw2", "second")

           exec!(
             b,
             "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || " <>
               "', \"x\": \"' || #{bad} || '\"}' WHERE label = 'second'"
           )
         end, "SELECT kdf_params AS v FROM encryption_keys WHERE label = 'second'"}
      ]

      for {name, damage_it, query} <- cases do
        a = copy_of(c, new_path)
        b = copy_of(c, new_path)
        :ok = Encryption.unlock(a, "pw")
        :ok = Encryption.unlock(b, "pw")
        damage_it.(b)
        want = raw_value(b, query)
        assert {:ok, _} = Amqhora.merge(a, b), name
        assert raw_value(a, query) == want, "#{name}: merged in"
        # and the other way: the damaged copy takes the intact one in
        r = copy_of(c, new_path)
        :ok = Encryption.unlock(r, "pw")
        assert {:ok, _} = Amqhora.merge(b, r), name
        assert raw_value(b, query) == want, "#{name}: kept"
        Enum.each([a, b, r], &Amqhora.close/1)
      end
    end

    test "keeps the larger key label in both directions", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, _} = Encryption.add_password(c, "pw")

      for {x, y, want} <- [
            {"'a'", "'b'", "text 62"},
            {"'b'", "'ab'", "text 62"},
            {"NULL", "''", "text "},
            {"CAST(x'ff' AS TEXT)", "'z'", "text FF"}
          ],
          flip <- [false, true] do
        a = copy_of(c, new_path)
        b = copy_of(c, new_path)
        :ok = Encryption.unlock(a, "pw")
        :ok = Encryption.unlock(b, "pw")
        exec!(a, "UPDATE encryption_keys SET label = #{if flip, do: y, else: x}")
        exec!(b, "UPDATE encryption_keys SET label = #{if flip, do: x, else: y}")
        {:ok, _} = Amqhora.merge(a, b)
        assert raw_value(a, "SELECT label AS v FROM encryption_keys") == want, "#{x} #{y} flip #{flip}"
        changes = total_changes(a)
        {:ok, _} = Amqhora.merge(a, b)
        assert total_changes(a) == changes, "merging again wrote"
        Enum.each([a, b], &Amqhora.close/1)
      end
    end

    test "finds a version tombstone with a short node ID damaged, in either direction", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, _} = Amqhora.create_file(c, @root, "f")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      exec!(b, "INSERT INTO tombstones VALUES (x'0b000000000000000000000000000001', 'version', x'0102', '1')")
      assert code(Amqhora.merge(a, b)) == :corrupt
      assert code(Amqhora.merge(b, a)) == :corrupt
    end

    # a copy without keys that holds a sealed name (a damaged file) is
    # LOCKED for a merge that must seal the name anew, in either direction
    test "is LOCKED for a sealed name in copies without keys, and changes nothing", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, _} = Amqhora.create_file(c, @root, "f")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      exec!(b, "UPDATE nodes SET name = x'61', name_mac = zeroblob(32) WHERE parent_id IS NOT NULL")
      {dump_a, dump_b} = {dump(a), dump(b)}
      assert code(Amqhora.merge(a, b)) == :locked
      assert code(Amqhora.merge(b, a)) == :locked
      assert {dump(a), dump(b)} == {dump_a, dump_b}
    end

    test "fails if a guard it sets aside is missing", %{new_path: new_path} do
      x = create!(":memory:")
      {:ok, _} = Amqhora.create_file(x, @root, "a.txt")
      y = copy_of(x, new_path)
      {:ok, _} = Amqhora.create_file(x, @root, "b.txt")
      exec!(y, "DROP TRIGGER nodes_hard_delete")
      before = total_changes(y)
      assert code(Amqhora.merge(y, x)) == :corrupt
      assert total_changes(y) == before
    end

    test "refuses content with missing chunks before writing anything", %{new_path: new_path} do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      {:ok, _} = Amqhora.write(b, f, "only in b", media_type: "text/plain")
      damage!(b, "DELETE FROM blob_chunks")
      before = total_changes(a)
      assert code(Amqhora.merge(a, b)) == :corrupt
      assert total_changes(a) == before, "a failed merge wrote"
    end

    test "refuses a sealed chunk of the wrong length", %{new_path: new_path} do
      base = create!(new_path.(), chunk_size: 4)
      {:ok, _} = Encryption.add_password(base, "pw")
      {:ok, f} = Amqhora.create_file(base, @root, "f")
      x = copy_of(base, new_path)
      :ok = Encryption.unlock(x, "pw")
      {:ok, _} = Amqhora.write(base, f, "abcdefghij", media_type: "text/plain", sealing: :sealed)
      y = copy_of(base, new_path)
      damage!(y, "UPDATE blob_chunks SET data = substr(data, 2) WHERE seq = 1")
      before = total_changes(x)
      assert code(Amqhora.merge(x, y)) == :corrupt
      assert total_changes(x) == before, "a failed merge wrote"
      assert {:ok, []} = Amqhora.merge(x, copy_of(base, new_path))
      assert {:ok, "abcdefghij"} = Amqhora.read(x, f)
    end

    test "is refused in a read transaction, which it leaves unchanged", %{new_path: new_path} do
      c = create!(":memory:")
      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      {:ok, _} = Amqhora.create_folder(b, @root, "only in b")
      before = dump(a)

      for {into, from} <- [{a, b}, {b, a}] do
        {:ok, _} =
          Amqhora.read_transaction(into, fn -> assert_raise ArgumentError, fn -> Amqhora.merge(into, from) end end)
      end

      assert dump(a) == before
      assert {:ok, []} = Amqhora.merge(a, b)
      assert names(a, @root) == ["only in b"]
    end

    test "merges a chain of 10,000 folders, moving one folder per 255 levels", %{new_path: new_path} do
      a = create!(new_path.())
      b = copy_of(a, new_path)
      count = 10_000

      Container.run!(b, fn st ->
        DB.exec!(st.conn, "BEGIN")
        DB.exec!(st.conn, "PRAGMA defer_foreign_keys = ON")
        # bottom up, so that the triggers find no ancestors to walk
        for k <- 1..count do
          DB.run!(
            st.conn,
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " <>
              "VALUES (?, ?, 'folder', 'd', 0, 0, 0)",
            [{:blob, id(k)}, {:blob, if(k < count, do: id(k + 1), else: @root)}]
          )
        end

        DB.exec!(st.conn, "COMMIT")
      end)

      {took, {:ok, conflicts}} = :timer.tc(fn -> Amqhora.merge(a, b) end, :millisecond)
      # every move but the first leaves a folder named "d" in the root
      assert Enum.frequencies_by(conflicts, & &1.kind) == %{renamed: count - @max_depth, too_deep: count - @max_depth}
      # generous: the suite runs its tests side by side; quadratic time takes minutes
      assert took < 30_000, "merging took #{took} ms"
      assert {:ok, []} = Maintenance.check(a)
    end

    # the setup's 20,000 statements and 4,000 writes wait for SQLite's dirty
    # schedulers while the whole suite runs, which can take more than the
    # default minute; only the merge is timed
    @tag timeout: 300_000
    test "merges 4,000 files with 20 versions each in a few seconds", %{new_path: new_path} do
      files = 4000
      writes = 20
      c = create!(":memory:")
      key = fn k -> String.pad_leading(Integer.to_string(k), 16, "0") end

      ids =
        Container.run!(c, fn st ->
          DB.exec!(st.conn, "BEGIN")

          ids =
            for i <- 0..(files - 1) do
              f = key.(i + 1)

              DB.run!(
                st.conn,
                "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at, change_count) " <>
                  "VALUES (?, ?, 'file', ?, 0, ?, 0, ?)",
                [{:blob, f}, {:blob, @root}, "f#{i}", writes, writes]
              )

              content = "#{i} #{writes}"
              hash = :crypto.hash(:sha256, content)
              v = key.(files + i * writes + writes)
              DB.run!(st.conn, "INSERT INTO blobs (hash, size) VALUES (?, ?)", [{:blob, hash}, byte_size(content)])

              DB.run!(st.conn, "INSERT INTO blob_chunks VALUES (?, 0, ?, ?)", [
                {:blob, hash},
                byte_size(content),
                {:blob, content}
              ])

              DB.run!(
                st.conn,
                "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) " <>
                  "VALUES (?, ?, ?, ?, 'text/plain', ?)",
                [{:blob, v}, {:blob, f}, Integer.to_string(writes), {:blob, hash}, writes]
              )

              DB.run!(st.conn, "UPDATE nodes SET head_version_id = ? WHERE id = ?", [{:blob, v}, {:blob, f}])
              f
            end

          # the tombstones of the versions before the head, in one statement:
          # 76,000 statements would take a minute while the other tests run
          DB.run!(
            st.conn,
            "WITH RECURSIVE i(n) AS (SELECT 0 UNION ALL SELECT n + 1 FROM i WHERE n < ?1 - 1), " <>
              "w(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM w WHERE n < ?2 - 1) " <>
              "INSERT INTO tombstones SELECT CAST(printf('%016d', ?1 + i.n * ?2 + w.n) AS BLOB), 'version', " <>
              "CAST(printf('%016d', i.n + 1) AS BLOB), CAST(w.n AS TEXT) FROM i, w",
            [files, writes]
          )

          DB.exec!(st.conn, "COMMIT")
          ids
        end)

      a = copy_of(c, new_path)
      b = copy_of(c, new_path)
      # only for speed: no file of this test needs to survive a crash
      Enum.each([a, b], &exec!(&1, "PRAGMA synchronous = OFF"))

      ids
      |> Enum.with_index()
      |> Enum.each(fn {f, i} ->
        {:ok, _} = Amqhora.write(if(rem(i, 2) == 0, do: a, else: b), f, "#{i} new", media_type: "text/plain")
      end)

      {took, result} = :timer.tc(fn -> Amqhora.merge(a, b) end, :millisecond)
      assert {:ok, []} = result
      # generous: the suite runs its tests side by side; quadratic time takes minutes
      assert took < 30_000, "merging took #{took} ms"
      assert {:ok, []} = Maintenance.check(a)
    end

    test "merges a copy that pruned a long chain of versions", %{new_path: new_path} do
      a = create!(":memory:")
      {:ok, f} = Amqhora.create_file(a, @root, "f")
      :ok = Amqhora.set_keep_copies(a, f, :all)
      for k <- 0..2999, do: {:ok, _} = Amqhora.write(a, f, Integer.to_string(k), media_type: "text/plain")
      b = copy_of(a, new_path)
      :ok = Amqhora.set_keep_copies(b, f, 0)
      assert {:ok, [_]} = Amqhora.versions(b, f)
      assert {:ok, []} = Amqhora.merge(a, b)
      assert {:ok, [_]} = Amqhora.versions(a, f)
      assert {:ok, "2999"} = Amqhora.read(a, f)
    end

    test "numbers a write after a version string beyond 64 bits" do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      :ok = Amqhora.set_keep_copies(c, f, :all)
      {:ok, _} = Amqhora.write(c, f, "1", media_type: "text/plain")
      exec!(c, "UPDATE versions SET version = '99999999999999999999'")
      {:ok, _} = Amqhora.write(c, f, "2", media_type: "text/plain")
      {:ok, versions} = Amqhora.versions(c, f)
      assert List.last(versions).version == "100000000000000000000"
    end

    test "shortens a suffixed name to 255 bytes, keeping the extension if it can" do
      x255 = String.duplicate("x", 255)
      assert Amqhora.Merge.suffixed(x255, 2) == String.duplicate("x", 251) <> " (2)"
      assert byte_size(Amqhora.Merge.suffixed("a." <> String.duplicate("y", 252), 2)) == 255
      assert Amqhora.Merge.suffixed("notes.md", 2) == "notes (2).md"
      assert Amqhora.Merge.suffixed(".profile", 2) == ".profile (2)"
      assert Amqhora.Merge.suffixed("a", 10) == "a (10)"
      # 258 bytes
      long = String.duplicate("é", 127) <> ".txt"
      s = Amqhora.Merge.suffixed(long, 2)
      assert byte_size(s) <= 255 and String.ends_with?(s, " (2).txt") and String.valid?(s), s
      ext = "x." <> String.duplicate("y", 253)
      assert Amqhora.Merge.suffixed(ext, 2) == binary_part(ext, 0, 251) <> " (2)"
    end
  end

  # --- check and repair ---

  describe "check and repair" do
    test "find nothing in a healthy container" do
      c = create!(":memory:", chunk_size: 4)
      {:ok, _} = Amqhora.create_file(c, @root, "a.txt", content: "hello world", media_type: "text/plain")
      assert {:ok, []} = Maintenance.check(c)
      assert {:ok, []} = Maintenance.repair(c)
    end

    test "find text that is not UTF-8 once, and repair leaves it; U+FEFF first is text", %{new_path: new_path} do
      path = new_path.()
      c = create!(path, chunk_size: 4)
      {:ok, f} = Amqhora.create_file(c, @root, <<0xEF, 0xBB, 0xBF>> <> "é ✓ 😀.txt")
      :ok = Amqhora.NodeProperties.set(c, f, "title", "naïve")
      assert {:ok, []} = Maintenance.check(c, content: false)
      sql!(path, "UPDATE node_properties SET value = CAST(x'eda080' AS TEXT)")
      detail = "node_properties.value of #{ID.hex(f)} 7469746c65 is not UTF-8"
      assert {:ok, [%{kind: :invalid_text, detail: ^detail}]} = Maintenance.check(c, content: false)
      assert kinds(Maintenance.repair(c, content: false)) == [:invalid_text]
    end

    test "find orphans, and repair removes them", %{new_path: new_path} do
      path = new_path.()
      c = create!(path, chunk_size: 4)
      empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

      sql!(path, [
        "INSERT INTO blobs (hash, size) VALUES (x'#{empty}', 0)",
        "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)"
      ])

      assert {:ok, [%{kind: :foreign_key, detail: foreign}, %{kind: :orphaned_blob, detail: orphan}]} =
               Maintenance.check(c)

      assert orphan == "blob #{empty}"
      assert foreign =~ ~r/^node_properties row .* refers to a missing nodes$/
      assert {:ok, []} = Maintenance.repair(c)
      assert {:ok, []} = Maintenance.check(c)
    end

    test "find damaged content only when asked to read it, and repair leaves it", %{new_path: new_path} do
      path = new_path.()
      c = create!(path, chunk_size: 4)
      {:ok, _} = Amqhora.create_file(c, @root, "a.txt", content: "hello world", media_type: "text/plain")
      sql!(path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
      assert {:ok, [%{kind: :damaged_content, detail: detail}]} = Maintenance.check(c, content: true)
      assert detail =~ ~r/: the content does not match its hash$/
      assert {:ok, []} = Maintenance.check(c)
      sql!(path, "DELETE FROM blob_chunks WHERE seq = 1")
      assert {:ok, [%{kind: :damaged_content, detail: detail}]} = Maintenance.repair(c, content: true)
      assert detail =~ "chunk 1 is missing"
    end

    test "find a node outside the tree", %{new_path: new_path} do
      path = new_path.()
      c = create!(path, chunk_size: 4)
      {:ok, a} = Amqhora.create_folder(c, @root, "a")
      {:ok, conn} = Exqlite.Sqlite3.open(path)
      [trigger] = DB.one!(conn, "SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'")
      DB.forget(conn)
      :ok = Exqlite.Sqlite3.execute(conn, "DROP TRIGGER nodes_parent_update")
      :ok = Exqlite.Sqlite3.execute(conn, "UPDATE nodes SET parent_id = id WHERE id = x'#{ID.hex(a)}'")
      :ok = Exqlite.Sqlite3.execute(conn, trigger)
      Exqlite.Sqlite3.close(conn)
      detail = "node #{ID.to_string(a)}"
      assert {:ok, [%{kind: :unreachable_node, detail: ^detail}]} = Maintenance.check(c)
    end

    test "check sealed content while unlocked: a changed tag does not open", %{new_path: new_path} do
      path = new_path.()
      c = create!(path, chunk_size: 4)
      {:ok, _} = Encryption.add_password(c, "pw")
      {:ok, _} = Amqhora.create_file(c, @root, "a", content: "secret!!", media_type: "text/plain", sealing: :sealed)
      assert {:ok, []} = Maintenance.check(c)

      sql!(
        path,
        "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || " <>
          "CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB) WHERE seq = 0"
      )

      assert {:ok, [%{kind: :damaged_content, detail: detail}]} = Maintenance.check(c, content: true)
      assert detail =~ "chunk 0 does not open"
      :ok = Encryption.lock(c)
      assert {:ok, []} = Maintenance.check(c, content: true)
    end

    test "repair, compact and collecting garbage are refused in a read transaction" do
      c = create!(":memory:")
      {:ok, f} = Amqhora.create_file(c, @root, "big.bin", content: :binary.copy(<<1>>, 100_000))
      :ok = Amqhora.Trash.purge(c, f)
      :ok = Maintenance.collect_garbage(c)
      before = dump(c)
      [[pages]] = query!(c, "PRAGMA page_count")

      {:ok, _} =
        Amqhora.read_transaction(c, fn ->
          assert_raise ArgumentError, fn -> Maintenance.compact(c) end
          assert_raise ArgumentError, fn -> Maintenance.repair(c) end
          assert_raise ArgumentError, fn -> Maintenance.collect_garbage(c) end
          assert {:ok, []} = Maintenance.check(c)
        end)

      assert [[^pages]] = query!(c, "PRAGMA page_count")
      assert dump(c) == before
      assert {:ok, n} = Maintenance.compact(c)
      assert n > 0
    end
  end

  # --- the optimisation indexes ---

  describe "the optimisation indexes" do
    for dropped <- [["nodes_parent"], ["nodes_head"], ["nodes_parent", "nodes_head"]] do
      @dropped dropped
      test "may be missing (#{Enum.join(dropped, ", ")}): check reports each, repair creates it as a new file has it",
           %{new_path: new_path} do
        path = new_path.()
        c = create!(path, chunk_size: 4)
        {:ok, f} = Amqhora.create_file(c, @root, "a.txt", content: "hello", media_type: "text/plain")
        :ok = Amqhora.close(c)
        fresh = schema_sql(path)
        sql!(path, Enum.map(@dropped, &"DROP INDEX #{&1}"))
        d = open!(path)
        want = for name <- @dropped, do: %Amqhora.Problem{kind: :missing_index, detail: "index #{name}"}
        assert {:ok, ^want} = Maintenance.check(d)
        # the file works without them
        {:ok, _} = Amqhora.write(d, f, "again", media_type: "text/plain")
        {:ok, folder} = Amqhora.create_folder(d, @root, "a")
        {:ok, _} = Amqhora.create_folder(d, folder, "b")
        :ok = Amqhora.Trash.delete(d, folder)
        :ok = Amqhora.Trash.empty(d)
        :ok = Amqhora.Trash.purge(d, f)
        assert {:ok, []} = Amqhora.children(d, @root)
        assert {:ok, []} = Maintenance.repair(d)
        :ok = Amqhora.close(d)
        repaired = schema_sql(path)

        for name <- ["nodes_parent", "nodes_head"] do
          assert repaired[name] == fresh[name], name
        end

        assert repaired["nodes_head"] == "CREATE INDEX nodes_head ON nodes(head_version_id)"
        assert repaired["nodes_parent"] == "CREATE INDEX nodes_parent ON nodes(parent_id)"
        d = open!(path)
        assert {:ok, []} = Maintenance.check(d, content: false)
        :ok = Amqhora.close(d)
      end
    end

    for change <- [
          "DROP INDEX nodes_trash",
          "DROP INDEX nodes_parent; DROP INDEX nodes_trash",
          "DROP INDEX nodes_parent; CREATE INDEX nodes_parent ON nodes(parent_id, type)",
          "DROP INDEX nodes_head; CREATE INDEX nodes_head ON nodes(head_version_id) WHERE head_version_id IS NOT NULL",
          "DROP INDEX nodes_parent; CREATE INDEX nodes_parent2 ON nodes(parent_id)",
          "DROP INDEX nodes_head; CREATE INDEX nodes_head ON versions(node_id)"
        ] do
      @change change
      test "are the only difference of the schema that opens: #{change} is NOT_A_CONTAINER", %{new_path: new_path} do
        path = new_path.()
        :ok = Amqhora.close(create!(path))
        sql!(path, @change)
        assert code(Testing.open(path, @cheap)) == :not_a_container
      end
    end
  end
end

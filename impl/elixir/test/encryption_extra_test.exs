defmodule Amqhora.EncryptionExtraTest do
  # What the conformance tests cannot reach in encryption, beyond
  # encryption_test.exs: damaged key parameters met by unlock, the order of
  # the random draws and the lock of the file while a password is derived,
  # another connection that replaces the data key, damage met by sealing
  # again, and errors that would show a sealed name (ported from the
  # TypeScript, Go and Rust libraries' tests).
  use ExUnit.Case, async: true

  alias Amqhora.{Container, DB, Encryption, Error, ID, Keys, Sealing, Signatures, Testing}

  @root ID.root()
  @cheap [argon2: {8, 1}]
  @png <<0x89, "PNG\r\n", 0x1A, "\n", "image">>

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-enc-extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    counter = :counters.new(1, [])

    new_path = fn ->
      :counters.add(counter, 1, 1)
      Path.join(dir, "e#{:counters.get(counter, 1)}.amqhora")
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

  # runs SQL on a connection of its own, as another program would
  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  # runs statements with a trigger dropped, then creates it again
  defp without_trigger!(path, trigger, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      [sql] = DB.one!(conn, "SELECT sql FROM sqlite_schema WHERE name = ?", [trigger])
      :ok = Exqlite.Sqlite3.execute(conn, "DROP TRIGGER " <> trigger)
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
      :ok = Exqlite.Sqlite3.execute(conn, sql)
    after
      DB.forget(conn)
      Exqlite.Sqlite3.close(conn)
    end
  end

  # every row of every table and the schema, read on a connection of its own
  defp snapshot(path) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      schema = DB.all!(conn, "SELECT type, name, sql FROM sqlite_schema ORDER BY name")

      rows =
        for [table] <-
              DB.all!(
                conn,
                "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' " <>
                  "AND sql NOT LIKE 'CREATE VIRTUAL%' ORDER BY name"
              ) do
          columns = for [col] <- DB.all!(conn, "SELECT name FROM pragma_table_info(?) ORDER BY cid", [table]), do: col
          quoted = Enum.map_join(columns, " || ',' || ", &"quote(\"#{&1}\")")
          {table, DB.all!(conn, "SELECT #{quoted} FROM \"#{table}\" ORDER BY 1")}
        end

      {schema, rows}
    after
      DB.forget(conn)
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp query!(c, sql, params \\ []), do: Container.run!(c, fn st -> DB.all!(st.conn, sql, params) end)

  defp with_password(new_path) do
    path = new_path.()
    c = create!(path)
    {:ok, _} = Encryption.add_password(c, "pw")
    :ok = Amqhora.close(c)
    path
  end

  defp unlock_code(path, password \\ "pw") do
    c = open!(path)

    try do
      code(Encryption.unlock(c, password))
    after
      Amqhora.close(c)
    end
  end

  # whether another connection could start a write now
  defp free?(path) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA busy_timeout = 0")

      case Exqlite.Sqlite3.execute(conn, "BEGIN IMMEDIATE") do
        :ok ->
          :ok = Exqlite.Sqlite3.execute(conn, "ROLLBACK")
          true

        {:error, _} ->
          false
      end
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  # A random source that reports every draw to the test process with its
  # size and whether another connection could start a write then; a
  # function stored with set_hook/1 runs after the next draw.
  defp probe(path) do
    test = self()
    hook = :ets.new(:hook, [:public, :set])

    random = fn n ->
      send(test, {:draw, n, free?(path)})

      case :ets.take(hook, :run) do
        [{:run, run}] -> run.()
        [] -> :ok
      end

      :crypto.strong_rand_bytes(n)
    end

    {random, hook}
  end

  defp set_hook(hook, fun), do: :ets.insert(hook, {:run, fun})

  defp draws(acc \\ []) do
    receive do
      {:draw, n, free} -> draws([{n, free} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # --- key parameters met by unlock ---

  describe "key parameters" do
    @salt ~s("00112233445566778899aabbccddeeff")
    @cases [
      {"as written", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":1}), :wrong_key},
      {"upper-case hex", ~s({"salt":"00112233445566778899AABBCCDDEEFF","memory_kib":8,"passes":1,"lanes":1}),
       :wrong_key},
      {"other members ignored", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":1,"x":"\\ud800"}), :wrong_key},
      {"SALT", ~s({"SALT":#{@salt},"memory_kib":8,"passes":1,"lanes":1}), :corrupt},
      {"Memory_KiB", ~s({"salt":#{@salt},"Memory_KiB":8,"passes":1,"lanes":1}), :corrupt},
      {"a salt with a sign", ~s({"salt":"+0112233445566778899aabbccddeeff","memory_kib":8,"passes":1,"lanes":1}),
       :corrupt},
      {"a short salt", ~s({"salt":"00112233445566778899aabbccddee","memory_kib":8,"passes":1,"lanes":1}), :corrupt},
      {"an odd salt", ~s({"salt":"00112233445566778899aabbccddeeff0","memory_kib":8,"passes":1,"lanes":1}), :corrupt},
      {"a salt as a number", ~s({"salt":1,"memory_kib":8,"passes":1,"lanes":1}), :corrupt},
      {"memory as text", ~s({"salt":#{@salt},"memory_kib":"8","passes":1,"lanes":1}), :corrupt},
      {"memory as a fraction", ~s({"salt":#{@salt},"memory_kib":8.0,"passes":1,"lanes":1}), :corrupt},
      {"memory with an exponent", ~s({"salt":#{@salt},"memory_kib":8e0,"passes":1,"lanes":1}), :corrupt},
      {"4 GiB of memory", ~s({"salt":#{@salt},"memory_kib":4194304,"passes":1,"lanes":1}), :corrupt},
      {"two lanes", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":2}), :corrupt},
      {"no lanes", ~s({"salt":#{@salt},"memory_kib":8,"passes":1}), :corrupt},
      {"null lanes", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":null}), :corrupt},
      {"not an object", "[1]", :corrupt},
      {"Passes", ~s({"salt":#{@salt},"memory_kib":8,"Passes":1,"lanes":1}), :corrupt},
      {"LANES", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"LANES":1}), :corrupt},
      {"a salt with a space", ~s({"salt":" 0112233445566778899aabbccddeeff","memory_kib":8,"passes":1,"lanes":1}),
       :corrupt},
      {"lanes twice", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":1,"lanes":1}), :wrong_key},
      {"lanes 2, then 1", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":2,"lanes":1}), :wrong_key},
      {"lanes 1, then text", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":1,"lanes":"\\ud800"}), :corrupt},
      {"an empty array beside", ~s({"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":1,"x":[]}), :wrong_key},
      {"lone surrogates in ignored keys and values",
       ~s({"\\udc00":["\\ud800",{"\\ud800":1}],"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":1}), :wrong_key},
      {"a lone surrogate as the salt", ~s({"salt":"\\ud800","memory_kib":8,"passes":1,"lanes":1}), :corrupt},
      {"memory null", ~s({"salt":#{@salt},"memory_kib":null,"passes":1,"lanes":1}), :corrupt},
      {"7 KiB of memory", ~s({"salt":#{@salt},"memory_kib":7,"passes":1,"lanes":1}), :corrupt},
      {"1 GiB and 1 KiB of memory", ~s({"salt":#{@salt},"memory_kib":1048577,"passes":1,"lanes":1}), :corrupt},
      {"17 passes", ~s({"salt":#{@salt},"memory_kib":8,"passes":17,"lanes":1}), :corrupt},
      {"no passes", ~s({"salt":#{@salt},"memory_kib":8,"passes":0,"lanes":1}), :corrupt},
      {"null", "null", :corrupt},
      {"the object in an array", ~s([{"salt":#{@salt},"memory_kib":8,"passes":1,"lanes":1}]), :corrupt}
    ]

    test "found by unlock are a wrong password if valid, else CORRUPT", %{new_path: new_path} do
      for {name, params, want} <- @cases do
        path = with_password(new_path)
        sql!(path, "UPDATE encryption_keys SET kdf_params = '#{params}'")
        assert unlock_code(path) == want, name
      end
    end

    test "are read only from the object itself, not from an ignored member", %{new_path: new_path} do
      path = with_password(new_path)

      sql!(
        path,
        ~s(UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params\) - 1\) || ',"x":{"memory_kib":8.0}}')
      )

      assert unlock_code(path) == :ok
    end

    test "ignore a member of objects nested 999 levels deep", %{new_path: new_path} do
      for {open, close} <- [{"[", "]"}, {~s({"a":), "}"}] do
        path = with_password(new_path)
        member = String.duplicate(open, 999) <> "1" <> String.duplicate(close, 999)

        sql!(
          path,
          "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || ',\"x\":#{member}}'"
        )

        assert unlock_code(path) == :ok, open
      end
    end

    test "are damaged if any byte is not UTF-8, also in an ignored member (D1)", %{new_path: new_path} do
      path = with_password(new_path)

      sql!(
        path,
        "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || " <>
          "',\"x\":' || CAST(x'22ff22' AS TEXT) || '}'"
      )

      assert unlock_code(path) == :corrupt
    end
  end

  # --- passwords and keys ---

  test "a password must have 1 to 1,024 bytes, a key 32, a label at most 1,024 bytes" do
    c = create!(":memory:")
    assert code(Encryption.add_password(c, "")) == :invalid_key
    assert code(Encryption.add_password(c, String.duplicate("x", 1025))) == :invalid_key
    assert code(Encryption.add_key(c, <<0::248>>)) == :invalid_key
    assert code(Encryption.add_key(c, <<0::264>>)) == :invalid_key
    assert code(Encryption.add_password(c, "pw", String.duplicate("x", 1025))) == :invalid_text
    assert code(Encryption.add_key(c, <<0::256>>, <<0xFF>>)) == :invalid_text
    assert {:ok, []} = Encryption.keys(c)
    refute Encryption.unlocked?(c)
    :ok = Amqhora.close(c)
  end

  test "keys are checked: NOT_ENCRYPTED, LAST_KEY, NOT_FOUND, LOCKED, WRONG_KEY" do
    c = create!(":memory:")
    assert code(Encryption.unlock(c, "pw")) == :not_encrypted
    assert code(Encryption.unlock_with_key(c, <<0::248>>)) == :not_encrypted
    longest = String.duplicate("x", 1024)
    {:ok, first} = Encryption.add_password(c, longest, longest)
    assert Encryption.unlocked?(c)
    assert code(Encryption.remove_key(c, first)) == :last_key
    assert code(Encryption.remove_key(c, @root)) == :not_found
    :ok = Encryption.lock(c)
    key = :binary.copy(<<1>>, 32)
    assert code(Encryption.add_key(c, key)) == :locked
    assert code(Encryption.remove_key(c, first)) == :locked
    assert code(Encryption.unlock(c, "")) == :wrong_key
    assert code(Encryption.unlock_with_key(c, key)) == :wrong_key
    assert code(Encryption.unlock_with_key(c, <<0::248>>)) == :wrong_key
    :ok = Encryption.unlock(c, longest)
    {:ok, second} = Encryption.add_key(c, key)
    {:ok, keys} = Encryption.keys(c)
    assert [%{label: ""}] = Enum.filter(keys, &(&1.id == second))
    assert [%{label: ^longest}] = Enum.filter(keys, &(&1.id == first))
    :ok = Encryption.remove_key(c, first)
    :ok = Encryption.lock(c)
    assert code(Encryption.unlock(c, longest)) == :wrong_key
    :ok = Encryption.unlock_with_key(c, key)
    :ok = Amqhora.close(c)
  end

  test "a raw key survives closing: locked after opening, readable after unlocking", %{new_path: new_path} do
    path = new_path.()
    c = create!(path)
    key = :binary.copy(<<7>>, 32)
    {:ok, wid} = Encryption.add_key(c, key, "app key")

    {:ok, file} =
      Amqhora.create_file(c, @root, "secret.txt",
        sealed_name: true,
        content: "hidden",
        sealing: :sealed,
        comment: "first"
      )

    :ok = Amqhora.close(c)
    d = open!(path)
    refute Encryption.unlocked?(d)
    assert {:ok, %{name: "", name_sealed: true}} = Amqhora.node(d, file)
    assert code(Amqhora.read(d, file)) == :locked
    assert code(Encryption.unlock_with_key(d, <<0::256>>)) == :wrong_key
    assert code(Encryption.unlock(d, "pw")) == :wrong_key
    :ok = Encryption.unlock_with_key(d, key)
    assert {:ok, %{name: "secret.txt"}} = Amqhora.node(d, file)
    assert {:ok, "hidden"} = Amqhora.read(d, file)
    assert {:ok, [%{comment: "first"}]} = Amqhora.versions(d, file)
    assert {:ok, [%{id: ^wid, kdf: "raw", label: "app key"}]} = Encryption.keys(d)
    :ok = Encryption.lock(d)
    assert {:ok, [%{comment: ""}]} = Amqhora.versions(d, file)
    :ok = Amqhora.close(d)
  end

  test "the Argon2id cost a library is told to use is what every reader accepts (R10)", %{new_path: new_path} do
    path = new_path.()
    :ok = Amqhora.close(create!(path))

    for {memory, passes, ok} <- [
          {8, 1, true},
          {1024 * 1024, 16, true},
          {7, 1, false},
          {1024 * 1024 + 1, 1, false},
          {8, 0, false},
          {8, 17, false}
        ],
        run <- [
          fn -> Testing.create(":memory:", argon2: {memory, passes}) end,
          fn -> Testing.open(path, argon2: {memory, passes}) end
        ] do
      if ok do
        {:ok, c} = run.()
        :ok = Amqhora.close(c)
      else
        assert_raise ArgumentError, run
      end
    end
  end

  test "a new data key replaces every password and key: the old ones unlock nothing" do
    c = create!(":memory:", chunk_size: 4)
    {:ok, _} = Encryption.add_password(c, "old")
    {:ok, _} = Encryption.add_key(c, <<0::256>>)
    {:ok, f} = Amqhora.create_file(c, @root, "s", sealed_name: true)
    {:ok, _} = Amqhora.write(c, f, "secret", media_type: "text/plain", sealing: :sealed)
    {:ok, _} = Encryption.rekey_with_password(c, "new", "fresh")
    assert {:ok, [%{label: "fresh"}]} = Encryption.keys(c)
    assert {:ok, "secret"} = Amqhora.read(c, f)
    :ok = Encryption.lock(c)
    assert code(Encryption.unlock(c, "old")) == :wrong_key
    assert code(Encryption.unlock_with_key(c, <<0::256>>)) == :wrong_key
    :ok = Encryption.unlock(c, "new")
    assert {:ok, "s"} = Amqhora.path_of(c, f)
    assert {:ok, "secret"} = Amqhora.read(c, f)
    assert {:ok, []} = Amqhora.Maintenance.check(c)
    :ok = Amqhora.close(c)
  end

  test "a write that fails stores no wrapping: no key after a first password, the old key after a rekey" do
    c = create!(":memory:")

    refuse = fn on ->
      Container.run!(c, fn st ->
        DB.exec!(
          st.conn,
          if(on,
            do:
              "CREATE TEMP TRIGGER refuse BEFORE INSERT ON main.encryption_keys BEGIN SELECT RAISE(ABORT, 'refused'); END",
            else: "DROP TRIGGER IF EXISTS temp.refuse"
          )
        )
      end)
    end

    refuse.(true)
    assert {:error, %Amqhora.SQLiteError{message: message}} = Encryption.add_password(c, "pw")
    assert message =~ "refused"
    refute Encryption.unlocked?(c)
    assert {:ok, []} = Encryption.keys(c)
    refuse.(false)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, f} = Amqhora.create_file(c, @root, "f", sealed_name: true, content: "secret", sealing: :sealed)
    {:ok, before} = Testing.dump(c)
    refuse.(true)
    assert {:error, %Amqhora.SQLiteError{}} = Encryption.rekey_with_password(c, "new")
    assert {:error, %Amqhora.SQLiteError{}} = Encryption.rekey_with_key(c, <<1::256>>)
    assert Encryption.unlocked?(c)
    assert {:ok, ^before} = Testing.dump(c)
    assert {:ok, "secret"} = Amqhora.read(c, f)
    refuse.(false)
    {:ok, _} = Encryption.rekey_with_password(c, "new")
    :ok = Encryption.lock(c)
    assert code(Encryption.unlock(c, "pw")) == :wrong_key
    :ok = Encryption.unlock(c, "new")
    assert {:ok, "secret"} = Amqhora.read(c, f)
    :ok = Amqhora.close(c)
  end

  test "a random source that fails while the salt is drawn fails the call, which stores nothing" do
    test = self()

    random = fn n ->
      calls = Process.get(:calls, 0)
      Process.put(:calls, calls + 1)
      # the data key and its key ID, then the salt fails
      if calls >= 2 do
        send(test, :failed)
        raise "no more random bytes"
      end

      :crypto.strong_rand_bytes(n)
    end

    c = create!(":memory:", random: random)
    assert_raise RuntimeError, "no more random bytes", fn -> Encryption.add_password(c, "one") end
    assert_received :failed
    refute_received :failed
    refute Encryption.unlocked?(c)
    assert {:ok, []} = Encryption.keys(c)
    :ok = Amqhora.close(c)
  end

  test "lock forgets the key even when the check for a stale key fails" do
    c = create!(":memory:")
    {:ok, _} = Encryption.add_key(c, :binary.copy(<<1>>, 32))
    # the stale check's query now fails
    Container.run!(c, fn st -> DB.exec!(st.conn, "ALTER TABLE encryption_keys RENAME TO x_keys") end)
    assert Encryption.unlocked?(c)
    :ok = Encryption.lock(c)
    refute Encryption.unlocked?(c)
    :ok = Amqhora.close(c)
  end

  test "a random source that raises leaves nothing behind: every value sealed afterwards has a nonce of its own" do
    switch = :ets.new(:switch, [:public, :set])

    random = fn n ->
      if :ets.member(switch, :on), do: raise("a source raised")
      :crypto.strong_rand_bytes(n)
    end

    c = create!(":memory:", random: random, chunk_size: 4)
    {:ok, _} = Encryption.add_password(c, "pw")
    sealed = [media_type: "text/plain", sealing: :sealed, comment: "c", author: "a"]
    {:ok, f} = Amqhora.create_file(c, @root, "f", sealed_name: true)
    {:ok, _} = Amqhora.write(c, f, "v1", media_type: "text/plain", comment: "plain")
    :ets.insert(switch, {:on})
    assert_raise RuntimeError, fn -> Amqhora.write(c, f, "v2 sealed", sealed) end
    assert_raise RuntimeError, fn -> Encryption.seal(c, @root) end
    assert_raise RuntimeError, fn -> Amqhora.create_file(c, @root, "g", [sealed_name: true, content: "x"] ++ sealed) end
    assert_raise RuntimeError, fn -> Encryption.rekey_with_key(c, <<2::256>>) end
    :ets.delete(switch, :on)
    {:ok, _} = Amqhora.write(c, f, "v3 sealed", sealed)
    {:ok, _} = Amqhora.create_file(c, @root, "g", [sealed_name: true, content: "y"] ++ sealed)
    :ok = Encryption.seal(c, @root)
    {:ok, _} = Encryption.rekey_with_key(c, <<2::256>>)

    nonces =
      for q <- [
            "SELECT name FROM nodes WHERE typeof(name) = 'blob'",
            "SELECT comment FROM versions WHERE typeof(comment) = 'blob'",
            "SELECT created_by FROM versions WHERE typeof(created_by) = 'blob'",
            "SELECT c.data FROM blob_chunks c JOIN blobs b ON b.hash = c.blob_hash WHERE b.encryption IS NOT NULL",
            "SELECT wrapped_key FROM encryption_keys"
          ],
          [<<_::binary-17, nonce::binary-24, _::binary>>] <- query!(c, q),
          do: nonce

    assert length(nonces) > 10
    assert length(Enum.uniq(nonces)) == length(nonces)
    refute <<0::192>> in nonces
    {:ok, [_]} = Encryption.keys(c)
    assert {:ok, "v3 sealed"} = Amqhora.read(c, f)
    :ok = Amqhora.close(c)
  end

  # --- passwords derived without the lock of the file ---

  describe "passwords" do
    test "are derived without a lock of the file: the draws up to the salt before it, the rest in the write",
         %{new_path: new_path} do
      path = new_path.()
      :ok = Amqhora.close(create!(path))
      {random, _hook} = probe(path)
      c = open!(path, random: random)
      {:ok, _} = Encryption.add_password(c, "first")
      # the data key, its key ID, the salt; the nonce of the wrapping in the write
      assert draws() == [{32, true}, {16, true}, {16, true}, {24, false}]
      {:ok, _} = Encryption.add_password(c, "second")
      assert draws() == [{16, true}, {24, false}]
      # sealed: a name, content of one chunk, a comment, an author, a preview
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      {:ok, _} = Amqhora.write(c, f, "content", media_type: "text/plain", comment: "c", author: "b")
      :ok = Amqhora.Previews.set(c, f, @png, 64)
      :ok = Encryption.seal(c, f)
      draws()
      {:ok, _} = Encryption.rekey_with_password(c, "third")
      drawn = draws()
      assert Enum.map(drawn, &elem(&1, 0)) == [32, 16, 16, 24, 24, 24, 24, 24, 24]
      assert Enum.map(drawn, &elem(&1, 1)) == [true, true, true, false, false, false, false, false, false]

      [[params]] = query!(c, "SELECT kdf_params FROM encryption_keys")
      assert {:ok, salt, 8, 1} = Amqhora.KdfParams.parse(params)
      assert byte_size(salt) == 16

      # a failing check draws nothing, before the lock or in it
      assert code(Encryption.add_password(c, "")) == :invalid_key
      assert code(Encryption.rekey_with_password(c, "x", String.duplicate("l", 1025))) == :invalid_text
      :ok = Encryption.lock(c)
      assert code(Encryption.add_password(c, "fourth")) == :locked
      assert code(Encryption.rekey_with_password(c, "fourth")) == :locked
      assert draws() == []
      :ok = Encryption.unlock(c, "third")
      assert {:ok, "f"} = Amqhora.path_of(c, f)
      assert {:ok, "content"} = Amqhora.read(c, f)
      :ok = Amqhora.close(c)
    end

    test "wrap the data key the file has in the write: one another connection replaced meanwhile is LOCKED",
         %{new_path: new_path} do
      path = new_path.()
      :ok = Amqhora.close(create!(path))
      {random, hook} = probe(path)
      c = open!(path, random: random)
      other = open!(path)
      {:ok, _} = Encryption.add_password(c, "one")
      :ok = Encryption.unlock(other, "one")
      draws()
      test = self()

      # while the password is derived, after its salt
      set_hook(hook, fn ->
        {:ok, _} = Encryption.rekey_with_key(other, :binary.copy(<<7>>, 32))
        send(test, {:rekeyed, snapshot(path)})
      end)

      assert code(Encryption.add_password(c, "two")) == :locked
      assert_received {:rekeyed, rekeyed}
      assert snapshot(path) == rekeyed
      assert {:ok, [%{kdf: "raw"}]} = Encryption.keys(c)
      refute Encryption.unlocked?(c)
      assert code(Encryption.unlock(other, "two")) == :wrong_key
      :ok = Amqhora.close(other)
      :ok = Amqhora.close(c)
    end

    test "are not added after another connection replaced the data key: LOCKED, and nothing changes",
         %{new_path: new_path} do
      path = new_path.()
      a = create!(path)
      b = open!(path)
      {:ok, _} = Encryption.add_password(a, "old")
      :ok = Encryption.unlock(b, "old")
      {:ok, _} = Encryption.rekey_with_password(b, "new")
      before = snapshot(path)
      assert code(Encryption.add_password(a, "other")) == :locked
      assert snapshot(path) == before
      refute Encryption.unlocked?(a)
      assert code(Encryption.unlock(b, "other")) == :wrong_key
      :ok = Amqhora.close(b)
      :ok = Amqhora.close(a)
    end

    test "are refused in a read transaction before anything is drawn", %{new_path: new_path} do
      path = new_path.()
      :ok = Amqhora.close(create!(path))
      {random, _hook} = probe(path)
      c = open!(path, random: random)

      {:ok, _} =
        Amqhora.read_transaction(c, fn ->
          assert_raise ArgumentError, fn -> Encryption.add_password(c, "pw") end
          assert_raise ArgumentError, fn -> Encryption.add_key(c, <<1::256>>) end
        end)

      assert draws() == []
      assert {:ok, []} = Encryption.keys(c)
      {:ok, _} = Encryption.add_password(c, "pw")
      draws()

      {:ok, _} =
        Amqhora.read_transaction(c, fn ->
          assert_raise ArgumentError, fn -> Encryption.rekey_with_password(c, "pw2") end
          assert_raise ArgumentError, fn -> Encryption.rekey_with_key(c, <<1::256>>) end
          assert_raise ArgumentError, fn -> Encryption.add_password(c, "pw2") end
          assert_raise ArgumentError, fn -> Encryption.seal(c, @root) end
        end)

      assert draws() == []
      assert {:ok, [_]} = Encryption.keys(c)
      :ok = Amqhora.close(c)
    end

    test "round-trip with the default Argon2id cost, derived for unlocking while others commit",
         %{new_path: new_path} do
      path = new_path.()
      {:ok, c} = Amqhora.create(path)
      assert code(Amqhora.create_folder(c, @root, "Secret", sealed_name: true)) == :not_encrypted
      {:ok, _} = Encryption.add_password(c, "correct horse", "main")
      app_key = :binary.copy(<<7>>, 32)
      {:ok, _} = Encryption.add_key(c, app_key, "keychain")
      {:ok, folder} = Amqhora.create_folder(c, @root, "secret-folder", sealed_name: true)
      {:ok, file} = Amqhora.create_file(c, folder, "plan.txt", sealed_name: true)
      thumb = binary_part(@png, 0, 8) <> "thumb"
      :ok = Amqhora.Previews.set(c, file, thumb, 64)

      {:ok, v} =
        Amqhora.write(c, file, "TOP SECRET CONTENT",
          media_type: "text/plain",
          sealing: :sealed,
          comment: "hush comment",
          author: "Agent Smith"
        )

      assert {:ok, "secret-folder/plan.txt"} = Amqhora.path_of(c, file)
      assert {:ok, %{id: ^file}} = Amqhora.node_at(c, "secret-folder/plan.txt")
      :ok = Amqhora.close(c)
      bytes = File.read!(path)

      for secret <- ["TOP SECRET CONTENT", "secret-folder", "plan.txt", "hush comment", "Agent Smith", "thumb"] do
        refute String.contains?(bytes, secret), secret
      end

      {:ok, d} = Amqhora.open(path)
      refute Encryption.unlocked?(d)
      assert {:ok, %{name: "", name_sealed: true}} = Amqhora.node(d, file)
      assert code(Amqhora.read(d, file)) == :locked
      assert code(Amqhora.path_of(d, file)) == :locked
      assert code(Amqhora.node_at(d, "secret-folder")) == :locked
      assert code(Amqhora.Previews.all(d, file)) == :locked
      assert code(Encryption.unlock(d, "wrong")) == :wrong_key
      :ok = Encryption.unlock_with_key(d, app_key)
      :ok = Encryption.lock(d)

      # another connection commits while the password is derived
      parent = self()

      writer =
        Task.async(fn ->
          {:ok, conn} = Exqlite.Sqlite3.open(path)
          :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA busy_timeout = 20")
          send(parent, :ready)
          result = commit_loop(conn, 0, 0)
          Exqlite.Sqlite3.close(conn)
          result
        end)

      assert_receive :ready, 5_000
      :ok = Encryption.unlock(d, "correct horse")
      send(writer.pid, :stop)
      {refused, made} = Task.await(writer, 10_000)
      assert refused == 0, "commits refused while the password was derived"
      assert made > 0, "no commit while the password was derived"

      assert Encryption.unlocked?(d)
      assert {:ok, "TOP SECRET CONTENT"} = Amqhora.read(d, file)

      assert {:ok, %{sealed: true, comment: "hush comment", created_by: "Agent Smith"}} = Amqhora.version(d, v)
      assert {:ok, [%{sealed: true, image: ^thumb}]} = Amqhora.Previews.all(d, file)
      assert {:ok, [%{kdf: "argon2id", key_id: k}, %{kdf: "raw", key_id: k}]} = Encryption.keys(d)
      :ok = Amqhora.close(d)
    end
  end

  defp commit_loop(conn, refused, made) do
    receive do
      :stop -> {refused, made}
    after
      2 ->
        case Exqlite.Sqlite3.execute(
               conn,
               "BEGIN IMMEDIATE; INSERT OR REPLACE INTO container_properties (key, value) VALUES ('probe', 'x'); COMMIT"
             ) do
          :ok ->
            commit_loop(conn, refused, made + 1)

          {:error, _} ->
            Exqlite.Sqlite3.execute(conn, "ROLLBACK")
            commit_loop(conn, refused + 1, made)
        end
    end
  end

  # --- another connection's new data key ---

  test "another connection's new data key locks this one: names read as sealed, sealed writes fail and change nothing",
       %{new_path: new_path} do
    path = new_path.()
    a = create!(path)
    b = open!(path)
    {:ok, _} = Encryption.add_password(a, "old")
    {:ok, f} = Amqhora.create_file(a, @root, "f")
    {:ok, hidden} = Amqhora.create_folder(a, @root, "hidden", sealed_name: true)
    :ok = Encryption.unlock(b, "old")
    {:ok, _} = Encryption.rekey_with_password(b, "new")
    refute Encryption.unlocked?(a)
    assert {:ok, %{name: "", name_sealed: true}} = Amqhora.node(a, hidden)
    :ok = Encryption.unlock(a, "new")
    {:ok, _} = Encryption.rekey_with_password(b, "newer")
    before = snapshot(path)
    assert code(Amqhora.write(a, f, "secret", media_type: "text/plain", sealing: :sealed)) == :locked
    assert snapshot(path) == before
    refute Encryption.unlocked?(a)
    assert code(Amqhora.create_folder(a, @root, "s", sealed_name: true)) == :locked
    :ok = Encryption.unlock(a, "newer")
    {:ok, _} = Amqhora.write(a, f, "secret", media_type: "text/plain", sealing: :sealed)
    :ok = Amqhora.close(b)
    :ok = Amqhora.close(a)
    c = open!(path)
    :ok = Encryption.unlock(c, "newer")
    assert {:ok, "secret"} = Amqhora.read(c, f)
    :ok = Amqhora.close(c)
  end

  test "a data key another connection replaced is LOCKED for writes, new keys, sealed names and merges",
       %{new_path: new_path, dir: dir} do
    path = new_path.()
    key = fn b -> :binary.copy(<<b>>, 32) end
    a = create!(path)
    {:ok, _} = Encryption.add_key(a, key.(1))
    {:ok, f} = Amqhora.create_file(a, @root, "f")
    {:ok, hidden} = Amqhora.create_file(a, @root, "hidden", sealed_name: true)
    b = open!(path)
    :ok = Encryption.unlock_with_key(b, key.(1))
    total = fn c -> hd(hd(query!(c, "SELECT total_changes()"))) end

    {:ok, _} = Encryption.rekey_with_key(b, key.(2))
    before = total.(a)
    assert code(Amqhora.write(a, f, "secret", media_type: "text/plain", sealing: :sealed)) == :locked
    refute Encryption.unlocked?(a)
    assert total.(a) == before
    assert {:ok, []} = Amqhora.versions(b, f)
    fresh = open!(path)
    assert code(Encryption.unlock_with_key(fresh, key.(1))) == :wrong_key
    :ok = Encryption.unlock_with_key(fresh, key.(2))
    assert {:ok, "hidden"} = Amqhora.path_of(fresh, hidden)
    :ok = Amqhora.close(fresh)

    :ok = Encryption.unlock_with_key(a, key.(2))
    {:ok, _} = Encryption.rekey_with_key(b, key.(3))
    assert code(Encryption.add_password(a, "pw")) == :locked
    :ok = Encryption.unlock_with_key(a, key.(3))
    {:ok, _} = Encryption.rekey_with_key(b, key.(4))
    assert code(Encryption.add_key(a, key.(9))) == :locked

    :ok = Encryption.unlock_with_key(a, key.(4))
    {:ok, _} = Encryption.rekey_with_key(b, key.(5))
    assert code(Amqhora.path_of(a, hidden)) == :locked

    :ok = Encryption.unlock_with_key(a, key.(5))
    {:ok, _} = Encryption.rekey_with_key(b, key.(6))
    other_path = Path.join(dir, "other.amqhora")
    :ok = Testing.vacuum_into(b, other_path)
    other = open!(other_path)
    before = total.(a)
    assert code(Amqhora.merge(a, other)) == :locked
    refute Encryption.unlocked?(a)
    assert total.(a) == before
    Enum.each([other, b, a], &Amqhora.close/1)
  end

  # --- sealing ---

  test "sealing is blocked by a signed plain version, a new data key by a signed sealed one (SIGNED)" do
    c = create!(":memory:")
    key = :binary.copy(<<1>>, 32)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, f} = Amqhora.create_file(c, @root, "f")
    {:ok, v} = Amqhora.write(c, f, "plain", media_type: "text/plain")
    {:ok, _} = Signatures.sign_version(c, f, v, key)
    {:ok, before} = Testing.dump(c)
    assert code(Encryption.seal(c, @root)) == :signed
    assert {:ok, ^before} = Testing.dump(c)
    {:ok, g} = Amqhora.create_file(c, @root, "g")
    {:ok, w} = Amqhora.write(c, g, "sealed", media_type: "text/plain", sealing: :sealed)
    {:ok, _} = Encryption.rekey_with_password(c, "pw2")
    {:ok, _} = Signatures.sign_version(c, g, w, key)
    assert code(Encryption.rekey_with_password(c, "pw3")) == :signed
    assert code(Encryption.rekey_with_key(c, <<3::256>>)) == :signed
    :ok = Encryption.lock(c)
    :ok = Encryption.unlock(c, "pw2")
    :ok = Amqhora.close(c)
  end

  test "sealing needs a password or key, then keeps the content, comments and the path", %{new_path: new_path} do
    path = new_path.()
    c = create!(path)
    {:ok, folder} = Amqhora.create_folder(c, @root, "Plain folder")

    {:ok, f} =
      Amqhora.create_file(c, folder, "plain-name.txt",
        content: "PLAIN CONTENT",
        media_type: "text/plain",
        comment: "plain comment"
      )

    assert code(Encryption.seal(c, folder)) == :not_encrypted
    {:ok, _} = Encryption.add_password(c, "pw")
    :ok = Encryption.seal(c, folder)
    assert {:ok, %{name_sealed: true}} = Amqhora.node(c, f)
    assert {:ok, "PLAIN CONTENT"} = Amqhora.read(c, f)
    assert {:ok, [%{comment: "plain comment", sealed: true}]} = Amqhora.versions(c, f)
    # sealing again changes nothing
    {:ok, before} = Testing.dump(c)
    :ok = Encryption.seal(c, folder)
    assert {:ok, ^before} = Testing.dump(c)
    :ok = Amqhora.close(c)
    bytes = File.read!(path)

    for secret <- ["PLAIN CONTENT", "Plain folder", "plain-name", "plain comment"] do
      refute String.contains?(bytes, secret), secret
    end

    d = open!(path)
    :ok = Encryption.unlock(d, "pw")
    assert {:ok, "Plain folder/plain-name.txt"} = Amqhora.path_of(d, f)
    :ok = Amqhora.close(d)
  end

  test "sealed content is bound to its place: a changed chunk does not open (CORRUPT)", %{new_path: new_path} do
    path = new_path.()
    c = create!(path)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, a} = Amqhora.create_file(c, @root, "a", sealed_name: true)
    {:ok, _} = Amqhora.write(c, a, "content", media_type: "text/plain", sealing: :sealed)
    :ok = Amqhora.close(c)

    sql!(
      path,
      "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || " <>
        "CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB)"
    )

    d = open!(path)
    :ok = Encryption.unlock(d, "pw")
    assert code(Amqhora.read(d, a)) == :corrupt
    :ok = Amqhora.close(d)
  end

  test "an error never shows a name: a name may be sealed" do
    c = create!(":memory:", chunk_size: 4)
    {:ok, _} = Encryption.add_password(c, "pw")
    secret = "TOPSECRET"
    {:ok, f} = Amqhora.create_file(c, @root, "#{secret}.txt", sealed_name: true)
    {:ok, d} = Amqhora.create_folder(c, @root, "#{secret}-dir", sealed_name: true)
    {:ok, g} = Amqhora.create_file(c, d, "#{secret}.txt", sealed_name: true)
    {:ok, h} = Amqhora.create_file(c, @root, "#{secret}-other", sealed_name: true)
    {:ok, v} = Amqhora.write(c, g, "x", media_type: "text/plain")

    runs = [
      {"create taken", fn -> Amqhora.create_file(c, @root, "#{secret}.txt", sealed_name: true) end},
      {"create in file", fn -> Amqhora.create_folder(c, f, "y") end},
      {"create invalid", fn -> Amqhora.create_file(c, @root, "#{secret}/x") end},
      {"rename taken", fn -> Amqhora.rename(c, h, "#{secret}.txt") end},
      {"rename invalid", fn -> Amqhora.rename(c, h, "#{secret}/x") end},
      {"move taken", fn -> Amqhora.move(c, g, @root) end},
      {"move into file", fn -> Amqhora.move(c, g, f) end},
      {"copy taken", fn -> Amqhora.copy(c, g, @root) end},
      {"copy into file", fn -> Amqhora.copy(c, g, f) end},
      {"node at", fn -> Amqhora.node_at(c, "#{secret}-missing") end},
      {"flags of folder", fn -> Amqhora.set_writable(c, d, false) end},
      {"keep copies of folder", fn -> Amqhora.set_keep_copies(c, d, 1) end},
      {"read folder", fn -> Amqhora.read(c, d) end},
      {"version of other", fn -> Amqhora.read_version(c, f, v) end},
      {"write read-only",
       fn ->
         :ok = Amqhora.set_writable(c, f, false)
         Amqhora.write(c, f, "x", media_type: "text/plain", sealing: :sealed)
       end},
      {"restore taken",
       fn ->
         :ok = Amqhora.Trash.delete(c, h)
         {:ok, _} = Amqhora.create_file(c, @root, "#{secret}-other")
         Amqhora.Trash.restore(c, h)
       end}
    ]

    for {what, run} <- runs do
      assert {:error, %Error{} = e} = run.(), what
      refute Exception.message(e) =~ secret, "#{what}: #{Exception.message(e)}"
      refute inspect(e) =~ secret, "#{what}: #{inspect(e)}"
    end

    :ok = Amqhora.close(c)
  end

  test "a leading U+FEFF is kept in sealed names through a new data key", %{new_path: new_path} do
    bom = <<0xEF, 0xBB, 0xBF>>
    marked_name = bom <> "secret"
    marked_content = bom <> "content"
    marked_comment = bom <> "comment"
    path = new_path.()
    c = create!(path, chunk_size: 4)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, marked} = Amqhora.create_file(c, @root, "#{bom}secret", sealed_name: true)
    {:ok, plain} = Amqhora.create_file(c, @root, "secret", sealed_name: true)
    {:ok, _} = Amqhora.write(c, marked, "#{bom}content", media_type: "text/plain", comment: "#{bom}comment")
    :ok = Encryption.seal(c, @root)
    {:ok, _} = Encryption.rekey_with_password(c, "pw2")
    :ok = Amqhora.close(c)
    d = open!(path)
    :ok = Encryption.unlock(d, "pw2")
    assert {:ok, %{id: ^marked, name: ^marked_name}} = Amqhora.node_at(d, marked_name)
    assert {:ok, %{id: ^plain, name: "secret"}} = Amqhora.node_at(d, "secret")
    assert {:ok, ^marked_content} = Amqhora.read(d, marked)
    assert {:ok, [%{comment: ^marked_comment, sealed: true}]} = Amqhora.versions(d, marked)
    assert {:ok, []} = Amqhora.Maintenance.check(d)
    :ok = Amqhora.close(d)
  end

  # --- damage met by sealing again ---

  describe "damage met by sealing again" do
    test "changed plain content: seal fails with CORRUPT and changes nothing", %{new_path: new_path} do
      path = new_path.()
      c = create!(path, chunk_size: 4)
      {:ok, f} = Amqhora.create_file(c, @root, "f", content: "good content", media_type: "text/plain")
      {:ok, _} = Encryption.add_password(c, "pw")
      :ok = Amqhora.close(c)
      sql!(path, "UPDATE blob_chunks SET data = CAST('EVL!' AS BLOB) WHERE seq = 1")
      d = open!(path)
      :ok = Encryption.unlock(d, "pw")
      before = snapshot(path)
      assert code(Encryption.seal(d, f)) == :corrupt
      assert snapshot(path) == before
      :ok = Amqhora.close(d)
    end

    for {name, damage} <- [
          {"a middle chunk", ["DELETE FROM blob_chunks WHERE seq = 1", "UPDATE blobs SET size = 11"]},
          {"the last chunk", ["DELETE FROM blob_chunks WHERE seq = 3", "UPDATE blobs SET size = 12"]},
          {"a true chunk size", ["UPDATE blob_chunks SET size = 3 WHERE seq = 0"]}
        ] do
      @damage damage
      test "sealed content without #{name}: a new data key fails with CORRUPT and changes nothing",
           %{new_path: new_path} do
        path = new_path.()
        c = create!(path, chunk_size: 4)
        {:ok, _} = Encryption.add_password(c, "pw")

        {:ok, _} =
          Amqhora.create_file(c, @root, "f", content: "pay 1000 to bob", media_type: "text/plain", sealing: :sealed)

        :ok = Amqhora.close(c)
        sql!(path, @damage)
        d = open!(path)
        :ok = Encryption.unlock(d, "pw")
        before = snapshot(path)
        assert code(Encryption.rekey_with_password(d, "pw2")) == :corrupt
        assert code(Encryption.rekey_with_key(d, <<2::256>>)) == :corrupt
        assert snapshot(path) == before
        assert Encryption.unlocked?(d)
        :ok = Encryption.lock(d)
        :ok = Encryption.unlock(d, "pw")
        :ok = Amqhora.close(d)
      end
    end

    for column <- ["comment", "created_by"] do
      @column column
      test "a plain version's #{column} sealed already that does not open: seal fails with CORRUPT",
           %{new_path: new_path} do
        path = new_path.()
        c = create!(path, chunk_size: 4)
        {:ok, f} = Amqhora.create_file(c, @root, "f", content: "plain content", media_type: "text/plain")
        {:ok, _} = Encryption.add_password(c, "pw")
        :ok = Amqhora.close(c)
        junk = String.duplicate("00112233445566778899aabbccddeeff", 2) <> "00112233445566778899"
        sql!(path, "UPDATE versions SET #{@column} = x'#{junk}'")
        d = open!(path)
        :ok = Encryption.unlock(d, "pw")
        before = snapshot(path)
        assert code(Encryption.seal(d, f)) == :corrupt
        assert snapshot(path) == before
        :ok = Amqhora.close(d)
      end

      test "a plain version's #{column} that is not UTF-8: seal fails with CORRUPT (F7)", %{new_path: new_path} do
        path = new_path.()
        c = create!(path, chunk_size: 4)

        {:ok, f} =
          Amqhora.create_file(c, @root, "f",
            content: "plain content",
            media_type: "text/plain",
            comment: "c",
            author: "a"
          )

        {:ok, _} = Encryption.add_password(c, "pw")
        :ok = Amqhora.close(c)
        without_trigger!(path, "versions_immutable", "UPDATE versions SET #{@column} = CAST(x'61ff' AS TEXT)")
        d = open!(path)
        :ok = Encryption.unlock(d, "pw")
        before = snapshot(path)
        assert code(Encryption.seal(d, f)) == :corrupt
        assert snapshot(path) == before
        :ok = Amqhora.close(d)
      end
    end

    test "a new data key checks every sealed blob before the names: UNSUPPORTED_VERSION before CORRUPT",
         %{new_path: new_path} do
      path = new_path.()
      c = create!(path, chunk_size: 4)
      {:ok, _} = Encryption.add_password(c, "pw")
      {:ok, a} = Amqhora.create_file(c, @root, "a", sealed_name: true)
      {:ok, b} = Amqhora.create_file(c, @root, "b", sealed_name: true)
      {:ok, _} = Amqhora.write(c, b, "sealed content", media_type: "text/plain", sealing: :sealed)
      :ok = Amqhora.close(c)
      # b's sealed name does not open as a's
      sql!(path, [
        "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'#{ID.hex(b)}') WHERE id = x'#{ID.hex(a)}'",
        "UPDATE blobs SET compression = 'deflate' WHERE encryption IS NOT NULL"
      ])

      d = open!(path)
      :ok = Encryption.unlock(d, "pw")
      before = snapshot(path)
      assert code(Encryption.rekey_with_password(d, "pw2")) == :unsupported_version
      assert snapshot(path) == before
      :ok = Amqhora.close(d)
    end

    test "a sealed name that opens but is not UTF-8: a new data key fails with CORRUPT and keeps the old one" do
      c = create!(":memory:")
      {:ok, _} = Encryption.add_password(c, "pw")
      {:ok, f} = Amqhora.create_file(c, @root, "f", sealed_name: true)

      bad =
        Container.run!(c, fn st ->
          bad = Keys.seal(st, Sealing.name_context(f), <<0xFF, 0xFE, "name">>)
          DB.run!(st.conn, "UPDATE nodes SET name = ? WHERE id = ?", [{:blob, bad}, {:blob, f}])
          bad
        end)

      assert code(Encryption.rekey_with_password(c, "pw2")) == :corrupt
      assert [[^bad]] = query!(c, "SELECT name FROM nodes WHERE id = ?", [{:blob, f}])
      assert Encryption.unlocked?(c)
      :ok = Encryption.lock(c)
      :ok = Encryption.unlock(c, "pw")
      :ok = Amqhora.close(c)
    end
  end

  # --- maintenance of sealed content ---

  test "a check reads sealed content while unlocked, and only its chunk sizes while locked", %{new_path: new_path} do
    path = new_path.()
    c = create!(path, chunk_size: 4)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, _} = Amqhora.create_file(c, @root, "s", content: "sealed content", sealing: :sealed)
    assert {:ok, []} = Amqhora.Maintenance.check(c)
    :ok = Amqhora.close(c)
    # another chunk of the same blob in the place of chunk 1: the sizes fit, it does not open there
    sql!(
      path,
      "UPDATE blob_chunks SET data = (SELECT data FROM blob_chunks k WHERE k.blob_hash = blob_chunks.blob_hash " <>
        "AND k.seq = 0) WHERE seq = 1"
    )

    d = open!(path)
    assert {:ok, []} = Amqhora.Maintenance.check(d, content: true)
    :ok = Encryption.unlock(d, "pw")
    assert {:ok, [%{kind: :damaged_content, detail: detail}]} = Amqhora.Maintenance.check(d, content: true)
    assert detail =~ "chunk 1 does not open"
    :ok = Amqhora.close(d)
  end
end

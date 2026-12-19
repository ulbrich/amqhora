defmodule Amqhora.EncryptionTest do
  # What the conformance tests cannot reach in encryption, signatures,
  # previews and search: untrusted kdf_params, a key replaced by another
  # connection, plain text left in the file, damaged content, signers that
  # fail or race (ported from the Go library's tests).
  use ExUnit.Case, async: true

  alias Amqhora.{Encryption, Error, ID, KdfParams, Previews, Search, Signatures, Testing}

  @root ID.root()
  @png <<0x89, "PNG\r\n", 0x1A, "\n", "image">>

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, path: Path.join(dir, "c.amqhora")}
  end

  defp code({:error, %Error{code: code}}), do: code
  defp code(other), do: other

  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp create!(path), do: elem(Testing.create(path, argon2: {8, 1}), 1)
  defp open!(path), do: elem(Testing.open(path, argon2: {8, 1}), 1)

  describe "kdf_params" do
    defp params(extra \\ ""),
      do: ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":8,"passes":1,"lanes":1#{extra}})

    test "are read as written" do
      assert {:ok, <<0, 1, 2, _::binary>>, 8, 1} = KdfParams.parse(params())
      assert KdfParams.parse(KdfParams.encode(<<7::128>>, 65_536, 3)) == {:ok, <<7::128>>, 65_536, 3}
    end

    test "ignore other members, whatever they hold" do
      assert {:ok, _, 8, 1} = KdfParams.parse(params(~s(,"note":"\\uD800","x":[{"y":null}],"z":1e400)))
      assert {:ok, _, 8, 1} = KdfParams.parse(params(~s(,"note":"\\uDC00\\uD800x")))
    end

    test "take the last of a member given twice" do
      assert {:ok, _, 16, 1} = KdfParams.parse(params(~s(,"memory_kib":16)))
      assert :error = KdfParams.parse(params(~s(,"memory_kib":7)))
    end

    test "nested as deep as SQLite's json_valid allows" do
      deep = String.duplicate("[", 999) <> String.duplicate("]", 999)
      assert {:ok, _, 8, 1} = KdfParams.parse(params(~s(,"deep":#{deep})))
    end

    test "refuse the wrong types, ranges and texts" do
      for bad <- [
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":8.0,"passes":1,"lanes":1}),
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":8e0,"passes":1,"lanes":1}),
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":"8","passes":1,"lanes":1}),
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":null,"passes":1,"lanes":1}),
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":1048577,"passes":1,"lanes":1}),
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":8,"passes":17,"lanes":1}),
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":8,"passes":1,"lanes":2}),
            ~s({"salt":"000102030405060708090a0b0c0d0e","memory_kib":8,"passes":1,"lanes":1}),
            ~s({"Salt":"000102030405060708090a0b0c0d0e0f","memory_kib":8,"passes":1,"lanes":1}),
            ~s({"salt":"000102030405060708090a0b0c0d0e0f","memory_kib":8,"passes":1}),
            params() <> " x",
            params(~s(,"note":"\\x")),
            params(~s(,"note":[1,])),
            "null",
            "[]",
            params() |> String.replace("lanes", "lan\xFFes")
          ] do
        assert KdfParams.parse(bad) == :error, bad
      end
    end

    test "out of range in a file are CORRUPT before any derivation", %{path: path} do
      c = create!(path)
      {:ok, _} = Encryption.add_password(c, "pw")
      :ok = Amqhora.close(c)

      sql!(
        path,
        "UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '$.memory_kib', 1048577, '$.passes', 16)"
      )

      c = open!(path)
      assert code(Encryption.unlock(c, "pw")) == :corrupt
      :ok = Amqhora.close(c)
    end

    test "the cost a library is told to use is checked when it opens", %{path: path} do
      assert_raise ArgumentError, fn -> Testing.create(path, argon2: {7, 1}) end
      assert_raise ArgumentError, fn -> Testing.create(path, argon2: {8, 17}) end
      refute File.exists?(path)
    end
  end

  test "a password and a raw key unlock the same data key", %{path: path} do
    c = create!(path)
    assert code(Encryption.add_password(c, "")) == :invalid_key
    assert code(Encryption.add_key(c, <<1::248>>)) == :invalid_key
    {:ok, pw} = Encryption.add_password(c, "secret", "mine")
    {:ok, _} = Encryption.add_key(c, <<1::256>>)
    {:ok, folder} = Amqhora.create_folder(c, @root, "Hidden", sealed_name: true)
    :ok = Encryption.lock(c)
    refute Encryption.unlocked?(c)
    assert {:ok, %{name: ""}} = Amqhora.node(c, folder)
    assert code(Encryption.unlock(c, "wrong")) == :wrong_key
    :ok = Encryption.unlock_with_key(c, <<1::256>>)
    assert {:ok, %{name: "Hidden"}} = Amqhora.node(c, folder)
    {:ok, keys} = Encryption.keys(c)
    assert [%{kdf: "argon2id", label: "mine", id: ^pw}, %{kdf: "raw", label: ""}] = keys
    :ok = Amqhora.close(c)

    c = open!(path)
    refute Encryption.unlocked?(c)
    :ok = Encryption.unlock(c, "secret")
    assert {:ok, %{name: "Hidden"}} = Amqhora.node(c, folder)
    :ok = Amqhora.close(c)
  end

  test "sealed values are bound to their place", %{path: path} do
    c = create!(path)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, a} = Amqhora.create_folder(c, @root, "A", sealed_name: true)
    {:ok, b} = Amqhora.create_folder(c, @root, "B", sealed_name: true)
    :ok = Amqhora.close(c)
    sql!(path, "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'#{ID.hex(a)}') WHERE id = x'#{ID.hex(b)}'")
    c = open!(path)
    :ok = Encryption.unlock(c, "pw")
    assert {:ok, %{name: "A"}} = Amqhora.node(c, a)
    assert code(Amqhora.node(c, b)) == :corrupt
    :ok = Amqhora.close(c)
  end

  test "a new data key locks out the old secrets and other connections", %{path: path} do
    c = create!(path)
    {:ok, _} = Encryption.add_password(c, "old")
    {:ok, file} = Amqhora.create_file(c, @root, "f", content: "secret", sealing: :sealed)
    other = open!(path)
    :ok = Encryption.unlock(other, "old")
    {:ok, _} = Encryption.rekey_with_password(c, "new")
    assert {:ok, "secret"} = Amqhora.read(c, file)
    # the other connection's key no longer has a wrapping: it is forgotten
    assert code(Amqhora.write(other, file, "x")) == :locked
    refute Encryption.unlocked?(other)
    assert code(Encryption.unlock(other, "old")) == :wrong_key
    :ok = Encryption.unlock(other, "new")
    assert {:ok, "secret"} = Amqhora.read(other, file)
    :ok = Amqhora.close(other)
    :ok = Amqhora.close(c)
  end

  test "sealing removes the plain text from the file", %{path: path} do
    c = create!(path)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, folder} = Amqhora.create_folder(c, @root, "PlainFolderName")
    {:ok, _} = Amqhora.create_file(c, folder, "PlainFileName", content: "PlainContentText", comment: "PlainComment")
    :ok = Encryption.seal(c, @root)
    :ok = Amqhora.close(c)
    bytes = File.read!(path)

    for text <- ~w(PlainFolderName PlainFileName PlainContentText PlainComment) do
      refute String.contains?(bytes, text), text
    end
  end

  test "sealing or a new key over damaged content is CORRUPT and changes nothing", %{path: path} do
    c = create!(path)
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, plain} = Amqhora.create_file(c, @root, "plain", content: "plain text")
    {:ok, sealed} = Amqhora.create_file(c, @root, "sealed", content: "sealed text", sealing: :sealed)
    :ok = Amqhora.close(c)
    sql!(path, "UPDATE blob_chunks SET data = CAST(x'00' || substr(data, 2) AS BLOB)")
    c = open!(path)
    :ok = Encryption.unlock(c, "pw")
    {:ok, before} = Testing.dump(c)
    assert code(Encryption.seal(c, plain)) == :corrupt
    assert code(Encryption.rekey_with_key(c, <<2::256>>)) == :corrupt
    assert {:ok, ^before} = Testing.dump(c)
    assert code(Amqhora.read(c, sealed)) == :corrupt
    :ok = Amqhora.close(c)
  end

  test "the last key cannot be removed, and removing needs the key", %{path: path} do
    c = create!(path)
    {:ok, a} = Encryption.add_password(c, "a")
    assert code(Encryption.remove_key(c, a)) == :last_key
    {:ok, b} = Encryption.add_key(c, <<3::256>>)
    :ok = Encryption.lock(c)
    assert code(Encryption.add_password(c, "c")) == :locked
    assert code(Encryption.remove_key(c, b)) == :locked
    :ok = Encryption.unlock(c, "a")
    :ok = Encryption.remove_key(c, b)
    assert code(Encryption.unlock_with_key(c, <<3::256>>)) == :wrong_key
    :ok = Amqhora.close(c)
  end

  describe "signatures" do
    setup %{path: path} do
      c = create!(path)
      {:ok, file} = Amqhora.create_file(c, @root, "f", content: "v1")
      {:ok, v1} = Amqhora.write(c, file, "v2")
      on_exit(fn -> Amqhora.close(c) end)
      %{c: c, f: file, v1: v1}
    end

    test "sign and verify", %{c: c, f: file, v1: v1, path: path} do
      key = :crypto.strong_rand_bytes(32)
      {:ok, sv} = Signatures.sign_version(c, file, v1, key, "Alice")
      {:ok, sc} = Signatures.sign_container(c, key)
      assert {:ok, :valid} = Signatures.verify(c, sv)
      assert {:ok, :valid} = Signatures.verify(c, sc)
      {:ok, _} = Amqhora.write(c, file, "v3")
      assert {:ok, :changed} = Signatures.verify(c, sc)
      assert {:ok, [%{id: ^sv, signer: "Alice"}, %{id: ^sc, signer: ""}]} = Signatures.all(c)
      assert {:ok, [%{id: ^sv}]} = Signatures.of_version(c, v1)
      :ok = Amqhora.close(c)
      sql!(path, "UPDATE signatures SET signature = zeroblob(64) WHERE id = x'#{ID.hex(sv)}'")

      sql!(
        path,
        "UPDATE signatures SET payload = CAST(replace(payload, 'container', 'version') AS BLOB) WHERE id = x'#{ID.hex(sc)}'"
      )

      c = open!(path)
      assert {:ok, :invalid} = Signatures.verify(c, sv)
      assert {:ok, :invalid} = Signatures.verify(c, sc)
      :ok = Amqhora.close(c)
    end

    test "only Ed25519 keys", %{c: c, f: file, v1: v1} do
      assert_raise ArgumentError, fn -> Signatures.sign_version(c, file, v1, "short") end
      assert_raise ArgumentError, fn -> Signatures.sign_container(c, {<<0::256>>, fn _ -> <<0::512>> end}) end
      assert {:ok, []} = Signatures.all(c)
    end

    test "a signer whose signature does not verify changes nothing", %{c: c, f: file, v1: v1} do
      key = :crypto.strong_rand_bytes(32)
      public = Amqhora.Crypto.ed25519_public(key)
      {:ok, before} = Testing.dump(c)
      wrong = fn payload -> Amqhora.Crypto.ed25519_sign(key, payload <> "x") end
      assert_raise ArgumentError, fn -> Signatures.sign_version(c, file, v1, {public, wrong}) end
      assert {:ok, ^before} = Testing.dump(c)
    end

    test "the signer runs without the container's lock; a change meanwhile discards the signature",
         %{c: c, f: file} do
      key = :crypto.strong_rand_bytes(32)
      public = Amqhora.Crypto.ed25519_public(key)

      sign = fn payload ->
        {:ok, _} = Amqhora.write(c, file, "written while signing")
        Amqhora.Crypto.ed25519_sign(key, payload)
      end

      assert {:error, %Amqhora.SignedChangedError{}} = Signatures.sign_container(c, {public, sign})
      assert {:ok, []} = Signatures.all(c)
      assert {:ok, "written while signing"} = Amqhora.read(c, file)
    end
  end

  describe "previews" do
    test "the preview for a size, and the container's", %{path: path} do
      c = create!(path)
      {:ok, file} = Amqhora.create_file(c, @root, "f")
      :ok = Previews.set(c, file, @png <> "64", 64)
      :ok = Previews.set(c, file, @png <> "256", 256)
      assert code(Previews.set(c, file, "GIF89a", 64)) == :invalid_preview
      assert code(Previews.set(c, file, @png, 15)) == :invalid_preview
      assert {:ok, %{max_px: 64}} = Previews.get(c, file, 32)
      assert {:ok, %{max_px: 256}} = Previews.get(c, file, 100)
      assert {:ok, %{max_px: 256}} = Previews.get(c, file, 1000)
      assert {:ok, nil} = Previews.container(c, 64)
      :ok = Previews.use_as_container(c, file)
      assert {:ok, %{max_px: 64, node: @root, media_type: "image/png"}} = Previews.container(c, 16)
      :ok = Previews.remove(c, file)
      assert {:ok, []} = Previews.all(c, file)
      :ok = Amqhora.close(c)
    end

    test "sealed previews need the key", %{path: path} do
      c = create!(path)
      {:ok, _} = Encryption.add_password(c, "pw")
      {:ok, file} = Amqhora.create_file(c, @root, "f", content: "x", sealing: :sealed)
      :ok = Previews.set(c, file, @png, 64)
      assert {:ok, [%{sealed: true, image: @png}]} = Previews.all(c, file)
      :ok = Encryption.lock(c)
      assert code(Previews.all(c, file)) == :locked
      assert code(Previews.set(c, file, @png, 128)) == :locked
      :ok = Amqhora.close(c)
    end
  end

  describe "search" do
    test "finds what another connection wrote, and rebuilds a replaced index", %{path: path} do
      c = create!(path)
      {:ok, file} = Amqhora.create_file(c, @root, "notes.txt", content: "the quick brown fox", media_type: "text/plain")
      assert {:ok, [%{node: ^file, path: "notes.txt"}]} = Search.query(c, "quick")
      other = open!(path)
      {:ok, _} = Amqhora.write(other, file, "a lazy dog")
      :ok = Amqhora.close(other)
      assert {:ok, []} = Search.query(c, "quick")
      assert {:ok, [_]} = Search.query(c, "lazy")
      sql!(path, ["DROP TABLE cache_search", "CREATE TABLE cache_search (x)"])
      assert {:ok, [_]} = Search.query(c, "lazy")
      assert code(Search.query(c, "   ")) == :invalid_query
      assert code(Search.query(c, "\"unbalanced")) == :invalid_query
      assert code(Search.query(c, "lazy", 0)) == :invalid_query
      :ok = Search.drop(c)
      assert {:ok, [_]} = Search.query(c, "dog")
      :ok = Amqhora.close(c)
    end
  end
end

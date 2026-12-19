defmodule Amqhora.SignaturesMetadataTest do
  # Signatures, previews, search and metadata beyond the conformance tests and
  # encryption_test.exs, ported from the TypeScript, Go and Rust tests:
  # forged and reserved signatures, signers that fail or are slow while
  # another connection writes, the bytes of the canonical JSON, the choice
  # of a preview, sealed previews, what search indexes and a search index
  # another program wrote or damaged, node properties that are not text, the
  # register of extension tables and what check finds about the app's tables.
  use ExUnit.Case, async: true

  alias Amqhora.{
    Encryption,
    Error,
    Extensions,
    ID,
    Maintenance,
    NodeProperties,
    Previews,
    Properties,
    Search,
    Signatures,
    Testing
  }

  @root ID.root()
  @missing ID.parse!("0000000000000000000000000000ffff")
  @damage_blocks "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1"

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-signatures-metadata-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # --- helpers ---

  defp code({:error, %Error{code: code}}), do: code
  defp code(:ok), do: :ok
  defp code({:ok, _}), do: :ok
  defp code(other), do: other

  defp new_path(dir), do: Path.join(dir, "#{System.unique_integer([:positive])}.amqhora")

  defp create!(path \\ ":memory:", opts \\ []) do
    {:ok, c} = Testing.create(path, Keyword.merge([argon2: {8, 1}], opts))
    c
  end

  defp open!(path, opts \\ []) do
    {:ok, c} = Testing.open(path, opts)
    c
  end

  defp dump!(c) do
    {:ok, d} = Testing.dump(c)
    d
  end

  # runs SQL, several statements at once, on a plain connection, as another program would
  defp sql!(path, sql) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      :ok = Exqlite.Sqlite3.execute(conn, sql)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  # a container with a file "a.txt" whose version holds "hello"
  defp with_file(path \\ ":memory:") do
    c = create!(path)
    {:ok, file} = Amqhora.create_file(c, @root, "a.txt")
    {:ok, v} = Amqhora.write(c, file, "hello", media_type: "text/plain")
    {c, file, v}
  end

  defp new_key, do: :crypto.strong_rand_bytes(32)

  # a key as {public key, sign function}
  defp signer(private), do: {Amqhora.Crypto.ed25519_public(private), &Amqhora.Crypto.ed25519_sign(private, &1)}

  defp png(tag), do: <<0x89, "PNG\r\n", 0x1A, "\n", tag::binary>>

  defp paths(c, query) do
    {:ok, hits} = Search.query(c, query)
    Enum.map(hits, & &1.path)
  end

  # a closed container with report.txt holding "quarterly figures", its index built
  defp with_report(path) do
    c = create!(path)

    {:ok, f} =
      Amqhora.create_file(c, @root, "report.txt", content: "quarterly figures", media_type: "text/plain")

    :ok = Search.refresh(c)
    :ok = Amqhora.close(c)
    f
  end

  # --- signatures ---

  test "a version's signature stays valid when the file changes; the container's reports the change" do
    {c, file, v} = with_file()
    key = new_key()
    {:ok, sig} = Signatures.sign_version(c, file, v, key, "Jane")
    {:ok, whole} = Signatures.sign_container(c, key)
    assert {:ok, [%{signer: "Jane", version: ^v}, %{signer: "", version: nil}]} = Signatures.all(c)
    {:ok, _} = Amqhora.write(c, file, "changed", media_type: "text/plain")
    assert {:ok, :changed} = Signatures.verify(c, whole)
    assert {:ok, :valid} = Signatures.verify(c, sig)
    assert code(Signatures.verify(c, @missing)) == :not_found
  end

  test "signing is checked: INVALID_TEXT, NOT_A_FILE, NOT_FOUND, IN_TRASH" do
    {c, file, v} = with_file()
    key = new_key()
    long = String.duplicate("x", 1025)
    assert code(Signatures.sign_version(c, file, v, key, long)) == :invalid_text
    assert code(Signatures.sign_container(c, key, long)) == :invalid_text
    assert code(Signatures.sign_version(c, file, v, key, <<0xFF>>)) == :invalid_text
    assert code(Signatures.sign_version(c, @root, v, key)) == :not_a_file
    assert code(Signatures.sign_version(c, file, @root, key)) == :not_found
    :ok = Amqhora.set_keep_copies(c, file, :all)
    {:ok, _} = Amqhora.write(c, file, "two", media_type: "text/plain")
    :ok = Amqhora.Trash.delete_version(c, file, v)
    assert code(Signatures.sign_version(c, file, v, key)) == :in_trash
    assert code(Signatures.sign_version(c, file, v, key, String.duplicate("x", 1024))) == :in_trash
    assert {:ok, []} = Signatures.all(c)
  end

  test "only Ed25519 keys sign" do
    c = create!()

    for key <- [nil, %{}, <<0::248>>, {<<0::256>>, :not_a_function}, {<<0::248>>, fn _ -> <<0::512>> end}] do
      assert_raise ArgumentError, fn -> Signatures.sign_container(c, key) end
    end

    assert {:ok, []} = Signatures.all(c)
  end

  test "a signature that does not verify with the signer's public key is refused and changes nothing" do
    {c, file, v} = with_file()
    before = dump!(c)
    {public, sign} = signer(new_key())
    {other_public, _} = signer(new_key())

    for key <- [{other_public, sign}, {public, fn _ -> "not a signature" end}, {public, fn _ -> nil end}] do
      assert_raise ArgumentError, fn -> Signatures.sign_version(c, file, v, key) end
      assert_raise ArgumentError, fn -> Signatures.sign_container(c, key) end
    end

    assert dump!(c) == before
  end

  test "a signer that fails fails the signing with its error and changes nothing" do
    {c, file, v} = with_file()
    before = dump!(c)
    {public, _} = signer(new_key())
    key = {public, fn _ -> raise "the card was removed" end}
    assert_raise RuntimeError, "the card was removed", fn -> Signatures.sign_version(c, file, v, key) end
    assert_raise RuntimeError, "the card was removed", fn -> Signatures.sign_container(c, key) end
    assert dump!(c) == before
  end

  test "the signer runs without the write lock; a change meanwhile that fails a check fails the signing",
       %{dir: dir} do
    path = new_path(dir)
    {c, file, version} = with_file(path)
    other = open!(path)
    :ok = Amqhora.set_keep_copies(c, file, :all)
    private = new_key()
    {public, _} = signer(private)
    during = :ets.new(:during, [:public])
    :ets.insert(during, {:fun, fn -> :ok = Properties.set(other, "k", "v") end})

    slow =
      {public,
       fn payload ->
         [{:fun, f}] = :ets.lookup(during, :fun)
         f.()
         Amqhora.Crypto.ed25519_sign(private, payload)
       end}

    {:ok, sid} = Signatures.sign_version(c, file, version, slow)
    assert {:ok, :valid} = Signatures.verify(c, sid)
    assert {:ok, "v"} = Properties.get(c, "k")

    # the version goes to the trash while the key signs: the second pass fails
    :ets.insert(
      during,
      {:fun,
       fn ->
         {:ok, _} = Amqhora.write(other, file, "newer", media_type: "text/plain")
         :ok = Amqhora.Trash.delete_version(other, file, version)
       end}
    )

    assert code(Signatures.sign_version(c, file, version, slow)) == :in_trash
    assert {:ok, [_]} = Signatures.all(c)
    :ok = Amqhora.close(other)
    :ok = Amqhora.close(c)
  end

  test "a signature whose payload was changed is invalid", %{dir: dir} do
    path = new_path(dir)
    {c, file, v} = with_file(path)
    {:ok, sig} = Signatures.sign_version(c, file, v, new_key())
    :ok = Amqhora.close(c)

    sql!(
      path,
      "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) " <>
        "WHERE scope = 'version'"
    )

    d = open!(path)
    assert {:ok, :invalid} = Signatures.verify(d, sig)
    :ok = Amqhora.close(d)
  end

  test "a signature of the reserved scheme cms dumps without a public key and needs a newer library to verify",
       %{dir: dir} do
    path = new_path(dir)
    :ok = Amqhora.close(create!(path))
    id = "0190000000007000800000000000000a"

    sql!(
      path,
      "INSERT INTO signatures (id, scope, scheme, payload, signature, created_at) " <>
        "VALUES (x'#{id}', 'container', 'cms', x'7b7d', x'00', 0)"
    )

    c = open!(path)
    assert [%{"public_key" => nil, "scheme" => "cms"}] = dump!(c)["signatures"]
    assert JSON.encode!(dump!(c)["signatures"]) =~ ~S("public_key":null)
    assert code(Signatures.verify(c, ID.parse!(id))) == :unsupported_version
    assert {:ok, [%{public_key: nil, scheme: "cms"}]} = Signatures.all(c)
    :ok = Amqhora.close(c)
  end

  test "a sealed version's signature covers the MACs of its comment and author, which need the key" do
    c = create!()
    key = new_key()
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, f} = Amqhora.create_file(c, @root, "f")
    {:ok, v} = Amqhora.write(c, f, "x", media_type: "text/plain", sealing: :sealed, comment: "secret note")
    {:ok, sig} = Signatures.sign_version(c, f, v, key)
    {:ok, [%{payload: payload}]} = Signatures.all(c)
    assert payload =~ ~S("comment_mac":")
    refute payload =~ "secret note"
    :ok = Encryption.lock(c)
    assert code(Signatures.verify(c, sig)) == :locked
    assert code(Signatures.sign_version(c, f, v, key)) == :locked
    # without a comment or author, no key is needed
    :ok = Encryption.unlock(c, "pw")
    {:ok, w} = Amqhora.write(c, f, "y", media_type: "text/plain", sealing: :sealed)
    :ok = Encryption.lock(c)
    {:ok, sig} = Signatures.sign_version(c, f, w, key)
    assert {:ok, :valid} = Signatures.verify(c, sig)
  end

  test "signatures sign RFC 8785 JSON: keys sorted, strings escaped as JSON.stringify does" do
    {c, file, _} = with_file()
    comment = "q\"\\\b\t\n\f\r\u0001\u007Fé﻿"
    {:ok, v} = Amqhora.write(c, file, "x", media_type: "text/plain", comment: comment, author: "A")
    {:ok, _} = Signatures.sign_version(c, file, v, new_key())
    {:ok, [%{payload: payload}]} = Signatures.of_version(c, v)
    assert String.starts_with?(payload, ~S({"blob_hash":"))
    assert payload =~ ~S("comment":"q\"\\\b\t\n\f\r\u0001) <> "\u007Fé﻿" <> ~S(","created_at":)
    assert payload =~ ~S("created_by":"A","media_type":"text/plain","node_id":")
    keys = ~w(blob_hash comment created_at created_by media_type node_id scope size version_id)
    at = for k <- keys, do: payload |> :binary.match(~s("#{k}":)) |> elem(0)
    assert at == Enum.sort(at)
    assert JSON.decode!(payload) |> Map.keys() |> Enum.sort() == keys
  end

  # --- previews ---

  test "a preview for a size is the smallest at least as large, else the largest" do
    c = create!()
    {:ok, file} = Amqhora.create_file(c, @root, "a.txt")
    assert {:ok, nil} = Previews.get(c, file, 64)
    for px <- [256, 32, 1024], do: :ok = Previews.set(c, file, png(Integer.to_string(px)), px)

    for {min_px, want} <- [{1, 32}, {32, 32}, {33, 256}, {256, 256}, {1000, 1024}, {4096, 1024}] do
      assert {:ok, %{max_px: ^want, media_type: "image/png", image: image}} = Previews.get(c, file, min_px)
      assert image == png(Integer.to_string(want))
    end

    assert {:ok, all} = Previews.all(c, file)
    assert Enum.map(all, & &1.max_px) == [32, 256, 1024]
    assert code(Previews.get(c, @missing, 1)) == :not_found
    assert code(Previews.set(c, file, png("x"), 4097)) == :invalid_preview
    assert code(Previews.set(c, @missing, png("x"), 15)) == :not_found
  end

  test "the container's previews are the root's" do
    c = create!()
    :ok = Previews.set_container(c, png("cover"), 128)
    assert {:ok, %{image: image, node: @root}} = Previews.container(c, 512)
    assert image == png("cover")
    assert code(Previews.set_container(c, "GIF89a", 128)) == :invalid_preview
    assert code(Previews.use_as_container(c, @root)) == :is_root
  end

  test "previews marked sealed by another program need the key", %{dir: dir} do
    path = new_path(dir)
    c = create!(path)
    :ok = Previews.set_container(c, png("cover"), 128)
    :ok = Amqhora.close(c)
    sql!(path, "UPDATE previews SET encryption = 'xchacha20poly1305'")
    d = open!(path)
    assert code(Previews.container(d, 1)) == :locked
    :ok = Amqhora.close(d)
  end

  test "previews are sealed with the content, those before and after; none can be set while locked" do
    c = create!()
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, f} = Amqhora.create_file(c, @root, "f")
    :ok = Previews.set(c, f, png("before"), 64)
    assert {:ok, [%{sealed: false}]} = Previews.all(c, f)
    {:ok, _} = Amqhora.write(c, f, "x", media_type: "text/plain", sealing: :sealed)
    :ok = Previews.set(c, f, png("after"), 128)
    {:ok, all} = Previews.all(c, f)
    assert Enum.all?(all, & &1.sealed), inspect(all)
    assert hd(all).image == png("before")
    :ok = Encryption.lock(c)
    assert code(Previews.set(c, f, png("locked"), 32)) == :locked
    assert code(Previews.use_as_container(c, f)) == :locked
    previews = dump!(c)["previews"]
    assert Enum.all?(previews, &(&1["hash"] == nil and &1["size"] > 0)), inspect(previews)
  end

  test "previews are PNG, JPEG or WebP by their magic numbers" do
    assert Previews.media_type(png("rest")) == "image/png"
    assert Previews.media_type(<<0xFF, 0xD8, 0xFF, 0xE0>>) == "image/jpeg"
    assert Previews.media_type("RIFF\0\0\0\0WEBPVP8 ") == "image/webp"
    assert Previews.media_type("RIFF\0\0\0\0WEB") == nil
    assert Previews.media_type("GIF89a") == nil
    assert Previews.media_type("") == nil
  end

  # --- search ---

  test "search finds names, properties and content, follows changes at once, and checks the query" do
    c = create!()
    {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
    {:ok, f} = Amqhora.create_file(c, docs, "notes.md")
    {:ok, v} = Amqhora.write(c, f, "Meeting about the invoice", media_type: "text/markdown; charset=utf-8")
    :ok = NodeProperties.set(c, docs, "purpose", "Where Café Über keeps its papers")
    assert {:ok, [hit]} = Search.query(c, "invoice", 10)
    assert %{node: ^f, version: ^v, path: "Docs/notes.md"} = hit
    assert hit.snippet =~ "[invoice]"
    assert paths(c, "cafe uber") == ["Docs"], "diacritics"
    # a rename, a new version and the trash show at once
    :ok = Amqhora.rename(c, f, "minutes.md")
    {:ok, _} = Amqhora.write(c, f, "nothing to pay", media_type: "text/plain")
    assert paths(c, "invoice") == []
    assert paths(c, "minutes pay") == ["Docs/minutes.md"]
    :ok = Amqhora.Trash.delete(c, docs)
    assert paths(c, "pay") == []

    for {query, limit} <- [
          {"", 1},
          {"   ", 1},
          {String.duplicate("a", 4097), 1},
          {"\"unclosed", 1},
          {"a.b", 1},
          {"(a", 1},
          {"a:b", 1},
          {<<0xED, 0xA0, 0x80>>, 1},
          {nil, 1},
          {"a", 0},
          {"a", 1001},
          {"a", 1.5}
        ] do
      assert code(Search.query(c, query, limit)) == :invalid_query, "#{inspect(query)} #{limit}"
    end

    for query <- [String.duplicate("a", 4096), "\"a phrase\"", "a OR b", "pre*"] do
      assert {:ok, _} = Search.query(c, query, Search.max_limit())
    end

    :ok = Search.drop(c)
    :ok = Search.drop(c)
    assert paths(c, "nothing") == []
  end

  test "search indexes only plain content of a textual media type in valid UTF-8" do
    c = create!()

    for {name, media_type, content} <- [
          {"json", "application/ld+json", ~S({"word": "needle"})},
          {"toml", "Application/TOML", ~S(word = "needle")},
          {"markdown", "TEXT/Markdown; charset=utf-8", "needle"},
          {"svg", "image/svg+xml", "<svg>needle</svg>"},
          {"binary", "application/octet-stream", "needle"},
          {"png", "image/png", "needle"},
          {"bad utf-8", "text/plain", "needle " <> <<0xFF>>}
        ] do
      {:ok, _} = Amqhora.create_file(c, @root, name, content: content, media_type: media_type)
    end

    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, _} = Amqhora.create_file(c, @root, "sealed", content: "needle", media_type: "text/plain", sealing: :sealed)
    assert Enum.sort(paths(c, "needle")) == ["json", "markdown", "svg", "toml"]
  end

  # the library's connection is defensive (shadow tables cannot be written
  # with SQL), with trusted_schema off, cell_size_check on and no mmap
  test "search works under the settings of R10" do
    c = create!()
    {:ok, f} = Amqhora.create_file(c, @root, "a.txt", content: "hello world", media_type: "text/plain")
    sql = fn s -> Amqhora.Container.run(c, fn st -> Amqhora.DB.all!(st.conn, s, []) end) end
    assert {:ok, [[0]]} = sql.("PRAGMA trusted_schema")
    assert {:ok, [[1]]} = sql.("PRAGMA cell_size_check")
    assert {:ok, [%{node: ^f}]} = Search.query(c, "world")
    assert {:error, %Amqhora.SQLiteError{message: message}} = sql.("UPDATE cache_search_data SET block = x'00'")
    assert message =~ "may not be modified"
  end

  for damage <- [
        @damage_blocks,
        "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
        "UPDATE cache_search_content SET c0 = 'ghost'",
        "DROP TABLE cache_search; CREATE TABLE cache_search (name TEXT, ghost TEXT)",
        "DROP TABLE cache_search; CREATE VIRTUAL TABLE cache_search USING fts5(name, ghost)",
        "DROP TABLE cache_search; CREATE TABLE cache_search_data (ghost)"
      ] do
    test "a search index another program wrote is built again before the first search: #{damage}", %{dir: dir} do
      path = new_path(dir)
      with_report(path)
      sql!(path, unquote(damage))
      c = open!(path)
      assert paths(c, "figures") == ["report.txt"]
      assert paths(c, "ghost") == []
      :ok = Amqhora.close(c)
    end
  end

  test "a search index is built again after another connection's commit, also with damaged blocks", %{dir: dir} do
    path = new_path(dir)
    with_report(path)
    c = open!(path)
    :ok = Search.refresh(c)
    sql!(path, "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')")
    assert paths(c, "ghost") == []
    assert paths(c, "report") == ["report.txt"]
    sql!(path, @damage_blocks)
    assert {:ok, []} = Maintenance.check(c), "check read the index"
    assert paths(c, "report") == ["report.txt"]
    # a refused query rolls the refresh back, and the next search still works
    sql!(path, @damage_blocks)
    assert code(Search.query(c, "(a", 1)) == :invalid_query
    assert paths(c, "quarterly") == ["report.txt"]
    :ok = Amqhora.close(c)
  end

  test "a search index is built again when the damage is committed while the search waits for the write lock",
       %{dir: dir} do
    path = new_path(dir)
    with_report(path)
    c = open!(path)
    :ok = Search.refresh(c)
    test = self()

    other =
      Task.async(fn ->
        {:ok, conn} = Exqlite.Sqlite3.open(path)
        :ok = Exqlite.Sqlite3.execute(conn, "BEGIN IMMEDIATE")
        :ok = Exqlite.Sqlite3.execute(conn, @damage_blocks)
        send(test, :locked)
        Process.sleep(300)
        :ok = Exqlite.Sqlite3.execute(conn, "COMMIT")
        Exqlite.Sqlite3.close(conn)
      end)

    assert_receive :locked, 10_000
    assert paths(c, "figures") == ["report.txt"]
    Task.await(other)
    :ok = Amqhora.close(c)
  end

  test "check does not read a damaged search index and reports nothing, though FTS5's own check finds it",
       %{dir: dir} do
    path = new_path(dir)
    with_report(path)
    sql!(path, @damage_blocks)
    {:ok, conn} = Exqlite.Sqlite3.open(path, mode: [:readonly])
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "PRAGMA integrity_check")
    line = Exqlite.Sqlite3.step(conn, stmt)
    Exqlite.Sqlite3.release(conn, stmt)
    Exqlite.Sqlite3.close(conn)
    assert line != {:row, ["ok"]}, "the damage is not visible to FTS5's check"
    c = open!(path)
    assert {:ok, []} = Maintenance.check(c, content: true)
    assert paths(c, "figures") == ["report.txt"]
    :ok = Amqhora.close(c)
  end

  test "a clean copy leaves the search index out, and a search in the copy builds it again", %{dir: dir} do
    c = create!(new_path(dir))
    {:ok, _} = Amqhora.create_file(c, @root, "secret.txt", content: "password hunter2", media_type: "text/plain")
    :ok = Search.refresh(c)
    path = new_path(dir)
    :ok = Maintenance.clean_copy(c, path)
    refute File.read!(path) =~ "hunter2" and File.read!(path) =~ "cache_search"
    copy = open!(path)
    assert length(paths(copy, "hunter2")) == 1
    :ok = Amqhora.close(copy)
    :ok = Amqhora.close(c)
  end

  # A container opened read-only searches an index of its own in a temporary
  # database: the same hits in the same order as a read-write open, the file
  # unchanged, the file's own cache_search (forged and damaged here) never
  # read, and a change by another connection found by the next search.
  test "a read-only container searches an index of its own", %{dir: dir} do
    path = new_path(dir)
    c = create!(path)
    {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
    :ok = NodeProperties.set(c, docs, "title", "Quarterly papers")
    {:ok, f} = Amqhora.create_file(c, docs, "report.txt", content: "quarterly figures", media_type: "text/plain")

    {:ok, g} =
      Amqhora.create_file(c, docs, "notes.md",
        content: "figures, more figures and a report",
        media_type: "text/markdown"
      )

    queries = ["figures", "quarterly", "report OR papers", "fig*", "title: papers"]
    expected = for q <- queries, do: Search.query!(c, q, 50)
    :ok = Amqhora.close(c)

    sql!(
      path,
      "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead'); " <>
        "UPDATE cache_search SET name = 'ghost' WHERE name = 'report.txt'; " <> @damage_blocks
    )

    before = File.read!(path)
    r = open!(path, read_only: true)
    for {q, want} <- Enum.zip(queries, expected), do: assert(Search.query(r, q, 50) == {:ok, want}, q)
    assert paths(r, "ghost") == []
    :ok = Search.refresh(r)
    assert {:error, %Amqhora.SQLiteError{} = e} = Search.drop(r)
    assert Amqhora.SQLiteError.read_only?(e)
    assert Enum.sort(paths(r, "quarterly")) == ["Docs", "Docs/report.txt"]
    :ok = Amqhora.close(r)
    assert File.read!(path) == before, "a read-only search wrote the file"

    r = open!(path, read_only: true)
    assert Enum.sort(paths(r, "figures")) == ["Docs/notes.md", "Docs/report.txt"]
    w = open!(path)
    :ok = Amqhora.rename(w, f, "summary.txt")
    {:ok, _} = Amqhora.write(w, g, "nothing left", media_type: "text/plain")
    :ok = Amqhora.Trash.delete(w, docs)
    {:ok, _} = Amqhora.create_file(w, @root, "new.txt", content: "fresh figures", media_type: "text/plain")
    :ok = Amqhora.close(w)
    assert paths(r, "figures") == ["new.txt"]
    assert paths(r, "summary") == []
    :ok = Amqhora.close(r)
  end

  test "a search index does not keep quick_check from finding damage elsewhere", %{dir: dir} do
    path = new_path(dir)
    with_report(path)
    sql!(path, "PRAGMA ignore_check_constraints = ON; UPDATE nodes SET is_writable = 5 WHERE type = 'file'")
    assert code(Testing.open(path)) == :corrupt
  end

  # --- node properties ---

  test "node properties change no node; the root, read-only files and the trash carry them, copies copy them, purging removes them" do
    c = create!()
    {:ok, f} = Amqhora.create_file(c, @root, "a.txt")
    {:ok, before} = Amqhora.node(c, f)
    :ok = NodeProperties.set(c, f, "title", "A title")
    :ok = NodeProperties.set(c, f, "tags", ~S(["invoice","2026"]))
    assert {:ok, ^before} = Amqhora.node(c, f)
    assert {:ok, "A title"} = NodeProperties.get(c, f, "title")
    assert {:ok, nil} = NodeProperties.get(c, f, "missing")
    assert {:ok, %{"tags" => ~S(["invoice","2026"]), "title" => "A title"}} = NodeProperties.all(c, f)
    :ok = NodeProperties.remove(c, f, "title")
    :ok = NodeProperties.remove(c, f, "never set")
    assert {:ok, all} = NodeProperties.all(c, f)
    assert map_size(all) == 1
    :ok = NodeProperties.set(c, @root, "k", "root")
    :ok = Amqhora.set_writable(c, f, false)
    :ok = NodeProperties.set(c, f, "k", "read-only")
    :ok = Amqhora.Trash.delete(c, f)
    :ok = NodeProperties.set(c, f, "k", "in the trash")
    :ok = Amqhora.Trash.restore(c, f)
    {:ok, cp} = Amqhora.copy(c, f, @root, "b.txt")
    assert {:ok, "in the trash"} = NodeProperties.get(c, cp, "k")
    :ok = Amqhora.Trash.purge(c, f)
    hex = ID.hex(f)
    assert Enum.filter(dump!(c)["node_properties"], &(&1["node"] == hex)) == []
  end

  test "node properties are checked: NOT_FOUND first, then keys of 1 to 255 bytes and values of at most 64 KiB of UTF-8" do
    c = create!()
    {:ok, f} = Amqhora.create_file(c, @root, "a.txt")
    too_long = String.duplicate("v", 65_537)

    for {node, key, value, want} <- [
          {@missing, "", too_long, :not_found},
          {f, "", too_long, :invalid_property},
          {f, String.duplicate("k", 256), "x", :invalid_property},
          {f, String.duplicate("k", 255), String.duplicate("v", 65_536), :ok},
          {f, "k", too_long, :invalid_property},
          {f, "k", <<0xED, 0xA0, 0x80>>, :invalid_property},
          {f, <<0xED, 0xB0, 0x80>>, "x", :invalid_property},
          {f, String.duplicate("é", 128), "x", :invalid_property}
        ] do
      assert code(NodeProperties.set(c, node, key, value)) == want, "#{ID.hex(node)} #{String.slice(key, 0, 10)}"
    end

    assert code(NodeProperties.remove(c, @missing, "k")) == :not_found
    assert code(NodeProperties.get(c, @missing, "k")) == :not_found
    assert code(NodeProperties.all(c, @missing)) == :not_found
  end

  test "node properties that are not text read as not set and dump as null; setting the key replaces them",
       %{dir: dir} do
    path = new_path(dir)
    c = create!(path)
    {:ok, f} = Amqhora.create_file(c, @root, "a.txt")
    :ok = Amqhora.close(c)
    x = "x'#{ID.hex(f)}'"

    sql!(
      path,
      "INSERT INTO node_properties VALUES (#{x}, 'n', 42), (#{x}, 'b', x'00ff'), (#{x}, 'z', NULL), (#{x}, 't', 'text')"
    )

    d = open!(path)
    assert {:ok, nil} = NodeProperties.get(d, f, "n")
    assert {:ok, %{"t" => "text"}} == NodeProperties.all(d, f)

    assert Enum.map(dump!(d)["node_properties"], &{&1["key"], &1["value"]}) ==
             [{"b", nil}, {"n", nil}, {"t", "text"}, {"z", nil}]

    :ok = NodeProperties.set(d, f, "b", "now text")
    assert {:ok, "now text"} = NodeProperties.get(d, f, "b")
    :ok = Amqhora.close(d)
  end

  test "container properties are checked and an unchanged one stays as it was" do
    c = create!()
    :ok = Properties.set(c, "k", "v")
    :ok = Properties.set(c, "k", "v")
    assert {:ok, %{"k" => "v"}} == Properties.all(c)
    assert code(Properties.set(c, "", "v")) == :invalid_property
    assert code(Properties.set(c, String.duplicate("k", 256), "v")) == :invalid_property
    assert code(Properties.set(c, "k", String.duplicate("v", 65_537))) == :invalid_property
    assert code(Properties.set(c, "k", <<0xFF>>)) == :invalid_property
    :ok = Properties.set(c, String.duplicate("k", 255), String.duplicate("v", 65_536))
    :ok = Properties.remove(c, "never set")
    assert {:ok, nil} = Properties.get(c, "never set")
  end

  # --- the register of extension tables ---

  test "the register checks names, purposes and owners, and changes nothing when registered again" do
    now = :atomics.new(1, [])
    :atomics.put(now, 1, 1000)
    c = create!(":memory:", clock: fn -> :atomics.get(now, 1) end)
    o1025 = String.duplicate("o", 1025)

    for {name, purpose, owner, want} <- [
          {"", "", o1025, :invalid_table},
          {"x_", "p", "", :invalid_table},
          {"cache_", "p", "", :invalid_table},
          {"X_app", "p", "", :invalid_table},
          {"x_app-data", "p", "", :invalid_table},
          {"app", "p", "", :invalid_table},
          {"x_" <> String.duplicate("a", 254), "p", "", :invalid_table},
          {"x_app", "", o1025, :invalid_property},
          {"x_app", String.duplicate("p", 65_537), "", :invalid_property},
          {"x_app", "p", o1025, :invalid_property},
          {"x_" <> String.duplicate("a", 253), String.duplicate("p", 65_536), String.duplicate("o", 1024), :ok},
          {"cache_thumbs", "Thumbnails", "", :ok},
          {"x_acme_log", "One row per change", "ACME Notes 2.1", :ok}
        ] do
      assert code(Extensions.register(c, name, purpose, owner)) == want, String.slice(name, 0, 12)
    end

    assert {:ok, %{purpose: "One row per change", owner: "ACME Notes 2.1", changed_at: 1000}} =
             Extensions.get(c, "x_acme_log")

    # the same again changes nothing; another owner replaces it
    :atomics.put(now, 1, 2000)
    :ok = Extensions.register(c, "x_acme_log", "One row per change", "ACME Notes 2.1")
    assert {:ok, %{changed_at: 1000}} = Extensions.get(c, "x_acme_log")
    :ok = Extensions.register(c, "x_acme_log", "One row per change", "")
    assert {:ok, %{changed_at: 2000, owner: nil}} = Extensions.get(c, "x_acme_log")
    {:ok, all} = Extensions.all(c)
    assert length(all) == 3
    assert [%{name: "cache_thumbs"}, _, %{name: "x_acme_log"}] = all
    :ok = Extensions.remove(c, "x_acme_log")
    :ok = Extensions.remove(c, "x_never")
    :ok = Extensions.remove(c, "not valid")
    assert {:ok, nil} = Extensions.get(c, "x_acme_log")
  end

  test "extension tables take x_ and cache_ names of lower-case ASCII letters, digits and _" do
    for {name, ok} <- [
          {"x_a", true},
          {"x__", true},
          {"cache_search", true},
          {"x_", false},
          {"cache_", false},
          {"X_a", false},
          {"x_A", false},
          {"x-a", false},
          {"x_ä", false},
          {"xa", false},
          {"nodes", false},
          {"x_a\n", false},
          {"x_" <> String.duplicate("a", 253), true},
          {"x_" <> String.duplicate("a", 254), false}
        ] do
      assert Extensions.valid_name?(name) == ok, inspect(name)
    end
  end

  test "check reports registered tables that are missing, and repair leaves the register as it is" do
    c = create!()
    :ok = Extensions.register(c, "x_later", "Comes with the next migration")
    :ok = Extensions.register(c, "x_now", "Made below")
    assert {:ok, [first, _]} = Maintenance.check(c)
    assert %{kind: :missing_extension_table, detail: "table x_later"} = first
    assert {:ok, [_, _]} = Maintenance.repair(c)
    assert {:ok, [_, _]} = Extensions.all(c)
  end

  test "check and repair report unregistered tables and foreign keys that break R12", %{dir: dir} do
    c = create!(new_path(dir))
    :ok = Extensions.register(c, "x_tasks", "One row per task")
    :ok = Extensions.register(c, "x_find", "Full-text search over the tasks")
    {:ok, db} = Amqhora.open_app_connection(c)

    for sql <- [
          "CREATE TABLE x_tasks (id INTEGER PRIMARY KEY, node BLOB REFERENCES nodes(id) ON DELETE CASCADE, title TEXT)",
          """
          CREATE TABLE x_notes (
            node BLOB REFERENCES nodes ON DELETE CASCADE,
            parent BLOB REFERENCES nodes(parent_id) ON DELETE CASCADE,
            version BLOB REFERENCES versions(id),
            task INTEGER REFERENCES x_tasks)
          """,
          "CREATE VIRTUAL TABLE x_find USING fts5(text)"
        ] do
      :ok = Exqlite.Sqlite3.execute(db, sql)
    end

    :ok = Exqlite.Sqlite3.close(db)

    finds = [
      "foreign_key: x_notes has a foreign key to columns that are not unique",
      "unregistered_extension_table: table x_notes",
      "extension_foreign_key: table x_notes: foreign key (parent) to nodes",
      "extension_foreign_key: table x_notes: foreign key (version) to versions"
    ]

    for run <- [&Maintenance.check/1, &Maintenance.repair/1] do
      assert {:ok, problems} = run.(c)
      assert Enum.map(problems, &"#{&1.kind}: #{&1.detail}") == finds
    end

    :ok = Amqhora.close(c)
  end

  test "the register merges by name, the later entry winning; a removal is not merged", %{dir: dir} do
    now = :atomics.new(1, [])
    :atomics.put(now, 1, 1000)
    clock = fn -> :atomics.get(now, 1) end
    a_path = new_path(dir)
    b_path = new_path(dir)
    a = create!(a_path, clock: clock)
    :ok = Extensions.register(a, "x_both", "base")
    :ok = Extensions.register(a, "x_gone", "removed in a")
    :ok = Testing.vacuum_into(a, b_path)
    b = open!(b_path, clock: clock)
    :atomics.put(now, 1, 2000)
    :ok = Extensions.register(a, "x_both", "from a", "A")
    :ok = Extensions.remove(a, "x_gone")
    :atomics.put(now, 1, 3000)
    :ok = Extensions.register(b, "x_both", "from b")
    :ok = Extensions.register(b, "cache_b", "only b", "B")
    {:ok, _} = Amqhora.merge(a, b)
    {:ok, got} = Extensions.all(a)

    assert Enum.map(got, &{&1.name, &1.purpose, &1.owner}) == [
             {"cache_b", "only b", "B"},
             {"x_both", "from b", nil},
             {"x_gone", "removed in a", nil}
           ]

    {:ok, _} = Amqhora.merge(b, a)
    assert {:ok, ^got} = Extensions.all(b)
    :ok = Amqhora.close(b)
    :ok = Amqhora.close(a)
  end
end

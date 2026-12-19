defmodule Amqhora.TreeContentTest do
  # The tree, content and versions beyond what the conformance tests reach:
  # paths, error messages, IDs, byte order marks, roles, chunks, defaults,
  # pruning and the version trash (Go's container_test.go, content_test.go,
  # id_internal_test.go; TypeScript's tree.test.ts and content.test.ts).
  use ExUnit.Case, async: true

  import Bitwise, only: [<<<: 2]

  alias Amqhora.{Error, ID, Properties, Testing, Trash}

  @root ID.root()

  defp container(chunk_size \\ 4) do
    {:ok, c} = Testing.create(":memory:", chunk_size: chunk_size)
    c
  end

  defp code({:error, %Error{code: code}}), do: code
  defp code(other), do: other

  describe "the tree" do
    test "finds nodes by path, also with slashes around it, and not in the trash" do
      c = container()
      docs = Amqhora.create_folder!(c, @root, "Docs")
      readme = Amqhora.create_file!(c, docs, "readme.md")
      for path <- ["Docs/readme.md", "/Docs/readme.md/"], do: assert(Amqhora.node_at!(c, path).id == readme, path)
      assert Amqhora.node_at!(c, "").kind == :root
      assert Amqhora.path_of!(c, readme) == "Docs/readme.md"
      :ok = Trash.delete!(c, docs)
      assert code(Amqhora.node_at(c, "Docs/readme.md")) == :not_found
      assert {:ok, true} = Trash.contains?(c, readme)
      assert [%{deleted_at: deleted}] = Amqhora.all_children!(c, @root)
      assert deleted != nil
      assert Amqhora.children!(c, @root) == []
    end

    test "gives the fields of a node" do
      c = container()
      docs = Amqhora.node!(c, Amqhora.create_folder!(c, @root, "Docs"))
      assert %{kind: :folder, deleted_at: nil, parent: @root, keep_copies: 0, change_count: 0, head: nil} = docs
      assert %{keep_copies: 3} = Amqhora.node!(c, Amqhora.create_file!(c, @root, "a"))
      assert %{kind: :root, parent: nil, name: ""} = Amqhora.root!(c)
    end

    test "names nodes in errors by ID, never by name, and starts the message with the code" do
      c = container()
      docs = Amqhora.create_folder!(c, @root, "Docs")
      Amqhora.create_file!(c, docs, "secret name")
      {:error, e} = Amqhora.create_file(c, docs, "secret name")
      message = Exception.message(e)
      assert e.code == :name_taken
      assert message =~ ~r/^(amqhora: )?NAME_TAKEN/, message
      refute message =~ "secret name"
      missing = ID.parse!("00000000000000000000000000000042")

      for {:error, m} <- [Amqhora.rename(c, missing, "b"), Amqhora.move(c, docs, missing)] do
        assert m.code == :not_found
        assert Exception.message(m) =~ ID.hex(missing) or Exception.message(m) =~ ID.to_string(missing)
      end

      {:error, w} = Amqhora.write(c, docs, <<0>>)
      assert w.code == :not_a_file
      assert Exception.message(w) =~ ID.hex(docs) or Exception.message(w) =~ ID.to_string(docs)
    end

    test "moves and renames in one change with move_as" do
      c = container()
      a = Amqhora.create_folder!(c, @root, "A")
      f = Amqhora.create_file!(c, @root, "f.txt")
      :ok = Amqhora.move_as!(c, f, a, "g.txt")
      assert %{parent: ^a, name: "g.txt", change_count: 1} = Amqhora.node!(c, f)
      :ok = Amqhora.move_as!(c, f, a, "g.txt")
      assert %{change_count: 1} = Amqhora.node!(c, f), "the same folder and name change nothing"
      assert code(Amqhora.move_as(c, a, a, "B")) == :cycle
    end

    test "a head that is already current changes nothing and counts nothing" do
      c = container()
      f = Amqhora.create_file!(c, @root, "a", content: "x")
      before = Amqhora.node!(c, f)
      :ok = Amqhora.set_head!(c, f, before.head)
      assert Amqhora.node!(c, f) == before
    end

    test "uses every ID once: one taken, or of a purged node, is refused" do
      {:ok, c} = Testing.create(":memory:", ids: fn -> ID.parse!("0190f5e27b1c7d3e8f000123456789ab") end)
      # the container's own ID is no node's
      f = Amqhora.create_folder!(c, @root, "a")
      assert code(Amqhora.create_folder(c, @root, "b")) == :id_taken
      :ok = Trash.purge!(c, f)
      assert code(Amqhora.create_folder(c, @root, "b")) == :hard_deleted
    end

    test "keeps a leading byte order mark as part of a text" do
      c = container()
      bom = "﻿"
      marked = Amqhora.create_file!(c, @root, bom <> "plain")
      plain = Amqhora.create_file!(c, @root, "plain")
      assert Amqhora.node!(c, marked).name == bom <> "plain"
      assert Amqhora.node_at!(c, bom <> "plain").id == marked
      assert Amqhora.node_at!(c, "plain").id == plain
      assert Amqhora.path_of!(c, marked) == bom <> "plain"
      assert Enum.map(Amqhora.children!(c, @root), & &1.name) == ["plain", bom <> "plain"]
      assert code(Amqhora.rename(c, plain, bom <> "plain")) == :name_taken
      :ok = Properties.set!(c, bom <> "key", bom <> "value")
      assert Properties.get!(c, bom <> "key") == bom <> "value"
      assert Properties.get!(c, "key") == nil
      v = Amqhora.version!(c, Amqhora.write!(c, marked, <<0>>, comment: bom <> "note", author: bom))
      assert {v.comment, v.created_by} == {bom <> "note", bom}
    end

    test "reads a node's role, which only plain SQL sets" do
      path = Path.join(System.tmp_dir!(), "amqhora-role-#{System.unique_integer([:positive])}.amqhora")
      on_exit(fn -> File.rm(path) end)
      c = Amqhora.create!(path)
      f = Amqhora.create_file!(c, @root, "main")
      assert Amqhora.role!(c, f) == nil
      assert Amqhora.role!(c, @root) == nil
      :ok = Amqhora.close(c)

      set = fn sql ->
        {:ok, conn} = Exqlite.Sqlite3.open(path)
        :ok = Exqlite.Sqlite3.execute(conn, sql)
        :ok = Exqlite.Sqlite3.close(conn)
      end

      set.("UPDATE nodes SET role = 'main-document' WHERE name = 'main'")
      r = Amqhora.open!(path)
      assert Amqhora.role!(r, f) == "main-document"
      assert code(Amqhora.role(r, :binary.copy(<<9>>, 16))) == :not_found
      :ok = Amqhora.close(r)
      # nodes is STRICT: only text or NULL, but the text need not be UTF-8
      set.("UPDATE nodes SET role = CAST(x'ff' AS TEXT) WHERE name = 'main'")
      r = Amqhora.open!(path)
      assert code(Amqhora.role(r, f)) == :corrupt
      assert Amqhora.role!(r, @root) == nil
      :ok = Amqhora.close(r)
    end
  end

  describe "IDs" do
    test "are UUIDv7 of the clock's time" do
      {:ok, c} = Testing.create(":memory:", clock: fn -> 0x0190F5E27B1C end)
      id = Amqhora.create_folder!(c, @root, "a")
      assert <<0x0190F5E27B1C::48, 7::4, _::12, 2::2, _::62>> = id
    end

    test "only grow with a clock that stands still" do
      next = Testing.uuid_v7_source(fn -> 1 end)

      Enum.reduce(1..10_000, next.(), fn _, last ->
        id = next.()
        assert id > last and match?(<<1::48, 7::4, _::12, 2::2, _::62>>, id)
        id
      end)
    end

    test "count on into the time, and wrap at the end" do
      after_ = fn hex -> ID.hex(ID.uuid_v7(0, ID.parse!(hex))) end
      assert after_.("0000000000017fffbfffffffffffffff") == "00000000000270008000000000000000"
      assert after_.("000000000001700080000000000000ff") == "00000000000170008000000000000100"
      assert after_.("ffffffffffffffffffffffffffffffff") == "000000000000f000c000000000000000"
    end
  end

  describe "content" do
    test "is stored once, in chunks of the chunk size" do
      c = container()
      a = Amqhora.create_file!(c, @root, "a", content: "0123456789")
      b = Amqhora.create_file!(c, @root, "b", content: "0123456789")
      assert [blob] = Testing.dump!(c)["blobs"]
      assert blob["chunks"] == [4, 4, 2]
      assert blob["hash"] == Base.encode16(:crypto.hash(:sha256, "0123456789"), case: :lower)
      assert Amqhora.read!(c, a) == "0123456789"
      assert Amqhora.read!(c, b) == "0123456789"
    end

    test "reads empty without content and for empty content" do
      c = container()
      file = Amqhora.create_file!(c, @root, "a")
      assert Amqhora.read!(c, file) == ""
      assert Enum.to_list(Amqhora.stream!(c, file)) == []
      Amqhora.write!(c, file, "")
      assert Amqhora.read!(c, file) == ""
      assert [%{"chunks" => []}] = Testing.dump!(c)["blobs"]
    end

    test "reads any range across chunks, and refuses one outside the content" do
      c = container(3)
      content = "abcdefghijk"
      file = Amqhora.create_file!(c, @root, "a", content: content)

      for start <- 0..11, stop <- start..11//1 do
        want = binary_part(content, start, stop - start)
        assert Amqhora.read_range!(c, file, start: start, end: stop) == want
        assert Amqhora.stream!(c, file, start: start, end: stop) |> Enum.join() == want
      end

      for {start, stop} <- [{-1, 1}, {12, 12}, {3, 2}, {0, 12}] do
        assert_raise ArgumentError, fn -> Amqhora.read_range(c, file, start: start, end: stop) end
        assert_raise ArgumentError, fn -> Amqhora.stream(c, file, start: start, end: stop) end
      end
    end

    test "takes the media type of the current version by default" do
      c = container()
      file = Amqhora.create_file!(c, @root, "a", content: "x")
      assert Amqhora.version!(c, Amqhora.node!(c, file).head).media_type == "application/octet-stream"
      Amqhora.write!(c, file, "y", media_type: "text/markdown")
      Amqhora.write!(c, file, "z")
      assert Amqhora.version!(c, Amqhora.node!(c, file).head).media_type == "text/markdown"
      assert Enum.map(Amqhora.versions!(c, file), & &1.version) == ["1", "2", "3"]
    end

    test "refuses options that do not apply" do
      c = container()
      assert_raise ArgumentError, fn -> Amqhora.create_file(c, @root, "a", media_type: "text/plain") end
      assert_raise ArgumentError, fn -> Amqhora.create_file(c, @root, "a", comment: "c") end
      file = Amqhora.create_file!(c, @root, "a", content: "x")
      v = Amqhora.node!(c, file).head
      assert_raise ArgumentError, fn -> Amqhora.revert(c, file, v, media_type: "text/plain") end
      assert_raise ArgumentError, fn -> Amqhora.write(c, file, 42) end
      assert_raise ArgumentError, fn -> Amqhora.write(c, file, "x", sealing: :sometimes) end
      assert length(Amqhora.versions!(c, file)) == 1
    end
  end

  describe "versions" do
    test "branch, revert and keep who wrote them" do
      c = container()
      file = Amqhora.create_file!(c, @root, "a.txt")
      :ok = Amqhora.set_keep_copies!(c, file, :all)
      v1 = Amqhora.write!(c, file, "one", media_type: "text/plain", author: "Jane")
      v2 = Amqhora.write!(c, file, "two", comment: "")
      :ok = Amqhora.set_head!(c, file, v1)
      v3 = Amqhora.write!(c, file, "branch")
      assert Enum.map(Amqhora.versions!(c, file), & &1.version) == ["1", "2", "1.1.1"]
      assert Amqhora.node!(c, file).head == v3
      assert Amqhora.read_version!(c, file, v2) == "two"
      assert %{created_by: "Jane", parent: nil} = Amqhora.version!(c, v1)
      assert Amqhora.version!(c, v2).comment == "", "an empty comment is none"
      v4 = Amqhora.revert!(c, file, v2, comment: "Back to two")
      assert Amqhora.read!(c, file) == "two"
      assert %{parent: ^v3, comment: "Back to two", media_type: "text/plain"} = Amqhora.version!(c, v4)
    end

    test "are pruned to the copies a file keeps" do
      c = container()
      file = Amqhora.create_file!(c, @root, "a.txt")
      assert Amqhora.node!(c, file).keep_copies == 3
      folder = Amqhora.create_folder!(c, @root, "F")
      assert Amqhora.node!(c, folder).keep_copies == 0
      # the head and three previous versions stay; the fifth write prunes the first
      ids = Enum.map(~w(one two three four), &Amqhora.write!(c, file, &1))
      assert Amqhora.version!(c, hd(ids)).version == "1"
      Amqhora.write!(c, file, "five")
      assert code(Amqhora.version(c, hd(ids))) == :not_found
      :ok = Amqhora.set_keep_copies!(c, file, 0)
      assert code(Amqhora.version(c, List.last(ids))) == :not_found
      assert length(Amqhora.versions!(c, file)) == 1
      :ok = Amqhora.set_keep_copies!(c, file, :all)
      assert Amqhora.node!(c, file).keep_copies == :all
      :ok = Amqhora.set_keep_copies!(c, file, 9_007_199_254_740_993)
      assert Amqhora.node!(c, file).keep_copies == 9_007_199_254_740_993

      for bad <- [-2, -1, 1.5, nil, 1 <<< 63] do
        assert_raise ArgumentError, fn -> Amqhora.set_keep_copies(c, file, bad) end
      end

      assert code(Amqhora.set_keep_copies(c, folder, 1)) == :not_a_file
    end

    test "in the trash can be read, and go for good with their content" do
      c = container()
      file = Amqhora.create_file!(c, @root, "a.txt")
      :ok = Amqhora.set_keep_copies!(c, file, :all)
      v1 = Amqhora.write!(c, file, "one")
      v2 = Amqhora.write!(c, file, "two")
      assert code(Trash.delete_version(c, file, v2)) == :is_head
      :ok = Trash.delete_version!(c, file, v1)
      assert Amqhora.version!(c, v1).deleted_at != nil
      assert Amqhora.read_version!(c, file, v1) == "one"
      :ok = Trash.empty!(c)
      assert Amqhora.version!(c, v2).parent == nil, "the child of a hard-deleted version keeps no parent"
      :ok = Amqhora.Maintenance.collect_garbage!(c)
      assert length(Testing.dump!(c)["blobs"]) == 1
    end

    test "refuse an empty media type, and a write to a folder" do
      c = container()
      f = Amqhora.create_file!(c, @root, "a")
      assert code(Amqhora.write(c, f, "", media_type: "")) == :invalid_media_type
      folder = Amqhora.create_folder!(c, @root, "F")
      assert code(Amqhora.read(c, folder)) == :not_a_file
      assert code(Amqhora.write(c, folder, "x")) == :not_a_file
    end
  end

  describe "reading in chunks" do
    test "gives one part per chunk, and refuses a version of another file" do
      c = container()
      a = Amqhora.create_file!(c, @root, "a", content: "0123456789")
      b = Amqhora.create_file!(c, @root, "b", content: "x")
      assert Enum.to_list(Amqhora.stream!(c, a)) == ["0123", "4567", "89"]
      assert Enum.to_list(Amqhora.stream!(c, a, start: 3, end: 9)) == ["3", "4567", "8"]
      assert code(Amqhora.stream(c, a, version: Amqhora.node!(c, b).head)) == :not_found
    end

    test "fails with CORRUPT when only a chunk goes, and keeps failing" do
      path = Path.join(System.tmp_dir!(), "amqhora-chunk-#{System.unique_integer([:positive])}.amqhora")
      on_exit(fn -> File.rm(path) end)
      {:ok, c} = Testing.create(path, chunk_size: 4)
      f = Amqhora.create_file!(c, @root, "a", content: "0123456789")
      s = Amqhora.stream!(c, f)
      {:ok, db} = Amqhora.open_app_connection(c)
      :ok = Exqlite.Sqlite3.execute(db, "DELETE FROM blob_chunks WHERE seq = 1")
      :ok = Exqlite.Sqlite3.close(db)
      for _ <- 1..2, do: assert(%Error{code: :corrupt} = catch_error(Enum.to_list(s)))
    end

    test "lets other calls run between chunks" do
      c = container()
      f = Amqhora.create_file!(c, @root, "a", content: "0123456789")

      parts =
        c
        |> Amqhora.stream!(f)
        |> Enum.map(fn part ->
          Amqhora.create_folder!(c, @root, "while #{part}")
          part
        end)

      assert parts == ["0123", "4567", "89"]
      assert length(Amqhora.children!(c, @root)) == 4
    end
  end
end

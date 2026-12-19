defmodule Amqhora.ContainerTest do
  # What the conformance tests cannot reach: files, damage, rollback,
  # read-only open, IDs and limits (ported from the Go library's tests).
  use ExUnit.Case, async: true

  alias Amqhora.{Error, ID}

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-unit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp code({:error, %Error{code: code}}), do: code
  defp code(other), do: other

  # runs SQL on a plain connection, as another program would
  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp new_container(dir) do
    path = Path.join(dir, "c.amqhora")
    {:ok, c} = Amqhora.create(path)
    {path, c}
  end

  test "create turns on incremental auto vacuum and sets the header (R1, R5)", %{dir: dir} do
    {path, c} = new_container(dir)
    :ok = Amqhora.close(c)
    <<_::binary-68, app_id::32, _::binary>> = File.read!(path)
    assert app_id == 0x414D5131
    {:ok, conn} = Exqlite.Sqlite3.open(path)
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "PRAGMA auto_vacuum")
    assert {:row, [2]} = Exqlite.Sqlite3.step(conn, stmt)
    Exqlite.Sqlite3.release(conn, stmt)
    Exqlite.Sqlite3.close(conn)
  end

  test "create over an existing file fails and leaves it alone", %{dir: dir} do
    path = Path.join(dir, "taken")
    File.write!(path, "mine")
    assert {:error, %File.Error{reason: :eexist}} = Amqhora.create(path)
    assert File.read!(path) == "mine"
  end

  test "a failed create leaves nothing behind", %{dir: dir} do
    path = Path.join(dir, "c.amqhora")
    assert_raise ArgumentError, fn -> Amqhora.create(path, chunk_size: 0) end
    assert_raise ArgumentError, fn -> Amqhora.create(path, chunk_size: 64 * 1024 * 1024 + 1) end
    assert_raise ArgumentError, fn -> Amqhora.create(path, document_type: "not a type") end
    # the empty string is no media type, as in every library; leave the option out for none
    assert_raise ArgumentError, fn -> Amqhora.create(path, document_type: "") end
    assert_raise ArgumentError, fn -> Amqhora.create(path, bogus: 1) end
    refute File.exists?(path)
  end

  test "opening a missing file, a directory or an ordinary database", %{dir: dir} do
    assert {:error, %File.Error{reason: :enoent}} = Amqhora.open(Path.join(dir, "missing"))
    assert code(Amqhora.open(dir)) == :not_a_container
    plain = Path.join(dir, "plain.db")
    sql!(plain, "CREATE TABLE t (x)")
    assert code(Amqhora.open(plain)) == :not_a_container
    text = Path.join(dir, "text")
    File.write!(text, String.duplicate("not a database ", 100))
    assert code(Amqhora.open(text)) == :not_a_container
    empty = Path.join(dir, "empty")
    File.write!(empty, "")
    assert code(Amqhora.open(empty)) == :not_a_container
  end

  test "the order of open's checks (R8–R10)", %{dir: dir} do
    {path, c} = new_container(dir)
    :ok = Amqhora.close(c)
    copy = fn name -> Path.join(dir, name) |> tap(&File.cp!(path, &1)) end

    newer = copy.("newer")
    sql!(newer, "PRAGMA user_version = 2")
    assert code(Amqhora.open(newer)) == :unsupported_version

    reader = copy.("reader")
    sql!(reader, "UPDATE meta SET value = '1.1' WHERE key = 'min_reader_version'")
    assert code(Amqhora.open(reader)) == :unsupported_version

    meta = copy.("meta")
    sql!(meta, "UPDATE meta SET value = 'x' WHERE key = 'chunk_size'")
    assert code(Amqhora.open(meta)) == :not_a_container

    trigger = copy.("trigger")
    sql!(trigger, "CREATE TRIGGER evil AFTER INSERT ON nodes BEGIN SELECT 1; END")
    assert code(Amqhora.open(trigger)) == :not_a_container

    view = copy.("view")
    sql!(view, "CREATE VIEW x_view AS SELECT 1")
    assert code(Amqhora.open(view)) == :not_a_container

    extension = copy.("extension")

    sql!(extension, [
      "CREATE TABLE x_notes (id INTEGER PRIMARY KEY, text TEXT)",
      "CREATE INDEX x_notes_text ON x_notes(text)"
    ])

    assert {:ok, c} = Amqhora.open(extension)
    Amqhora.close(c)

    no_index = copy.("no_index")
    sql!(no_index, "DROP INDEX nodes_parent")
    assert {:ok, c} = Amqhora.open(no_index)
    assert {:ok, [%Amqhora.Problem{kind: :missing_index}]} = Amqhora.Maintenance.check(c)
    Amqhora.close(c)

    check = copy.("check")

    sql!(check, [
      "PRAGMA ignore_check_constraints = ON",
      "UPDATE nodes SET is_writable = 7 WHERE type = 'root'"
    ])

    assert code(Amqhora.open(check)) == :corrupt
  end

  test "reopening keeps the tree; info", %{dir: dir} do
    path = Path.join(dir, "c.amqhora")
    {:ok, c} = Amqhora.create(path, created_by: "Test 1.0", document_type: "application/vnd.test", chunk_size: 3)
    {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
    {:ok, file} = Amqhora.create_file(c, docs, "a.txt", content: "hello world", media_type: "text/plain")
    {:ok, info} = Amqhora.info(c)
    :ok = Amqhora.close(c)
    assert :ok = Amqhora.close(c)

    {:ok, c} = Amqhora.open(path)
    assert {:ok, ^info} = Amqhora.info(c)
    assert info.created_by == "Test 1.0" and info.document_type == "application/vnd.test" and info.chunk_size == 3
    assert {:ok, %{id: ^file}} = Amqhora.node_at(c, "Docs/a.txt")
    assert {:ok, "Docs/a.txt"} = Amqhora.path_of(c, file)
    assert {:ok, "hello world"} = Amqhora.read(c, file)
    assert {:ok, "lo wo"} = Amqhora.read_range(c, file, start: 3, end: 8)
    assert_raise ArgumentError, fn -> Amqhora.read_range(c, file, start: 3, end: 12) end
    :ok = Amqhora.close(c)
    assert {:error, %Amqhora.ClosedError{}} = Amqhora.info(c)
  end

  test "read-only open never writes the file", %{dir: dir} do
    {path, c} = new_container(dir)
    {:ok, _} = Amqhora.create_folder(c, @root, "Docs")
    :ok = Amqhora.close(c)
    before = File.read!(path)
    {:ok, c} = Amqhora.open(path, read_only: true)
    assert {:ok, [%{name: "Docs"}]} = Amqhora.children(c, @root)
    assert {:error, %Amqhora.SQLiteError{} = e} = Amqhora.create_folder(c, @root, "More")
    assert Amqhora.SQLiteError.read_only?(e)
    :ok = Amqhora.close(c)
    assert File.read!(path) == before
  end

  test "a failure after a write rolls everything back", %{dir: dir} do
    {path, c} = new_container(dir)
    {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
    {:ok, before} = Amqhora.Testing.dump(c)
    :ok = Amqhora.close(c)
    # a chunk of "x" without its blob: storing "x" fails on its primary key
    # after the file and the blob are inserted
    hash = :crypto.hash(:sha256, "x") |> Base.encode16()
    sql!(path, ["PRAGMA foreign_keys = OFF", "INSERT INTO blob_chunks VALUES (X'#{hash}', 0, 1, X'78')"])
    {:ok, c} = Amqhora.open(path)
    assert {:error, %Amqhora.SQLiteError{}} = Amqhora.create_file(c, docs, "a.txt", content: "x")
    assert {:ok, ^before} = Amqhora.Testing.dump(c)
    assert {:ok, _} = Amqhora.create_file(c, docs, "a.txt")
    Amqhora.close(c)
  end

  test "an exception in the container's process changes nothing and keeps it open" do
    {:ok, c} = Amqhora.create(":memory:")
    assert_raise FunctionClauseError, fn -> Amqhora.set_writable(c, @root, :maybe) end
    assert {:ok, %{kind: :root}} = Amqhora.root(c)
    Amqhora.close(c)
  end

  test "the container closes when the process that opened it exits", %{dir: dir} do
    path = Path.join(dir, "c.amqhora")
    parent = self()

    owner =
      spawn(fn ->
        {:ok, c} = Amqhora.create(path)
        send(parent, {:container, c})
        receive do: (:stop -> :ok)
      end)

    c = receive do: ({:container, c} -> c)
    ref = Process.monitor(c.pid)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5000
    assert {:error, %Amqhora.ClosedError{}} = Amqhora.info(c)
    assert {:ok, c} = Amqhora.open(path)
    Amqhora.close(c)
  end

  test "stored text that is not UTF-8 is CORRUPT (R10)", %{dir: dir} do
    {path, c} = new_container(dir)
    {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
    :ok = Amqhora.close(c)
    sql!(path, "UPDATE nodes SET name = CAST(X'446FFF' AS TEXT) WHERE type = 'folder'")
    {:ok, c} = Amqhora.open(path)
    assert code(Amqhora.node(c, docs)) == :corrupt
    assert {:ok, [%Amqhora.Problem{kind: :invalid_text}]} = Amqhora.Maintenance.check(c)
    Amqhora.close(c)
  end

  test "damaged content reads as CORRUPT", %{dir: dir} do
    {path, c} = new_container(dir)
    {:ok, file} = Amqhora.create_file(c, @root, "a.txt", content: "hello")
    :ok = Amqhora.close(c)
    sql!(path, "UPDATE blob_chunks SET data = X'68656C6C6F21', size = 6")
    {:ok, c} = Amqhora.open(path)
    assert code(Amqhora.read(c, file)) == :corrupt
    assert {:ok, [%Amqhora.Problem{kind: :damaged_content}]} = Amqhora.Maintenance.check(c, content: true)
    Amqhora.close(c)
  end

  test "path_of a damaged chain deeper than 255 levels is CORRUPT", %{dir: dir} do
    {path, c} = new_container(dir)
    {:ok, a} = Amqhora.create_folder(c, @root, "a")
    {:ok, b} = Amqhora.create_folder(c, a, "b")
    :ok = Amqhora.close(c)
    # a cycle a -> b -> a that the root does not reach
    sql!(path, [
      "PRAGMA foreign_keys = OFF",
      "DROP TRIGGER nodes_parent_update",
      "UPDATE nodes SET parent_id = X'#{Base.encode16(b)}' WHERE id = X'#{Base.encode16(a)}'"
    ])

    # the schema is no longer the canonical one: restore the trigger from the schema
    trigger =
      Amqhora.Schema.sql()
      |> String.split("CREATE TRIGGER nodes_parent_update")
      |> Enum.at(1)
      |> String.split("END;")
      |> hd()

    sql!(path, "CREATE TRIGGER nodes_parent_update" <> trigger <> "END;")
    {:ok, c} = Amqhora.open(path)
    assert code(Amqhora.path_of(c, b)) == :corrupt
    Amqhora.close(c)
  end

  test "change_count wraps instead of overflowing", %{dir: dir} do
    {path, c} = new_container(dir)
    {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
    :ok = Amqhora.close(c)
    sql!(path, "UPDATE nodes SET change_count = 9223372036854775807 WHERE type = 'folder'")
    {:ok, c} = Amqhora.open(path)
    :ok = Amqhora.rename(c, docs, "Papers")
    assert {:ok, %{change_count: -9_223_372_036_854_775_808}} = Amqhora.node(c, docs)
    Amqhora.close(c)
  end

  test "operations that change nothing count nothing" do
    {:ok, c} = Amqhora.Testing.create(":memory:", clock: fn -> 1000 end)
    {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
    {:ok, file} = Amqhora.create_file(c, docs, "a.txt", content: "x")
    {:ok, before} = Amqhora.Testing.dump(c)
    :ok = Amqhora.rename(c, docs, "Docs")
    :ok = Amqhora.move(c, file, docs)
    :ok = Amqhora.move_as(c, file, docs, "a.txt")
    :ok = Amqhora.set_writable(c, file, true)
    :ok = Amqhora.set_deletable(c, file, true)
    :ok = Amqhora.set_keep_copies(c, file, 3)
    {:ok, node} = Amqhora.node(c, file)
    :ok = Amqhora.set_head(c, file, node.head)
    :ok = Amqhora.Properties.remove(c, "nothing")
    assert {:ok, ^before} = Amqhora.Testing.dump(c)
    Amqhora.close(c)
  end

  test "versions, reading empty content and a version of another file" do
    {:ok, c} = Amqhora.create(":memory:", chunk_size: 4)
    {:ok, a} = Amqhora.create_file(c, @root, "a")
    {:ok, b} = Amqhora.create_file(c, @root, "b", content: "")
    assert {:ok, ""} = Amqhora.read(c, a)
    assert {:ok, ""} = Amqhora.read(c, b)
    {:ok, v1} = Amqhora.write(c, a, "0123456789", media_type: "text/plain", comment: "first")
    {:ok, v2} = Amqhora.write(c, a, {:stream, ["01", "", "234"]})

    assert {:ok, [%{id: ^v1, version: "1", comment: "first"}, %{id: ^v2, version: "2", media_type: "text/plain"}]} =
             Amqhora.versions(c, a)

    assert {:ok, "0123456789"} = Amqhora.read_version(c, a, v1)
    assert code(Amqhora.read_version(c, b, v1)) == :not_found
    assert code(Amqhora.read(c, @root)) == :not_a_file
    Amqhora.close(c)
  end

  test "names and media types" do
    for good <- ["a", "a b", "ä", ".a", "..a", String.duplicate("x", 255)],
        do: assert(Amqhora.Validation.valid_name?(good))

    for bad <- ["", ".", "..", "a/b", "a\0b", "a\nb", "a\x7Fb", <<0xFF>>, String.duplicate("x", 256)],
        do: refute(Amqhora.Validation.valid_name?(bad))

    for good <- ["text/plain", "text/plain; charset=utf-8", "application/vnd.example+json", "a/b"],
        do: assert(Amqhora.Validation.valid_media_type?(good))

    for bad <- ["", "text", "/plain", "text/", "text/pl ain", "text/plain;\x01", "tëxt/plain"],
        do: refute(Amqhora.Validation.valid_media_type?(bad))
  end

  test "IDs: UUIDv7 in order, strict forms" do
    ids = for _ <- 1..1000, do: ID.uuid_v7(1_700_000_000_000, nil)
    assert Enum.all?(ids, &match?(<<_::48, 7::4, _::12, 2::2, _::62>>, &1))

    {ordered, last} =
      Enum.map_reduce(1..1000, nil, fn _, last -> ID.uuid_v7(1_700_000_000_000, last) |> then(&{&1, &1}) end)

    assert ordered == ordered |> Enum.sort() and length(Enum.uniq(ordered)) == 1000 and last != nil
    id = ID.parse!("0190f3a1-2b3c-7d4e-8f50-123456789abc")
    assert ID.to_string(id) == "0190f3a1-2b3c-7d4e-8f50-123456789abc"
    assert {:ok, ^id} = ID.parse("0190F3A12B3C7D4E8F50123456789ABC")
    assert :error = ID.parse("0190f3a1-2b3c-7d4e-8f50123456789abc")
    assert :error = ID.parse("{0190f3a1-2b3c-7d4e-8f50-123456789abc}")
  end

  test "error codes have the format's spelling" do
    assert Error.code_string(:name_taken) == "NAME_TAKEN"
    assert Error.from_string("NOT_A_CONTAINER") == :not_a_container
    assert length(Error.codes()) == 32
  end
end

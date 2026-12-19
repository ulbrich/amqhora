defmodule Amqhora.ExchangeTest do
  # What exchange.json cannot reach: files and folders on disk, clean
  # copies, failures that must leave nothing behind (ported from the Go
  # library's tests).
  use ExUnit.Case, async: true

  alias Amqhora.{Error, Exchange, ID}

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-exchange-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp code({:error, %Error{code: code}}), do: code
  defp code(other), do: other

  # a container with a/b.txt, a/c/, d.txt (empty) and e.txt with two versions
  defp sample(path \\ ":memory:") do
    {:ok, c} = Amqhora.create(path)
    {:ok, a} = Amqhora.create_folder(c, @root, "a")
    {:ok, _} = Amqhora.create_file(c, a, "b.txt", content: "bee")
    {:ok, _} = Amqhora.create_folder(c, a, "c")
    {:ok, _} = Amqhora.create_file(c, @root, "d.txt")
    {:ok, e} = Amqhora.create_file(c, @root, "e.txt", content: "one")
    {:ok, _} = Amqhora.write(c, e, String.duplicate("two ", 1000))
    c
  end

  defp tree(c, id \\ @root, prefix \\ "") do
    {:ok, children} = Amqhora.children(c, id)

    Enum.flat_map(children, fn n ->
      path = prefix <> n.name

      if n.kind == :file do
        {:ok, content} = Amqhora.read(c, n.id)
        [{path, content}]
      else
        [{path <> "/", nil} | tree(c, n.id, path <> "/")]
      end
    end)
  end

  for format <- [:zip, :sqlar, :folder] do
    test "export to #{format} and import back gives the same tree", %{dir: dir} do
      c = sample()
      path = Path.join(dir, "out.#{unquote(format)}")
      assert {:ok, 3} = Exchange.export_to(c, path, unquote(format))
      {:ok, d} = Amqhora.create(":memory:")
      assert {:ok, 3} = Exchange.import_from(d, path, unquote(format))
      assert tree(d) == tree(c)
    end
  end

  test "export to a path that exists fails and leaves it alone", %{dir: dir} do
    c = sample()

    for format <- [:zip, :sqlar, :folder] do
      path = Path.join(dir, "taken.#{format}")
      File.write!(path, "mine")
      assert {:error, %File.Error{reason: :eexist}} = Exchange.export_to(c, path, format)
      assert File.read!(path) == "mine"
    end
  end

  test "export from a file, from the trash, from nowhere", %{dir: dir} do
    c = sample()
    {:ok, a} = Amqhora.node_at(c, "a")
    {:ok, b} = Amqhora.node_at(c, "a/b.txt")
    assert code(Exchange.export_to(c, Path.join(dir, "x"), :zip, b.id)) == :not_a_folder
    :ok = Amqhora.Trash.delete(c, a.id)
    assert code(Exchange.export_to(c, Path.join(dir, "x"), :zip, a.id)) == :in_trash
    assert code(Exchange.export_to(c, Path.join(dir, "x"), :zip, ID.parse!(String.duplicate("7", 32)))) == :not_found
    assert File.ls!(dir) == []
  end

  test "a sealed name or content needs the key", %{dir: dir} do
    {:ok, c} = Amqhora.Testing.create(":memory:", argon2: {8, 1})
    {:ok, _} = Amqhora.Encryption.add_password(c, "pw", nil)
    {:ok, _} = Amqhora.create_file(c, @root, "secret", sealed_name: true, content: "x")
    :ok = Amqhora.Encryption.lock(c)
    assert code(Exchange.export_to(c, Path.join(dir, "x.zip"), :zip)) == :locked
    assert File.ls!(dir) == []
  end

  test "unportable names and names that differ only in case", %{dir: dir} do
    for {names, ok} <- [{["a:b"], false}, {["CON"], false}, {["Readme", "README"], false}, {["a", "b"], true}] do
      {:ok, c} = Amqhora.create(":memory:")
      for n <- names, do: {:ok, _} = Amqhora.create_file(c, @root, n)
      path = Path.join(dir, "out-#{System.unique_integer([:positive])}")

      case Exchange.export_to(c, path, :folder) do
        {:ok, _} -> assert ok
        {:error, %Amqhora.UnportableNameError{}} -> refute ok or File.exists?(path)
      end
    end

    assert Enum.sort(File.ls!(dir)) |> Enum.all?(&String.starts_with?(&1, "out-"))
  end

  test "portable names and their keys" do
    for n <- ["a\\b", "a:b", "a*", "a?", "a\"", "a<", "a>", "a|", "a.", "a ", "con", "PRN.txt", "Com1", "lpt¹.x"],
        do: refute(Exchange.portable_name?(n), n)

    for n <- ["a", "con1", "com", "comx", "lpt10", ".hidden", "CONSOLE"], do: assert(Exchange.portable_name?(n), n)
    assert Exchange.portable_name_key("İ") == "i"
    assert Exchange.portable_name_key("K") == "k"
    assert Exchange.portable_name_key("ÄΣ") == "äσ"
  end

  test "import of a folder that is missing or a file", %{dir: dir} do
    {:ok, c} = Amqhora.create(":memory:")
    assert {:error, %File.Error{reason: :enoent}} = Exchange.import_from(c, Path.join(dir, "none"), :folder)
    file = Path.join(dir, "file")
    File.write!(file, "x")
    assert {:error, %File.Error{reason: :enotdir}} = Exchange.import_from(c, file, :folder)
    assert {:error, %File.Error{}} = Exchange.import_from(c, dir, :zip)
    assert {:error, %File.Error{}} = Exchange.import_from(c, dir, :sqlar)
    assert {:error, %Amqhora.DamagedArchiveError{}} = Exchange.import_from(c, file, :sqlar)
  end

  test "a folder import skips symbolic links", %{dir: dir} do
    src = Path.join(dir, "src")
    File.mkdir_p!(Path.join(src, "sub"))
    File.write!(Path.join(src, "sub/f.txt"), "f")
    File.ln_s!("sub/f.txt", Path.join(src, "link"))
    File.ln_s!("sub", Path.join(src, "dirlink"))
    {:ok, c} = Amqhora.create(":memory:")
    assert {:ok, 1} = Exchange.import_from(c, src, :folder)
    assert tree(c) == [{"sub/", nil}, {"sub/f.txt", "f"}]
  end

  test "the media type function may call the container; an invalid media type fails", %{dir: dir} do
    c = sample()
    path = Path.join(dir, "x.zip")
    {:ok, 3} = Exchange.export_to(c, path, :zip)
    {:ok, d} = Amqhora.create(":memory:")
    of = fn p -> if match?({:ok, _}, Amqhora.node_at(d, p)), do: "text/old", else: "text/plain" end
    assert {:ok, 3} = Exchange.import_from(d, path, :zip, @root, media_type_of: of)
    {:ok, b} = Amqhora.node_at(d, "a/b.txt")
    {:ok, v} = Amqhora.version(d, b.head)
    assert v.media_type == "text/plain"

    assert code(Exchange.import_from(d, path, :zip, @root, media_type_of: fn _ -> "" end, update_existing: true)) ==
             :invalid_media_type
  end

  test "a read-only container refuses an import before it checks anything", %{dir: dir} do
    path = Path.join(dir, "c.amqhora")
    c = sample(path)
    :ok = Amqhora.close(c)
    {:ok, c} = Amqhora.open(path, read_only: true)

    assert {:error, %Amqhora.SQLiteError{} = e} =
             Exchange.import_from(c, Path.join(dir, "missing"), :zip, ID.parse!(String.duplicate("7", 32)))

    assert Amqhora.SQLiteError.read_only?(e)
    :ok = Amqhora.close(c)
  end

  test "a ZIP export sets the UTF-8 flag for names that are not ASCII and refuses long paths", %{dir: dir} do
    {:ok, c} = Amqhora.create(":memory:")
    {:ok, _} = Amqhora.create_file(c, @root, "Grüße", content: "hallo")
    path = Path.join(dir, "x.zip")
    {:ok, 1} = Exchange.export_to(c, path, :zip)
    zip = File.read!(path)
    [{at, _}] = :binary.matches(zip, <<0x02014B50::little-32>>)
    <<_::binary-size(^at), _::binary-8, flags::little-16, _::binary>> = zip
    assert Bitwise.band(flags, 0x800) != 0

    # no container holds a path that long (255 levels of 255 bytes), so the writer itself
    long = %{id: @root, path: String.duplicate("n", 65_536), modified: 0, size: 0, content: fn -> "" end}

    assert_raise Amqhora.TooLargeForZipError, fn -> Amqhora.Zip.write!(Path.join(dir, "long.zip"), [long]) end
    refute File.exists?(Path.join(dir, "long.zip"))
  end

  test "a clean copy leaves out the trash, old versions, tombstones and derived tables", %{dir: dir} do
    path = Path.join(dir, "c.amqhora")
    c = sample(path)
    {:ok, gone} = Amqhora.create_file(c, @root, "gone", content: "x")
    :ok = Amqhora.Trash.delete(c, gone)
    {:ok, purged} = Amqhora.create_file(c, @root, "purged")
    :ok = Amqhora.Trash.delete(c, purged)
    :ok = Amqhora.Trash.purge(c, purged)
    {:ok, _} = Amqhora.Search.query(c, "bee", 10)
    {:ok, before} = Amqhora.info(c)

    copy = Path.join(dir, "copy.amqhora")
    assert :ok = Amqhora.Maintenance.clean_copy(c, copy)
    assert {:error, %File.Error{reason: :eexist}} = Amqhora.Maintenance.clean_copy(c, copy)
    {:ok, d} = Amqhora.open(copy)
    {:ok, info} = Amqhora.info(d)
    assert info.container_id != before.container_id
    assert tree(d) == tree(c)
    {:ok, e} = Amqhora.node_at(d, "e.txt")
    assert {:ok, [_]} = Amqhora.versions(d, e.id)
    assert {:ok, []} = Amqhora.all_children(d, @root) |> then(fn {:ok, l} -> {:ok, Enum.filter(l, & &1.deleted_at)} end)
    {:ok, dump} = Amqhora.Testing.dump(d)
    assert dump["tombstones"] == []
    :ok = Amqhora.close(d)

    {:ok, conn} = Exqlite.Sqlite3.open(copy)
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "SELECT count(*) FROM sqlite_schema WHERE name LIKE 'cache%'")
    assert {:row, [0]} = Exqlite.Sqlite3.step(conn, stmt)
    Exqlite.Sqlite3.release(conn, stmt)
    Exqlite.Sqlite3.close(conn)

    with_history = Path.join(dir, "history.amqhora")
    :ok = Amqhora.Maintenance.clean_copy(c, with_history, history: true)
    {:ok, h} = Amqhora.open(with_history)
    {:ok, e} = Amqhora.node_at(h, "e.txt")
    assert {:ok, [_, _]} = Amqhora.versions(h, e.id)
    :ok = Amqhora.close(h)
    assert Enum.sort(File.ls!(dir)) == ["c.amqhora", "copy.amqhora", "history.amqhora"]
  end
end

defmodule Amqhora.ExchangeExtraTest do
  # Exchange beyond the conformance tests and exchange_test.exs, ported from
  # the TypeScript, Go and Rust tests: round trips in small chunks, file
  # times, export targets that exist, damaged content, ZIP files and SQLite
  # Archives built byte by byte (bombs, ZIP64, layouts, names, crafted
  # tables), files and folders swapped after a folder import listed them,
  # updates of sealed files, and clean copies.
  # Runs on its own, after the other modules: its tests do thousands of
  # SQLite calls each, and exqlite runs every call on a dirty scheduler, so
  # beside the other modules on a busy machine they starved past ExUnit's
  # 60 seconds.
  use ExUnit.Case, async: false

  import Bitwise

  alias Amqhora.{DamagedArchiveError, Encryption, Error, Exchange, ID, Maintenance, Testing, Zip}

  @root ID.root()
  @local 0x04034B50
  @central 0x02014B50
  @end_record 0x06054B50
  @sqlar_table "CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)"
  @formats [:folder, :zip, :sqlar]

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-exchange-extra-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # --- helpers ---

  defp code({:error, %Error{code: code}}), do: code
  defp code(other), do: other

  defp new_container(opts \\ []) do
    {:ok, c} = Testing.create(":memory:", Keyword.merge([chunk_size: 4, argon2: {8, 1}], opts))
    c
  end

  defp unique(dir, name), do: Path.join(dir, "#{System.unique_integer([:positive])}-#{name}")

  defp new_folder(dir) do
    path = unique(dir, "dir")
    File.mkdir!(path)
    path
  end

  # a folder of the file system holding the files, by "/"-separated path
  defp folder_of(dir, files) do
    root = unique(dir, "src")
    File.mkdir!(root)

    for {path, content} <- files do
      full = Path.join(root, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end

    root
  end

  # content that deflates well but not to nothing
  defp sample(size), do: for(i <- 0..(size - 1)//1, into: <<>>, do: <<i * 7 + (i >>> 5) &&& 0xFF>>)

  defp dump!(c) do
    {:ok, d} = Testing.dump(c)
    d
  end

  defp names(c, folder \\ @root) do
    {:ok, children} = Amqhora.children(c, folder)
    Enum.map(children, & &1.name)
  end

  defp read_at(c, path) do
    {:ok, n} = Amqhora.node_at(c, path)
    {:ok, content} = Amqhora.read(c, n.id)
    content
  end

  defp head(c, path) do
    {:ok, n} = Amqhora.node_at(c, path)
    {:ok, v} = Amqhora.version(c, n.head)
    v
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

  defp sql_on!(c, sql) do
    Amqhora.Container.run!(c, fn st -> Amqhora.DB.all!(st.conn, sql, []) end)
  end

  # runs statements, each SQL or {SQL, values}, on a plain connection to path
  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements) do
        {sql, values} = if is_tuple(s), do: s, else: {s, []}
        {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, sql)
        :ok = Exqlite.Sqlite3.bind(stmt, values)
        :done = Exqlite.Sqlite3.step(conn, stmt)
        :ok = Exqlite.Sqlite3.release(conn, stmt)
      end
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp sqlar_of(dir, statements) do
    path = unique(dir, "a.sqlar")
    sql!(path, statements)
    path
  end

  defp raw_deflate(data) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
    out = IO.iodata_to_binary(:zlib.deflate(z, data, :finish))
    :zlib.deflateEnd(z)
    :zlib.close(z)
    out
  end

  # One entry of raw_zip: name, data, deflate: true, stored: bytes in place
  # of the data, flags, and extra fields that may differ between the local
  # header and the directory record.
  defp entry(name, data \\ "", opts \\ []), do: Map.merge(%{name: name, data: data}, Map.new(opts))

  # a ZIP file of the entries, byte by byte
  defp raw_zip(entries) do
    {locals, centrals, offset} =
      Enum.reduce(entries, {[], [], 0}, fn e, {locals, centrals, offset} ->
        data = e.data
        deflate = Map.get(e, :deflate, false)
        stored = Map.get(e, :stored) || if(deflate, do: raw_deflate(data), else: data)
        method = if deflate, do: 8, else: 0
        flags = Map.get(e, :flags, 0)
        local_extra = Map.get(e, :local_extra, "")
        central_extra = Map.get(e, :central_extra, "")
        crc = :erlang.crc32(data)
        sizes = <<crc::little-32, byte_size(stored)::little-32, byte_size(data)::little-32>>
        common = <<flags::little-16, method::little-16, 0::16, 0x21::little-16>>

        local =
          <<@local::little-32, 20::little-16>> <>
            common <>
            sizes <>
            <<byte_size(e.name)::little-16, byte_size(local_extra)::little-16>> <> e.name <> local_extra <> stored

        central =
          <<@central::little-32, 20::little-16, 20::little-16>> <>
            common <>
            sizes <>
            <<byte_size(e.name)::little-16, byte_size(central_extra)::little-16, 0::16, 0::16, 0::16, 0::32,
              offset::little-32>> <> e.name <> central_extra

        {[local | locals], [central | centrals], offset + byte_size(local)}
      end)

    directory = centrals |> Enum.reverse() |> IO.iodata_to_binary()
    count = length(entries)

    IO.iodata_to_binary([
      Enum.reverse(locals),
      directory,
      <<@end_record::little-32, 0::16, 0::16, count::little-16, count::little-16, byte_size(directory)::little-32,
        offset::little-32, 0::16>>
    ])
  end

  defp put32(bin, at, x) do
    <<before::binary-size(^at), _::32, rest::binary>> = bin
    <<before::binary, x::little-32, rest::binary>>
  end

  defp get32(bin, at) do
    <<_::binary-size(^at), x::little-32, _::binary>> = bin
    x
  end

  defp get16(bin, at) do
    <<_::binary-size(^at), x::little-16, _::binary>> = bin
    x
  end

  defp records(zip), do: zip |> :binary.matches(<<@central::little-32>>) |> Enum.map(&elem(&1, 0))
  defp locals(zip), do: zip |> :binary.matches(<<@local::little-32>>) |> Enum.map(&elem(&1, 0))

  defp write_zip(dir, zip) do
    path = unique(dir, "a.zip")
    File.write!(path, zip)
    path
  end

  defp damaged?({:error, %DamagedArchiveError{}}), do: true
  defp damaged?(_), do: false

  # --- export and import ---

  for format <- [:zip, :sqlar, :folder] do
    test "content larger than a chunk goes through #{format} and back", %{dir: dir} do
      {:ok, c} = Amqhora.create(":memory:", chunk_size: 16)
      {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
      {:ok, _} = Amqhora.create_file(c, docs, "big.bin", content: sample(1000))
      {:ok, _} = Amqhora.create_file(c, docs, "empty.txt")
      {:ok, _} = Amqhora.create_folder(c, docs, "Sub")
      path = unique(dir, "export")
      assert {:ok, 2} = Exchange.export_to(c, path, unquote(format))
      {:ok, back} = Amqhora.create_folder(c, @root, "Back")
      assert {:ok, 2} = Exchange.import_from(c, path, unquote(format), back)
      assert read_at(c, "Back/Docs/big.bin") == sample(1000)
      assert read_at(c, "Back/Docs/empty.txt") == ""
      assert {:ok, %{kind: :folder}} = Amqhora.node_at(c, "Back/Docs/Sub")
    end
  end

  test "export times: whole seconds for a file of a folder and in an SQLite Archive, MS-DOS and Unix time in ZIP",
       %{dir: dir} do
    # 2024-05-06 07:08:10 UTC
    ms = 1_714_979_290_000
    path = unique(dir, "c.amqhora")
    {:ok, c} = Testing.create(path, clock: fn -> ms end)
    {:ok, d} = Amqhora.create_folder(c, @root, "Dokumente")
    {:ok, _} = Amqhora.create_file(c, d, "plain.txt", content: <<1>>)
    {:ok, _} = Amqhora.create_file(c, d, "Grüße.txt")
    {:ok, _} = Amqhora.create_file(c, @root, "f", content: "x")
    out = unique(dir, "out")
    {:ok, _} = Exchange.export_to(c, out, :folder)
    assert File.stat!(Path.join(out, "f"), time: :posix).mtime == div(ms, 1000)

    sqlar = unique(dir, "out.sqlar")
    {:ok, _} = Exchange.export_to(c, sqlar, :sqlar)
    {:ok, conn} = Exqlite.Sqlite3.open(sqlar, mode: [:readonly])
    {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "SELECT mode, mtime, sz, data FROM sqlar WHERE name = 'f'")
    assert {:row, [0o100644, 1_714_979_290, 1, "x"]} = Exqlite.Sqlite3.step(conn, stmt)
    Exqlite.Sqlite3.release(conn, stmt)
    Exqlite.Sqlite3.close(conn)

    zip_path = unique(dir, "out.zip")
    {:ok, _} = Exchange.export_to(c, zip_path, :zip, d)
    :ok = Amqhora.close(c)
    zip = File.read!(zip_path)

    found =
      for at <- records(zip) do
        name = binary_part(zip, at + 46, get16(zip, at + 28))
        {name, at}
      end

    assert Enum.map(found, fn {name, at} -> {name, get16(zip, at + 8)} end) ==
             [{"Grüße.txt", 0x800}, {"plain.txt", 0}]

    for {name, at} <- found do
      assert get16(zip, at + 4) == 0x031E, "#{name}: made by Unix, ZIP 3.0"
      assert get16(zip, at + 6) == 20, "#{name}: needed to extract"
      assert get16(zip, at + 12) == (7 <<< 11 ||| 8 <<< 5 ||| 5), "#{name}: MS-DOS time"
      assert get16(zip, at + 14) == (44 <<< 9 ||| 5 <<< 5 ||| 6), "#{name}: MS-DOS date"
      assert get32(zip, at + 38) == 0x81A40000, "#{name}: -rw-r--r--"
      extra = at + 46 + get16(zip, at + 28)
      assert get16(zip, extra) == 0x5455
      assert get32(zip, extra + 5) == div(ms, 1000)
      assert get16(zip, get32(zip, at + 42) + 4) == 20, "#{name}: local header, needed to extract"
    end
  end

  # The reads of the entries go to the container's process in one message,
  # which copies every closure's terms in full: a read that held the whole
  # directory made it grow with the square of the entries, about 3 GB here.
  test "a ZIP with thousands of entries imports without a heap that grows with their square", %{dir: dir} do
    n = 3000
    path = Path.join(dir, "many.zip")
    entries = for i <- 1..n, do: {String.to_charlist("d/f-#{i}"), "x"}
    {:ok, _} = :zip.create(String.to_charlist(path), entries)
    c = new_container()
    # any heap of 80 MB or more, after a garbage collection
    :erlang.system_monitor(self(), [{:large_heap, 10_000_000}])

    try do
      assert {:ok, ^n} = Exchange.import_from(c, path, :zip)
    after
      :erlang.system_monitor(:undefined)
    end

    refute_received {:monitor, _, :large_heap, _}
  end

  test "a ZIP folder entry is drwxr-xr-x with the MS-DOS directory bit", %{dir: dir} do
    c = new_container()
    {:ok, _} = Amqhora.create_folder(c, @root, "sub")
    path = unique(dir, "out.zip")
    {:ok, 0} = Exchange.export_to(c, path, :zip)
    zip = File.read!(path)
    [at] = records(zip)
    assert binary_part(zip, at + 46, 4) == "sub/"
    assert get32(zip, at + 38) == 0x41ED0010
  end

  # SPECIFICATION 2.13 asks for the millisecond where the file system holds
  # it; Erlang sets whole seconds only, and none before 1902 (it takes
  # -2,147,483,648 s as 1902-01-01), so this holds the export to the seconds.
  test "any time becomes a file time in whole seconds, also before 1970, and times beyond the file system's do not fail",
       %{dir: dir} do
    for ms <- [0, 1, -1, -1877, 999, 1_700_000_000_123, 4_102_444_800_123, -2_000_000_000_001] do
      c = new_container(clock: fn -> ms end)
      {:ok, _} = Amqhora.create_file(c, @root, "f", content: "x")
      out = unique(dir, "out")
      {:ok, 1} = Exchange.export_to(c, out, :folder)
      assert File.stat!(Path.join(out, "f"), time: :posix).mtime == Integer.floor_div(ms, 1000), "#{ms}"
    end

    for ms <- [8_640_000_000_000_000, -8_640_000_000_000_000, -2_147_483_648_000] do
      c = new_container(clock: fn -> ms end)
      {:ok, _} = Amqhora.create_file(c, @root, "f", content: "x")
      assert {:ok, 1} = Exchange.export_to(c, unique(dir, "out"), :folder)
    end
  end

  test "an export of a sealed file that cannot be read leaves nothing behind, in every format", %{dir: dir} do
    c = new_container()
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, _} = Amqhora.create_file(c, @root, "a", content: "secret", sealing: :sealed)
    :ok = Encryption.lock(c)
    out = new_folder(dir)

    for format <- @formats do
      assert code(Exchange.export_to(c, Path.join(out, "x.#{format}"), format)) == :locked
    end

    assert File.ls!(out) == []
  end

  test "a folder import skips links, also one to outside, and reads files by the bytes of their names",
       %{dir: dir} do
    c = new_container()
    path = folder_of(dir, %{"b.txt" => "b", "a.txt" => "a"})
    File.ln_s!("a.txt", Path.join(path, "link"))
    File.ln_s!("/", Path.join(path, "outside"))
    assert {:ok, 2} = Exchange.import_from(c, path, :folder)
    assert names(c) == ["a.txt", "b.txt"]
  end

  test "a name that is not UTF-8 fails with INVALID_NAME at its entry, after the target's checks", %{dir: dir} do
    c = new_container()
    {:ok, file} = Amqhora.create_file(c, @root, "zz")
    missing = ID.parse!("7f000000000000000000000000000009")
    before = dump!(c)
    row = fn name, data -> "INSERT INTO sqlar VALUES (#{name}, 33188, 0, 1, x'#{Base.encode16(data)}')" end
    # in the order of names: "A\xff", "zz" (taken), "\xff/inner"
    bad =
      sqlar_of(dir, [
        @sqlar_table,
        row.("CAST(x'41ff' AS TEXT)", "a"),
        row.("'zz'", "z"),
        row.("CAST(x'ff2f696e6e6572' AS TEXT)", "b")
      ])

    assert code(Exchange.import_from(c, bad, :sqlar, missing)) == :not_found
    assert code(Exchange.import_from(c, bad, :sqlar, file)) == :not_a_folder
    assert code(Exchange.import_from(c, bad, :sqlar)) == :invalid_name
    # without the first entry, the taken name comes first
    later = sqlar_of(dir, [@sqlar_table, row.("'zz'", "z"), row.("CAST(x'ff2f696e6e6572' AS TEXT)", "b")])
    assert code(Exchange.import_from(c, later, :sqlar)) == :name_taken
    # a folder that is not UTF-8, below valid entries
    only =
      sqlar_of(dir, [
        @sqlar_table,
        "INSERT INTO sqlar VALUES ('a', 16877, 0, 0, NULL)",
        "INSERT INTO sqlar VALUES (CAST(x'612fff' AS TEXT), 16877, 0, 0, NULL)",
        row.("CAST(x'612fff2f66' AS TEXT)", "b")
      ])

    assert code(Exchange.import_from(c, only, :sqlar)) == :invalid_name

    # a folder holding a file whose name is not UTF-8, where the file system
    # allows one: macOS (APFS) refuses such a name with EILSEQ, so there no
    # folder can hold it and the case cannot arise
    src = new_folder(dir)

    case File.write(src <> "/" <> <<0x61, 0xFF>>, "x") do
      :ok ->
        assert code(Exchange.import_from(c, src, :folder, missing)) == :not_found
        assert code(Exchange.import_from(c, src, :folder, file)) == :not_a_folder
        assert code(Exchange.import_from(c, src, :folder)) == :invalid_name

      {:error, :eilseq} ->
        :ok
    end

    assert dump!(c) == before
  end

  test "an archive that cannot be read fails with the same file error in both formats; other files are damaged",
       %{dir: dir} do
    c = new_container()
    folder = new_folder(dir)
    locked = sqlar_of(dir, [@sqlar_table])
    File.chmod!(locked, 0)
    # the superuser reads it anyway
    unreadable =
      [{unique(dir, "missing"), :enoent}, {folder, :eisdir}] ++
        if match?({:error, _}, File.read(locked)), do: [{locked, :eacces}], else: []

    for {path, reason} <- unreadable, format <- [:zip, :sqlar] do
      assert {:error, %File.Error{reason: ^reason}} = Exchange.import_from(c, path, format), "#{format} #{path}"
    end

    text = unique(dir, "text")
    File.write!(text, String.duplicate("neither a ZIP file nor an SQLite database, but long enough ", 20))

    for format <- [:zip, :sqlar] do
      assert damaged?(Exchange.import_from(c, text, format)), "#{format}"
    end

    assert names(c) == []
  end

  # --- inflating ---

  test "inflating gives what was deflated, raw and in the zlib format" do
    data = sample(200_000)
    assert Zip.inflate!(raw_deflate(data), byte_size(data), -15) == data
    assert Zip.inflate!(:zlib.compress(data), byte_size(data), 15) == data
  end

  # less than declared is refused by the callers, which compare the length (below)
  test "inflating refuses data after the end, data cut off, a wrong checksum and more than declared" do
    data = sample(200_000)
    raw = raw_deflate(data)
    size = byte_size(data)
    assert_raise DamagedArchiveError, fn -> Zip.inflate!(raw <> <<0>>, size, -15) end
    assert_raise DamagedArchiveError, fn -> Zip.inflate!(binary_part(raw, 0, byte_size(raw) - 3), size, -15) end
    assert_raise DamagedArchiveError, fn -> Zip.inflate!(raw, size - 1, -15) end
    z = :zlib.compress(data)
    n = byte_size(z) - 1
    <<head::binary-size(^n), last>> = z
    assert_raise DamagedArchiveError, fn -> Zip.inflate!(head <> <<bxor(last, 1)>>, size, 15) end
  end

  test "a deflate stream cut before its end or followed by more data is a damaged archive", %{dir: dir} do
    c = new_container()
    data = String.duplicate("hello, hello, hello\n", 40)
    deflated = raw_deflate(data)
    cut = binary_part(deflated, 0, byte_size(deflated) - 1)
    zip = fn stored -> write_zip(dir, raw_zip([entry("a", data, deflate: true, stored: stored)])) end
    whole = new_container()
    assert {:ok, 1} = Exchange.import_from(whole, zip.(deflated), :zip)

    for {what, stored} <- [{"cut", cut}, {"junk", deflated <> "junk"}] do
      assert damaged?(Exchange.import_from(c, zip.(stored), :zip)), what
    end

    packed = :zlib.compress(data)
    n = byte_size(packed) - 1
    <<head::binary-size(^n), last>> = packed

    for {what, blob, size} <- [
          {"cut", head, byte_size(data)},
          {"junk", packed <> "junk", byte_size(data)},
          {"checksum", head <> <<bxor(last, 1)>>, byte_size(data)},
          {"less than declared", packed, byte_size(data) + 1}
        ] do
      path = sqlar_of(dir, [@sqlar_table, {"INSERT INTO sqlar VALUES ('a', 33188, 0, ?, ?)", [size, {:blob, blob}]}])
      assert damaged?(Exchange.import_from(c, path, :sqlar)), what
    end

    less = raw_zip([entry("a", data, deflate: true)])
    [r] = records(less)
    [l] = locals(less)
    less = less |> put32(r + 24, byte_size(data) + 1) |> put32(l + 22, byte_size(data) + 1)
    assert damaged?(Exchange.import_from(c, write_zip(dir, less), :zip)), "ZIP: less than declared"

    assert names(c) == []
  end

  # --- clean copies ---

  test "a clean copy keeps protections, leaves out container signatures and holds no deleted content",
       %{dir: dir} do
    {:ok, c} = Amqhora.create(Path.join(dir, "c.amqhora"), chunk_size: 4)
    {:ok, f} = Amqhora.create_file(c, @root, "a.bin", content: "OLD1OLD1")
    {:ok, v} = Amqhora.write(c, f, "second")
    :ok = Amqhora.set_deletable(c, f, false)
    {:ok, gone} = Amqhora.create_file(c, @root, "gone", content: "GONEGONE")
    :ok = Amqhora.Trash.delete(c, gone)
    :ok = Amqhora.set_deletable(c, gone, false)
    key = :crypto.strong_rand_bytes(32)
    {:ok, by_version} = Amqhora.Signatures.sign_version(c, f, v, key)
    {:ok, _} = Amqhora.Signatures.sign_container(c, key)
    clean = Path.join(dir, "clean.amqhora")
    :ok = Maintenance.clean_copy(c, clean)
    {:ok, k} = Amqhora.open(clean)
    assert {:ok, %{is_deletable: false}} = Amqhora.node(k, f)
    assert {:ok, [%{parent: nil}]} = Amqhora.versions(k, f)
    assert {:error, %Error{code: :not_found}} = Amqhora.node(k, gone)
    assert {:ok, [%{id: ^by_version}]} = Amqhora.Signatures.all(k)
    assert {:ok, []} = Maintenance.check(k, content: true)
    :ok = Amqhora.close(k)
    refute File.read!(clean) =~ "GONE"
    refute File.read!(clean) =~ "OLD1"
    assert Enum.sort(File.ls!(dir)) == ["c.amqhora", "clean.amqhora"]
  end

  test "a clean copy that fails leaves nothing behind, and a path that exists takes no ID", %{dir: dir} do
    # count of IDs taken, and whether the source fails
    state = :atomics.new(2, [])
    source = Testing.uuid_v7_source(fn -> System.os_time(:millisecond) end)

    ids = fn ->
      if :atomics.get(state, 2) == 1, do: raise("no IDs today")
      :atomics.add(state, 1, 1)
      source.()
    end

    {:ok, c} = Testing.create(Path.join(dir, "c.amqhora"), ids: ids)
    {:ok, _} = Amqhora.create_file(c, @root, "a", content: "a")
    taken = Path.join(dir, "taken")
    File.write!(taken, "mine")
    before = :atomics.get(state, 1)
    assert {:error, %File.Error{reason: :eexist}} = Maintenance.clean_copy(c, taken)
    assert :atomics.get(state, 1) == before, "a failed check took an ID"
    # fails halfway: the new container ID is taken after the copy is written
    :atomics.put(state, 2, 1)
    assert_raise RuntimeError, ~r/no IDs today/, fn -> Maintenance.clean_copy(c, Path.join(dir, "copy.amqhora")) end
    :atomics.put(state, 2, 0)
    assert Enum.sort(File.ls!(dir)) == ["c.amqhora", "taken"]
    :ok = Maintenance.clean_copy(c, Path.join(dir, "copy.amqhora"))
    assert Enum.sort(File.ls!(dir)) == ["c.amqhora", "copy.amqhora", "taken"]
    {:ok, copy} = Amqhora.open(Path.join(dir, "copy.amqhora"))
    assert {:ok, []} = Maintenance.check(copy, content: true)
    :ok = Amqhora.close(copy)
    assert File.read!(taken) == "mine"
    :ok = Amqhora.close(c)
  end

  # --- export targets ---

  test "export targets that exist fail with eexist, below a file with enotdir, and stay as they were",
       %{dir: dir} do
    c = new_container()
    {:ok, _} = Amqhora.create_file(c, @root, "a", content: "a")
    d = new_folder(dir)
    out = Path.join(d, "out")
    File.mkdir!(out)
    File.write!(Path.join(out, "keep.txt"), "mine")
    taken = Path.join(d, "taken.zip")
    File.write!(taken, "mine")

    for format <- @formats do
      for target <- [out, taken] do
        assert {:error, %File.Error{reason: :eexist}} = Exchange.export_to(c, target, format)
      end

      assert {:error, %File.Error{reason: :enotdir}} = Exchange.export_to(c, Path.join(taken, "x"), format)
      assert File.read!(Path.join(out, "keep.txt")) == "mine"
      assert File.read!(taken) == "mine"
    end

    assert Enum.sort(File.ls!(d)) == ["out", "taken.zip"]
  end

  test "a folder export gets the usual permissions, and nothing temporary stays", %{dir: dir} do
    c = new_container()
    {:ok, _} = Amqhora.create_folder(c, @root, "sub")
    d = new_folder(dir)
    {:ok, 0} = Exchange.export_to(c, Path.join(d, "out"), :folder)
    File.mkdir!(Path.join(d, "usual"))
    mode = fn p -> File.stat!(Path.join(d, p)).mode &&& 0o7777 end
    for p <- ["out", "out/sub"], do: assert(mode.(p) == mode.("usual"), p)
    assert Enum.sort(File.ls!(d)) == ["out", "usual"]
  end

  test "a folder export refuses unportable names and names that differ only in case, leaving nothing; archives keep them",
       %{dir: dir} do
    cases =
      Enum.map(~w(a:b a\\b what? star* q" < > pipe| dot. CON nul.txt), &[&1]) ++
        [["space "], ["Read.me", "read.ME"], ["İ", "i"], ["ẞ", "ß"]]

    for names <- cases do
      c = new_container()
      {:ok, docs} = Amqhora.create_folder(c, @root, "Docs")
      for name <- names, do: {:ok, _} = Amqhora.create_file(c, docs, name, content: name)
      d = new_folder(dir)

      assert {:error, %Amqhora.UnportableNameError{}} = Exchange.export_to(c, Path.join(d, "out"), :folder),
             inspect(names)

      assert File.ls!(d) == [], "#{inspect(names)}: left behind"
      assert {:ok, _} = Exchange.export_to(c, Path.join(d, "out.zip"), :zip)
      assert {:ok, _} = Exchange.export_to(c, Path.join(d, "out.sqlar"), :sqlar)
    end
  end

  test "an export of content that turns out damaged is CORRUPT and leaves nothing, in every format", %{dir: dir} do
    c = new_container()
    {:ok, _} = Amqhora.create_file(c, @root, "a", content: String.duplicate("abcd", 100))
    sql_on!(c, "UPDATE blob_chunks SET data = CAST('abce' AS BLOB) WHERE seq = 99")
    d = new_folder(dir)

    for format <- @formats do
      assert code(Exchange.export_to(c, Path.join(d, "out.#{format}"), format)) == :corrupt, "#{format}"
    end

    assert File.ls!(d) == []
  end

  # --- portable names ---

  test "portable names leave out what Windows refuses or reserves" do
    want = %{
      "a.txt" => true,
      "Read me" => true,
      "über" => true,
      ".hidden" => true,
      "a:b" => false,
      "a\\b" => false,
      "what?" => false,
      "star*" => false,
      "q\"" => false,
      "<" => false,
      ">" => false,
      "pipe|" => false,
      "dot." => false,
      "space " => false,
      "CON" => false,
      "nul.txt" => false,
      "Com1" => false,
      "lpt¹.x" => false,
      "aux." => false,
      "con.a\nb" => false,
      "COM" => true,
      "com10" => true,
      "console" => true,
      "x.con" => true,
      "com" => true,
      "lpt0" => false,
      "lpt¹²" => true
    }

    for {name, portable} <- want, do: assert(Exchange.portable_name?(name) == portable, inspect(name))
  end

  test "portable names compare by the simple lowercase mapping of each character" do
    want = %{
      "ABC" => "abc",
      "İ" => "i",
      "ΟΔΟΣ" => "οδοσ",
      "ς" => "ς",
      "ẞ" => "ß",
      "Read.ME" => "read.me"
    }

    for {name, key} <- want, do: assert(Exchange.portable_name_key(name) == key, inspect(name))
    assert Exchange.portable_name_key("ß") != Exchange.portable_name_key("ss")
  end

  # --- ZIP export ---

  test "MS-DOS times are in UTC from 1980 to 2107" do
    assert Zip.dos_time(1_714_979_290_000) == {44 <<< 9 ||| 5 <<< 5 ||| 6, 7 <<< 11 ||| 8 <<< 5 ||| 5}
    first = {1 <<< 5 ||| 1, 0}
    assert Zip.dos_time(0) == first
    assert Zip.dos_time(-1) == first
    assert Zip.dos_time(-8_640_000_000_000_000) == first
    # 2107-12-31 23:59:58 is the last time MS-DOS holds
    last = {127 <<< 9 ||| 12 <<< 5 ||| 31, 23 <<< 11 ||| 59 <<< 5 ||| 29}
    assert Zip.dos_time(4_354_819_198_000) == last
    assert Zip.dos_time(4_354_819_200_000) == last
    assert Zip.dos_time(8_640_000_000_000_000) == last
  end

  test "a ZIP export stores what deflating does not make smaller and deflates the rest", %{dir: dir} do
    noise = :crypto.strong_rand_bytes(3000)
    text = String.duplicate("the quick brown fox jumps over the lazy dog\n", 200)

    item = fn path, content ->
      %{id: @root, path: path, modified: 0, size: byte_size(content), content: fn -> content end}
    end

    path = unique(dir, "x.zip")
    :ok = Zip.write!(path, [item.("noise", noise), item.("one", "x"), item.("two", "ab"), item.("text", text)])
    zip = File.read!(path)
    assert Enum.map(records(zip), &get16(zip, &1 + 10)) == [0, 0, 0, 8]
    z = Zip.open!(path)

    try do
      :ok = Zip.check!(z)
      assert Enum.map(z.entries, &Zip.read!(z, &1)) == [noise, "x", "ab", text]
    after
      Zip.close(z)
    end
  end

  test "a ZIP export fails before writing anything when it would need ZIP64", %{dir: dir} do
    item = fn path, size, file? ->
      %{id: @root, path: path, modified: 0, size: size, content: if(file?, do: fn -> "" end)}
    end

    many = for k <- 1..0xFFFF, do: item.(Integer.to_string(k), 0, false)

    for {what, items} <- [
          {"65,535 entries", many},
          {"an entry of 4 GiB", [item.("a", 0xFFFFFFFF, true)]},
          # a folder's name gets a "/"
          {"a long folder name", [item.(String.duplicate("a", 0xFFFF), 0, false)]},
          {"a long file name", [item.(String.duplicate("a", 0x10000), 0, true)]}
        ] do
      path = unique(dir, "big.zip")
      assert_raise Amqhora.TooLargeForZipError, fn -> Zip.write!(path, items) end
      refute File.exists?(path), "#{what}: the file was written"
    end

    path = unique(dir, "longest.zip")
    :ok = Zip.write!(path, [item.(String.duplicate("a", 0xFFFF), 0, true)])
    z = Zip.open!(path)
    assert [%{name: name}] = z.entries
    assert byte_size(name) == 0xFFFF
    Zip.close(z)
  end

  test "content that is not as long as declared fails a ZIP export and leaves nothing", %{dir: dir} do
    for declared <- [2, 4] do
      path = unique(dir, "short.zip")
      item = %{id: @root, path: "f", modified: 0, size: declared, content: fn -> "abc" end}
      assert_raise RuntimeError, fn -> Zip.write!(path, [item]) end
      refute File.exists?(path)
    end
  end

  # --- ZIP import ---

  # count empty stored entries named "a", and between the directory and the end record
  defp many_entries(count, between) do
    local =
      <<@local::little-32, 20::little-16, 0::16, 0::16, 0::16, 0x21::little-16, 0::32, 0::32, 0::32, 1::little-16,
        0::16, "a">>

    directory =
      for i <- 0..(count - 1) do
        <<@central::little-32, 0x0314::little-16, 20::little-16, 0::16, 0::16, 0::16, 0x21::little-16, 0::32, 0::32,
          0::32, 1::little-16, 0::16, 0::16, 0::16, 0::16, 0o100644 <<< 16::little-32, i * 31::little-32, "a">>
      end
      |> IO.iodata_to_binary()

    IO.iodata_to_binary([
      List.duplicate(local, count),
      directory,
      between,
      <<@end_record::little-32, 0::16, 0::16, count::little-16, count::little-16, byte_size(directory)::little-32,
        count * 31::little-32, 0::16>>
    ])
  end

  test "an end record of 65,535 entries counts that many; ZIP64 records before it are damaged", %{dir: dir} do
    path = unique(dir, "many.zip")
    File.write!(path, many_entries(0xFFFF, ""))
    z = Zip.open!(path)
    assert length(z.entries) == 0xFFFF
    assert :ok = Zip.check!(z)
    Zip.close(z)
    zip64 = <<0x06064B50::little-32, 0::size(52)-unit(8), 0x07064B50::little-32, 0::size(16)-unit(8)>>
    File.write!(path, many_entries(0xFFFF, zip64))
    assert_raise DamagedArchiveError, fn -> Zip.open!(path) end
  end

  test "a ZIP64 extra field is refused in the directory and in a local header; other fields are ignored",
       %{dir: dir} do
    zip64 = <<1::little-16, 16::little-16, 1::little-64, 1::little-64>>
    other = <<0x75, 0x78, 4, 0, 0, 0, 0, 0>>
    f = fn opts -> entry("f", "x", opts) end

    for {what, entries, refused} <- [
          {"local, first", [f.(local_extra: zip64)], true},
          {"local, second", [entry("a", "aa"), f.(local_extra: zip64)], true},
          {"directory", [f.(central_extra: <<1, 0, 0, 0>>)], true},
          {"directory, after another field", [f.(central_extra: <<0x75, 0x78, 0, 0, 1, 0, 0, 0>>)], true},
          {"another field", [f.(local_extra: other, central_extra: other)], false},
          {"a field cut short", [f.(central_extra: <<1>>)], false}
        ] do
      c = new_container()
      result = Exchange.import_from(c, write_zip(dir, raw_zip(entries)), :zip)

      if refused do
        assert {:error, %DamagedArchiveError{message: message}} = result, what
        assert message =~ "ZIP64", what
        assert names(c) == [], what
      else
        assert {:ok, 1} = result, what
        assert read_at(c, "f") == "x"
      end
    end
  end

  test "a ZIP name without the UTF-8 flag is UTF-8 if valid, else Latin-1; with the flag it must be valid",
       %{dir: dir} do
    for {name, flag, want} <- [
          {"café.txt", false, "café.txt"},
          {"caf\xE9.txt", false, "café.txt"},
          {"café.txt", true, "café.txt"},
          {"caf\xE9.txt", true, :damaged}
        ] do
      c = new_container()
      zip = raw_zip([entry(name, "x", flags: if(flag, do: 0x800, else: 0))])
      result = Exchange.import_from(c, write_zip(dir, zip), :zip)

      if want == :damaged do
        assert damaged?(result)
      else
        assert {:ok, 1} = result
        assert names(c) == [want]
      end
    end
  end

  test "a ZIP file with data in front or an end record whose comment does not reach the end is damaged",
       %{dir: dir} do
    c = new_container()
    good = raw_zip([entry("a.txt", "x")])
    n = byte_size(good) - 2
    <<short::binary-size(^n), _::16>> = good
    assert damaged?(Exchange.import_from(c, write_zip(dir, :binary.copy(<<0>>, 100) <> good), :zip))
    assert damaged?(Exchange.import_from(c, write_zip(dir, short <> <<5::little-16>>), :zip))
    assert damaged?(Exchange.import_from(c, write_zip(dir, <<1, 2, 3>>), :zip))
    assert {:ok, 1} = Exchange.import_from(c, write_zip(dir, good), :zip)
  end

  test "an entry such as ../evil.txt fails with INVALID_NAME and imports nothing", %{dir: dir} do
    c = new_container()
    zip = raw_zip([entry("ok.txt", "ok"), entry("../evil.txt", "evil")])
    assert code(Exchange.import_from(c, write_zip(dir, zip), :zip)) == :invalid_name
    assert names(c) == []
  end

  test "what a ZIP directory declares wrongly is damaged after the target's checks, and changes nothing",
       %{dir: dir} do
    good = raw_zip([entry("d/"), entry("d/a.txt", "hello"), entry("b.txt", "world")])
    at = fn zip, k -> Enum.at(records(zip), k) end
    stored_size = put32(good, at.(good, 1) + 20, 4)
    past = good |> put32(at.(good, 2) + 20, 5000) |> put32(at.(good, 2) + 24, 5000)
    crc0 = put32(good, at.(good, 2) + 16, 0)
    shared = put32(good, at.(good, 2) + 42, get32(good, at.(good, 1) + 42))
    two = raw_zip([entry("a", "hello"), entry("b", "world")])
    overlap = two |> put32(at.(two, 0) + 20, 10) |> put32(at.(two, 0) + 24, 10)

    for {what, zip} <- [
          {"stored size", stored_size},
          {"past the directory", past},
          {"CRC 0", crc0},
          {"shared local header", shared},
          {"overlap", overlap}
        ] do
      c = new_container()
      {:ok, f} = Amqhora.create_file(c, @root, "f")
      path = write_zip(dir, zip)
      before = dump!(c)
      assert code(Exchange.import_from(c, path, :zip, ID.parse!(String.duplicate("09", 16)))) == :not_found, what
      assert code(Exchange.import_from(c, path, :zip, f)) == :not_a_folder, what
      assert damaged?(Exchange.import_from(c, path, :zip)), what
      assert dump!(c) == before, "#{what}: the failed import changed something"
    end

    c = new_container()
    # the data-descriptor flag without a descriptor
    assert damaged?(Exchange.import_from(c, write_zip(dir, raw_zip([entry("a.txt", "hello", flags: 8)])), :zip))
    # a CRC-32 of 0 for empty content is the right one
    assert {:ok, 1} = Exchange.import_from(c, write_zip(dir, raw_zip([entry("empty.txt")])), :zip)
  end

  test "a local header must repeat its directory record", %{dir: dir} do
    good = raw_zip([entry("a.txt", "hello")])
    [l] = locals(good)

    for {what, zip} <- [
          {"name", :binary.replace(good, "a.txt", "b.txt", [{:scope, {l + 30, 5}}])},
          {"crc", put32(good, l + 14, 1)},
          {"size", put32(good, l + 22, 4)},
          {"no signature", put32(good, l, 0)}
        ] do
      c = new_container()
      assert damaged?(Exchange.import_from(c, write_zip(dir, zip), :zip)), what
      assert names(c) == []
    end
  end

  test "a ZIP bomb and an SQLite Archive bomb stop inflating at the declared size", %{dir: dir} do
    c = new_container()
    zeros = :binary.copy(<<0>>, 1 <<< 20)
    zip = raw_zip([entry("zeros", zeros, deflate: true)])
    [r] = records(zip)
    [l] = locals(zip)
    zip = zip |> put32(r + 24, 1000) |> put32(l + 22, 1000)
    assert damaged?(Exchange.import_from(c, write_zip(dir, zip), :zip))

    sqlar =
      sqlar_of(dir, [
        @sqlar_table,
        {"INSERT INTO sqlar VALUES ('zeros', 33188, 0, 1000, ?)", [{:blob, :zlib.compress(zeros)}]}
      ])

    assert damaged?(Exchange.import_from(c, sqlar, :sqlar))
    assert names(c) == []
  end

  test "a ZIP entry whose data lies outside the file is damaged", %{dir: dir} do
    c = new_container()
    zip = raw_zip([entry("a", "hello hello hello")])
    [r] = records(zip)
    assert damaged?(Exchange.import_from(c, write_zip(dir, put32(zip, r + 20, 0xF0000000)), :zip))
    assert names(c) == []
  end

  test "a ZIP path of 32,000 levels fails with NESTED_TOO_DEEP and changes nothing", %{dir: dir} do
    c = new_container()
    path = write_zip(dir, raw_zip([entry(String.duplicate("a/", 32_000) <> "f", "x")]))
    before = dump!(c)
    assert code(Exchange.import_from(c, path, :zip)) == :nested_too_deep
    assert dump!(c) == before
  end

  test "entries of many chunks are stored, deflated from a ZIP file and sealed from a folder", %{dir: dir} do
    c = new_container(chunk_size: 1 <<< 16)
    content = for i <- 0..299_999, into: <<>>, do: <<rem(i * 31, 251)>>
    path = write_zip(dir, raw_zip([entry("d/big.bin", content, deflate: true)]))
    assert {:ok, 1} = Exchange.import_from(c, path, :zip)
    assert read_at(c, "d/big.bin") == content
    {:ok, _} = Encryption.add_password(c, "pw")
    root = folder_of(dir, %{"x/big.bin" => content})
    assert {:ok, 1} = Exchange.import_from(c, root, :folder, @root, sealed: true)
    assert read_at(c, "x/big.bin") == content
    assert head(c, "x/big.bin").sealed
    assert {:ok, []} = Maintenance.check(c, content: true)
  end

  # --- SQLite Archive import ---

  test "an SQLite Archive gives folders, stored and compressed files and empty files, and skips links",
       %{dir: dir} do
    c = new_container()

    path =
      sqlar_of(dir, [
        @sqlar_table,
        "INSERT INTO sqlar VALUES ('d', 16877, 0, 0, NULL)",
        "INSERT INTO sqlar VALUES ('d/raw', 33188, 0, 3, x'616263')",
        {"INSERT INTO sqlar VALUES ('d/packed', 33188, 0, 1000, ?)",
         [{:blob, :zlib.compress(:binary.copy(<<0>>, 1000))}]},
        "INSERT INTO sqlar VALUES ('d/empty', 33188, 0, 0, NULL)",
        "INSERT INTO sqlar VALUES ('link', 41471, 0, 1, x'64')"
      ])

    assert {:ok, 3} = Exchange.import_from(c, path, :sqlar)

    assert tree(c) == [
             {"d/", nil},
             {"d/empty", ""},
             {"d/packed", :binary.copy(<<0>>, 1000)},
             {"d/raw", "abc"}
           ]
  end

  test "an SQLite Archive of the wrong shape is damaged", %{dir: dir} do
    c = new_container()

    view =
      sqlar_of(dir, ["CREATE VIEW sqlar AS SELECT 'a' AS name, 33188 AS mode, 0 AS mtime, 1 AS sz, x'41' AS data"])

    assert damaged?(Exchange.import_from(c, view, :sqlar))

    for row <- [
          "'a', 'not a mode', 0, 1, x'00'",
          "x'00', 33188, 0, 1, x'00'",
          "'a', 33188, 'noon', 1, x'00'",
          "'a', 33188, 0, 'one', x'00'",
          "'a', 33188, 0, 1, 'text, not a blob'",
          "'a', 33188, 0, -1, x''",
          "'a', 33188, #{1 <<< 60}, 1, x'00'"
        ] do
      path = sqlar_of(dir, ["CREATE TABLE sqlar(name, mode, mtime, sz, data)", "INSERT INTO sqlar VALUES (#{row})"])
      assert damaged?(Exchange.import_from(c, path, :sqlar)), row
    end

    assert names(c) == []
  end

  test "each SQLite Archive entry gets its own row, also when names compare without case", %{dir: dir} do
    for table <- [
          "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB)",
          "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, rowid INT, oid INT)",
          "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, " <>
            "rowid INT, oid INT, _rowid_ INT)",
          "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, " <>
            "k INTEGER PRIMARY KEY) WITHOUT ROWID"
        ] do
      rows =
        for {{name, data}, k} <- Enum.with_index([{"a.txt", "lower"}, {"A.TXT", "UPPER"}, {"A.txt", "mixed"}]) do
          if table =~ "WITHOUT ROWID",
            do:
              {"INSERT INTO sqlar (name, mode, mtime, sz, data, k) VALUES (?, 33188, 0, 5, ?, ?)",
               [name, {:blob, data}, k]},
            else: {"INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, 33188, 0, 5, ?)", [name, {:blob, data}]}
        end

      misleading = if table =~ " oid INT", do: ["UPDATE sqlar SET rowid = 1, oid = 1"], else: []
      path = sqlar_of(dir, [table | rows] ++ misleading)
      c = new_container()
      assert {:ok, 3} = Exchange.import_from(c, path, :sqlar), table
      assert Map.new(tree(c)) == %{"a.txt" => "lower", "A.TXT" => "UPPER", "A.txt" => "mixed"}, table
    end

    twice =
      sqlar_of(dir, [
        "CREATE TABLE sqlar(name TEXT, mode INT, mtime INT, sz INT, data BLOB, k INTEGER PRIMARY KEY) WITHOUT ROWID",
        "INSERT INTO sqlar VALUES ('a', 33188, 0, 1, x'41', 1), ('a', 33188, 0, 1, x'42', 2)"
      ])

    assert damaged?(Exchange.import_from(new_container(), twice, :sqlar))
  end

  # --- folder import ---

  # imports root with a media-type function that calls swap first
  defp import_swapping(c, root, swap) do
    Exchange.import_from(c, root, :folder, @root,
      media_type_of: fn p ->
        swap.(p)
        "text/plain"
      end
    )
  end

  test "a folder import reads only the files it listed", %{dir: dir} do
    # as long as what was listed, so that the length does not give it away
    secret = unique(dir, "secret")
    File.write!(secret, "SEC!")

    swaps = [
      {"a link",
       fn p ->
         File.rm!(p)
         File.ln_s!(secret, p)
       end},
      {"another file",
       fn p ->
         # the old file stays, so that the new one cannot get its inode
         File.rename!(p, p <> ".old")
         File.write!(p, "mine")
       end},
      {"a FIFO",
       fn p ->
         File.rm!(p)
         {_, 0} = System.cmd("mkfifo", [p])
       end}
    ]

    for {what, swap} <- swaps do
      c = new_container()
      root = folder_of(dir, %{"a" => "mine", "b" => "mine"})
      result = import_swapping(c, root, fn p -> if p == "a", do: swap.(Path.join(root, "a")) end)
      assert damaged?(result), "#{what}: #{inspect(result)}"
      assert names(c) == [], "#{what}: imported"
    end

    c = new_container()
    assert {:ok, 1} = Exchange.import_from(c, folder_of(dir, %{"a" => "mine"}), :folder)
    assert read_at(c, "a") == "mine"
  end

  test "a folder import refuses a folder on the way swapped after the listing", %{dir: dir} do
    for swap <- [:link_to_the_moved_folder, :link_elsewhere, :other_folder] do
      c = new_container()
      base = new_folder(dir)
      root = Path.join(base, "in")
      File.mkdir_p!(Path.join([root, "a", "b"]))
      File.write!(Path.join([root, "a", "b", "f"]), "plain")
      File.mkdir_p!(Path.join([base, "outside", "b"]))
      File.write!(Path.join([base, "outside", "b", "f"]), "SECRT")

      result =
        import_swapping(c, root, fn _ ->
          a = Path.join(root, "a")
          moved = Path.join(base, "moved")

          unless File.exists?(moved) do
            File.rename!(a, moved)

            case swap do
              # a link to the moved folder leads to the very file listed
              :link_to_the_moved_folder -> File.ln_s!(moved, a)
              :link_elsewhere -> File.ln_s!(Path.join(base, "outside"), a)
              :other_folder -> File.rename!(Path.join(base, "outside"), a)
            end
          end
        end)

      assert damaged?(result), "#{swap}: #{inspect(result)}"
      assert names(c) == [], "#{swap}: imported"
    end
  end

  test "a folder import refuses a file that grew or shrank after the listing, and changes nothing", %{dir: dir} do
    for {what, change} <- [
          {"one byte more", &File.write!(&1, "x", [:append])},
          {"a chunk more", &File.write!(&1, "0123456789", [:append])},
          {"one byte less", &File.write!(&1, "012345678")},
          {"a chunk less", &File.write!(&1, "012")}
        ] do
      c = new_container()
      root = folder_of(dir, %{"f" => "0123456789"})
      before = dump!(c)
      assert damaged?(import_swapping(c, root, fn _ -> change.(Path.join(root, "f")) end)), what
      assert dump!(c) == before, "#{what}: the failed import left changes"
    end
  end

  test "a folder import follows a link given as the folder, and fails with enoent once it leads nowhere",
       %{dir: dir} do
    c = new_container()
    root = folder_of(dir, %{"x/y.txt" => "y"})
    link = unique(dir, "link")
    File.ln_s!(root, link)
    assert {:ok, 1} = Exchange.import_from(c, link, :folder)
    File.rm_rf!(root)
    assert {:error, %File.Error{reason: :enoent}} = Exchange.import_from(c, link, :folder)
  end

  # --- import with update_existing ---

  test "an import with update_existing seals updates of sealed content only, and needs the key for them",
       %{dir: dir} do
    c = new_container()
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, plain} = Amqhora.create_file(c, @root, "plain.txt", content: "old plain")
    {:ok, sealed} = Amqhora.create_file(c, @root, "sealed.txt", content: "old sealed", sealing: :sealed)

    root =
      folder_of(dir, %{
        "plain.txt" => "new plain content",
        "sealed.txt" => "new sealed content",
        "new.txt" => "new file"
      })

    assert {:ok, 3} =
             Exchange.import_from(c, root, :folder, @root, update_existing: true, comment: "sync", author: "me")

    for {path, content, sealed?} <- [
          {"plain.txt", "new plain content", false},
          {"sealed.txt", "new sealed content", true},
          {"new.txt", "new file", false}
        ] do
      v = head(c, path)
      assert {v.sealed, v.comment, v.created_by, v.media_type} == {sealed?, "sync", "me", "application/octet-stream"}
      assert read_at(c, path) == content
    end

    assert {:ok, [_, _]} = Amqhora.versions(c, sealed)
    assert {:ok, []} = Maintenance.check(c, content: true)
    # locked, the sealed file fails, and the plain one before it stays as it was
    :ok = Encryption.lock(c)
    assert code(Exchange.import_from(c, root, :folder, @root, update_existing: true)) == :locked
    assert {:ok, [_, _]} = Amqhora.versions(c, plain)
    # plain on purpose needs no key, and unseals the file
    assert {:ok, 3} = Exchange.import_from(c, root, :folder, @root, update_existing: true, sealing: :plain)
    refute head(c, "sealed.txt").sealed
  end

  test "an import goes by the key the container has after the media-type function", %{dir: dir} do
    fixture = fn ->
      c = new_container()
      {:ok, _} = Encryption.add_password(c, "pw")
      {:ok, file} = Amqhora.create_file(c, @root, "a.txt", content: "old", sealing: :sealed)
      {c, file, folder_of(dir, %{"a.txt" => "new", "b.txt" => "b"})}
    end

    import = fn c, root, before ->
      Exchange.import_from(c, root, :folder, @root,
        update_existing: true,
        media_type_of: fn _ ->
          before.()
          "application/octet-stream"
        end
      )
    end

    {c, _file, root} = fixture.()
    before = dump!(c)
    assert code(import.(c, root, fn -> :ok = Encryption.lock(c) end)) == :locked
    :ok = Encryption.unlock(c, "pw")
    assert dump!(c) == before, "the failed import left changes"

    {c, file, root} = fixture.()
    :ok = Encryption.lock(c)
    assert {:ok, 2} = import.(c, root, fn -> Encryption.unlocked?(c) || Encryption.unlock(c, "pw") end)
    assert {:ok, "new"} = Amqhora.read(c, file)
    assert head(c, "a.txt").sealed

    {c, file, root} = fixture.()
    once = :atomics.new(1, [])

    rekey = fn ->
      if :atomics.add_get(once, 1, 1) == 1, do: {:ok, _} = Encryption.rekey_with_password(c, "pw2")
    end

    assert {:ok, 2} = import.(c, root, rekey)
    assert {:ok, "new"} = Amqhora.read(c, file)
    assert {:ok, []} = Maintenance.check(c, content: true)
  end
end

defmodule Amqhora.Exchange do
  @moduledoc """
  Exchanging content with the file system and other archive formats:
  export to and import from a folder (`:folder`), a ZIP file (`:zip`:
  stored or deflated entries, UTF-8 names, no ZIP64) and an SQLite Archive
  (`:sqlar`, as `sqlite3 -A` reads and writes it). Clean copies to share
  are `Amqhora.Maintenance.clean_copy/3`.

  Besides the errors of the format (`Amqhora.Error`), these functions
  return `Amqhora.DamagedArchiveError`, `Amqhora.UnportableNameError`,
  `Amqhora.TooLargeForZipError` and `File.Error`.
  """

  use Amqhora.Bang, except: [:portable_name_key]

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{
    Container,
    Content,
    DamagedArchiveError,
    DB,
    ID,
    Node,
    State,
    Tree,
    UnportableNameError,
    Validation,
    Zip
  }

  @formats [:folder, :zip, :sqlar]
  @octet_stream "application/octet-stream"
  # the Unix modes "sqlite3 -A" writes for directories and files
  @sqlar_directory 0o40755
  @sqlar_file 0o100644

  @type format :: :folder | :zip | :sqlar

  # --- export ---

  @doc """
  Writes the current content of everything in the folder `from` (the root
  by default) to `path`: a folder with files and subfolders, a ZIP file or
  an SQLite Archive, and returns the number of files written. A file
  without content becomes an empty file; times are those of the current
  versions (a folder's, its `updated_at`). Sealed names and content need
  the key (`:locked`). `from` must not be in the trash (`:in_trash`); what
  is inside a folder in the trash is left out. A name that is not valid, or
  a node more than 255 levels below the root, which only a damaged file can
  hold, is `:corrupt`, and nothing is written.

  `path` must not exist (`File.Error` with reason `:eexist`). For a folder,
  a name that is not portable (`portable_name?/1`) or two names in one
  folder that differ only in case (`portable_name_key/1`) are
  `Amqhora.UnportableNameError`, before anything is written; the folder is
  filled under a temporary name next to `path` and renamed at the end. For
  a ZIP file, an export that would need ZIP64 is
  `Amqhora.TooLargeForZipError`. On failure nothing is left at `path`.
  """
  @spec export_to(Container.t(), Path.t(), format(), ID.t()) :: {:ok, non_neg_integer()} | {:error, Exception.t()}
  def export_to(c, path, format, from \\ ID.root()) do
    check_format!(format)
    Container.run(c, fn st -> State.read(st, fn -> export!(st, path, format, from) end) end)
  end

  defp check_format!(format) do
    if format not in @formats, do: raise(ArgumentError, "unknown archive format #{inspect(format)}")
  end

  defp export!(st, path, format, from) do
    folder = Tree.existing!(st, from)
    ensure!(not Node.file?(folder), :not_a_folder, "node #{ID.hex(from)} is a file")
    ensure!(not Tree.inside_trash?(st, from), :in_trash, "node #{ID.hex(from)} is in the trash")
    items = export_items!(st, from)
    must_not_exist!(path)

    case format do
      :folder -> export_folder!(path, items)
      :zip -> Zip.write!(path, items)
      :sqlar -> export_sqlar!(path, items)
    end

    Enum.count(items, &(&1.content != nil))
  end

  defp must_not_exist!(path) do
    case File.lstat(path) do
      {:ok, _} -> raise File.Error, reason: :eexist, action: "export to", path: path
      {:error, :enoent} -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "export to", path: path
    end
  end

  # What export writes of folder, a folder before what is inside it, in the
  # order of children. It walks with a stack of its own, not by recursion;
  # a node more than 255 levels below the root is CORRUPT, which bounds every
  # path.
  defp export_items!(st, folder) do
    max = Validation.max_depth()
    top = Tree.depth(st, folder)
    if top > max, do: fail!(:corrupt, "node #{ID.hex(folder)} is more than #{max} levels deep")
    children = Tree.sorted_children(st, folder, false)
    if children != [] and top + 1 > max, do: fail!(:corrupt, "a node is more than #{max} levels deep")
    walk(st, [{"", children}], top, [])
  end

  defp walk(_st, [], _top, acc), do: Enum.reverse(acc)
  defp walk(st, [{_, []} | stack], top, acc), do: walk(st, stack, top, acc)

  defp walk(st, [{prefix, [n | rest]} | stack], top, acc) do
    if n.name_sealed and State.key() == nil, do: fail!(:locked, "a name is sealed")
    # names are checked when they are read; this keeps an export inside its target
    ensure!(Validation.valid_name?(n.name), :corrupt, "node #{ID.hex(n.id)} has an invalid name")
    path = prefix <> n.name

    item =
      cond do
        n.head != nil ->
          v = Content.version!(st, n.head)
          %{id: n.id, path: path, modified: v.created_at, size: v.size, content: fn -> Content.read_blob!(st, v) end}

        Node.file?(n) ->
          %{id: n.id, path: path, modified: n.updated_at, size: 0, content: fn -> <<>> end}

        true ->
          %{id: n.id, path: path, modified: n.updated_at, size: 0, content: nil}
      end

    stack = [{prefix, rest} | stack]

    if Node.file?(n) do
      walk(st, stack, top, [item | acc])
    else
      below = Tree.sorted_children(st, n.id, false)
      # n is top + depth levels below the root, depth the levels of the stack
      if below != [] and top + length(stack) + 1 > Validation.max_depth(),
        do: fail!(:corrupt, "a node is more than #{Validation.max_depth()} levels deep")

      walk(st, [{path <> "/", below} | stack], top, [item | acc])
    end
  end

  @doc """
  Whether `name` can be a file name everywhere, as an export to a folder
  requires: none of `\\ : * ? " < > |`, no dot or space at the end, not a
  name Windows reserves such as `CON` or `nul.txt`. The rule is the same on
  every platform and in every library. Two names in one folder must also
  differ in `portable_name_key/1`.
  """
  @spec portable_name?(String.t()) :: boolean()
  def portable_name?(name) do
    not (String.contains?(name, ["\\", ":", "*", "?", "\"", "<", ">", "|"]) or String.ends_with?(name, [".", " "]) or
           reserved_name?(name))
  end

  # CON, nul.txt, Com1, lpt¹.x: the part before the first dot counts, its
  # ASCII letters in either case
  defp reserved_name?(name) do
    stem = name |> String.split(".", parts: 2) |> hd() |> String.to_charlist()

    case stem do
      [a, b, c | rest] ->
        prefix = [a, b, c] |> Enum.map(&ascii_lower/1) |> List.to_string()

        case prefix do
          p when p in ["con", "prn", "aux", "nul"] -> rest == []
          p when p in ["com", "lpt"] -> digit?(rest)
          _ -> false
        end

      _ ->
        false
    end
  end

  defp digit?([d]), do: d in ?0..?9 or d in [?¹, ?², ?³]
  defp digit?(_), do: false

  defp ascii_lower(c) when c in ?A..?Z, do: c + 32
  defp ascii_lower(c), do: c

  @doc """
  `name` with every character replaced by its simple lowercase mapping
  (`UnicodeData.txt`, field 13): one character for one, without the rule
  for a final sigma, so `İ` (U+0130) becomes `i`. Two names in one folder
  with the same key clash in an export to a folder.
  """
  @spec portable_name_key(String.t()) :: String.t()
  def portable_name_key(name) do
    for <<c::utf8 <- name>>, into: <<>> do
      lower =
        case c do
          0x130 ->
            ?i

          _ ->
            case String.to_charlist(String.downcase(<<c::utf8>>)) do
              [l] -> l
              # a mapping to several code points is not a simple one
              _ -> c
            end
        end

      <<lower::utf8>>
    end
  end

  defp export_folder!(path, items) do
    Enum.reduce(items, MapSet.new(), fn item, seen ->
      name = item.path |> String.split("/") |> List.last()

      unless portable_name?(name),
        do: raise(UnportableNameError, message: "amqhora: the name of node #{ID.hex(item.id)} is not portable")

      # the parent's path is checked already, so a clash is between siblings
      key = portable_name_key(item.path)

      if MapSet.member?(seen, key),
        do: raise(UnportableNameError, message: "amqhora: node #{ID.hex(item.id)} differs from another only in case")

      MapSet.put(seen, key)
    end)

    temporary = Path.join(Path.dirname(path), ".amqhora-export-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
    File.mkdir!(temporary)

    try do
      out = Path.join(temporary, "out")
      File.mkdir!(out)

      for item <- items do
        target = Path.join([out | String.split(item.path, "/")])

        # a file system that folds case or normalises names otherwise
        if match?({:ok, _}, File.lstat(target)),
          do: raise(UnportableNameError, message: "amqhora: node #{ID.hex(item.id)} clashes in the file system")

        if item.content == nil do
          File.mkdir!(target)
        else
          write_new_file!(target, item.content.())
          File.touch!(target, Integer.floor_div(item.modified, 1000))
        end
      end

      rename_new!(out, path)
    after
      File.rm_rf(temporary)
    end
  end

  # Renames the folder from to the path to, which must not exist. A rename
  # replaces an empty folder, so to is claimed first as an empty folder of
  # our own: a folder made there after the check is never replaced. A failed
  # rename gives the claim back, unless something was put in it meanwhile.
  defp rename_new!(from, to) do
    case File.mkdir(to) do
      :ok -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "export to", path: to
    end

    case File.rename(from, to) do
      :ok ->
        :ok

      {:error, reason} ->
        File.rmdir(to)
        raise File.Error, reason: reason, action: "export to", path: to
    end
  end

  # An exported file reaches the device with a plain fsync. On macOS
  # :file.sync also empties the drive's cache (F_FULLFSYNC), about 4 ms a
  # file, also with full_sync: an export is a copy, and a power failure costs
  # at most the copy, never the container's data. Erlang has no plain fsync
  # there, so on macOS the files are opened with O_SYNC (:sync), whose writes
  # each end in one.
  defp write_new_file!(target, content) do
    darwin? = match?({:unix, :darwin}, :os.type())
    f = File.open!(target, [:write, :exclusive, :binary, :raw] ++ if(darwin?, do: [:sync], else: []))

    try do
      :ok = :file.write(f, content)
      unless darwin?, do: :ok = :file.sync(f)
    after
      :file.close(f)
    end
  end

  defp export_sqlar!(path, items) do
    File.open!(path, [:write, :exclusive]) |> File.close()

    try do
      {:ok, conn} = DB.open(path, mode: [:readwrite])

      try do
        DB.exec!(conn, "CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)")
        DB.exec!(conn, "BEGIN")

        for item <- items do
          {mode, size, data} =
            case item.content do
              nil ->
                {@sqlar_directory, 0, nil}

              read ->
                content = read.()
                # stored as is when compressing does not make it smaller
                compressed = if content == <<>>, do: content, else: :zlib.compress(content)
                data = if byte_size(compressed) < byte_size(content), do: compressed, else: content
                {@sqlar_file, byte_size(content), {:blob, data}}
            end

          DB.run!(conn, "INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, ?, ?, ?, ?)", [
            item.path,
            mode,
            Integer.floor_div(item.modified, 1000),
            size,
            data
          ])
        end

        DB.exec!(conn, "COMMIT")
      after
        DB.forget(conn)
        Exqlite.Sqlite3.close(conn)
      end
    rescue
      e ->
        for f <- [path, path <> "-journal", path <> "-wal", path <> "-shm"], do: File.rm(f)
        reraise e, __STACKTRACE__
    end
  end

  # --- import ---

  @import_options [:sealed, :update_existing, :sealing, :comment, :author, :media_type_of]

  @doc """
  Imports a folder of the file system, a ZIP file or an SQLite Archive into
  the folder `into` (the root by default), in one transaction: all of it or
  nothing. Returns the number of files created or updated.

  The target is checked first (`:not_found`, `:not_a_folder`), then what
  the archive declares of its entries, then the entries are imported in
  order. Folders that exist already are reused; a file whose name is taken
  fails with `:name_taken` (unless `update_existing: true`), a name that
  breaks the rules with `:invalid_name`. Every file entry writes one
  version. Symbolic links are skipped. A folder of the file system is
  listed first and its files are read as they are imported: a file or a
  folder on its way replaced since (by a link, another file or folder, or
  anything but a regular file) is `Amqhora.DamagedArchiveError`.

  Options:

    * `sealed: true` seals the names of the folders and files it creates
      and every version it writes (the container must be unlocked); it
      takes precedence over `:sealing`.
    * `update_existing: true` lets a file entry whose name a file in its
      folder holds (one not in the trash) give that file a new version
      instead, exactly as `Amqhora.write/4` does with its checks; a file
      entry where a folder is, or a folder entry where a file is, still
      fails with `:name_taken`.
    * `sealing:` `:like_current` (the default), `:sealed` or `:plain`, for
      the content, comment and author of every version, as for `write/4`.
    * `comment:`, `author:` of every version.
    * `media_type_of:` a function from the entry's path inside the archive
      to the media type of its version (default `application/octet-stream`);
      it is called for every file before the import's transaction, so it
      may call the container.

  A damaged archive, an entry that inflates to more or less than it
  declares, and an SQLite Archive that is not an SQLite database, or whose
  `sqlar` is not a table or holds values of the wrong type, are
  `Amqhora.DamagedArchiveError`; an archive that cannot be read, a
  `File.Error`. On a container opened read-only it fails before it checks
  anything with `Amqhora.SQLiteError`.
  """
  @spec import_from(Container.t(), Path.t(), format(), ID.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Exception.t()}
  def import_from(c, path, format, into \\ ID.root(), opts \\ []) do
    check_format!(format)

    Enum.each(opts, fn {k, _} ->
      if k not in @import_options, do: raise(ArgumentError, "unknown option #{inspect(k)}")
    end)

    sealed = Keyword.get(opts, :sealed, false) == true
    sealing = if sealed, do: :sealed, else: Keyword.get(opts, :sealing, :like_current)
    note = Content.note(sealing: sealing, comment: opts[:comment], author: opts[:author])
    media_type_of = Keyword.get(opts, :media_type_of)

    with :ok <- refuse_read_only(c),
         {:ok, source} <- open_source(path, format) do
      try do
        # before the transaction: the function may call the container
        media_types =
          Enum.map(source.items, fn item ->
            if item.read != nil, do: if(media_type_of, do: media_type_of.(item.path), else: @octet_stream)
          end)

        Container.run(c, fn st ->
          State.write(st, fn ->
            import!(st, source, into, sealed, Keyword.get(opts, :update_existing, false) == true, note, media_types)
          end)
        end)
      after
        source.close.()
      end
    end
  end

  defp refuse_read_only(c) do
    Amqhora.ok(Container.run(c, &State.refuse_read_only!/1))
  end

  defp open_source(path, format) do
    source =
      case format do
        :folder -> folder_source!(path)
        :zip -> zip_source!(path)
        :sqlar -> sqlar_source!(path)
      end

    {:ok, source}
  rescue
    e in [DamagedArchiveError, File.Error] -> {:error, e}
  end

  defp import!(st, source, into, sealed, update?, note, media_types) do
    # order: SPECIFICATION 3.3, import
    top = import_target!(st, into)
    source.check.()

    {_folders, files} =
      source.items
      |> Enum.zip(media_types)
      |> Enum.reduce({%{"" => top.id}, 0}, fn {item, media_type}, {folders, files} ->
        parts = String.split(item.path, "/")

        if item.read == nil do
          {_id, folders} = folder_at!(st, folders, parts, sealed)
          {folders, files}
        else
          {parent, folders} = folder_at!(st, folders, Enum.drop(parts, -1), sealed)
          name = List.last(parts)
          existing = if update?, do: imported_file!(st, parent, name, sealed)
          file = existing || create!(st, :file, parent, name, sealed)
          Content.write_source!(st, file, entry_source!(st, item), %{note | media_type: media_type})
          {folders, files + 1}
        end
      end)

    files
  end

  # NOT_FOUND, NOT_A_FOLDER
  defp import_target!(st, into) do
    top = Tree.existing!(st, into)
    ensure!(not Node.file?(top), :not_a_folder, "node #{ID.hex(into)} is a file")
    top
  end

  # CreateFolder and CreateFile inside the import's transaction
  defp create!(st, kind, parent, name, sealed) do
    id = State.next_id(st)
    now = State.now(st)
    Tree.check_create!(st, id, parent, name, sealed)
    Tree.apply_create!(st, id, kind, parent, name, sealed, now)
    id
  end

  # the folder at parts below the target, reused or created from the top
  # down, by a loop and not by recursion, so that a path of many levels
  # fails at the first one too deep (NESTED_TOO_DEEP); folders holds them by
  # their paths joined with "/". A leading "/" names the target itself, as
  # its path is "".
  defp folder_at!(st, folders, parts, sealed) do
    {id, _key, folders} =
      Enum.reduce(parts, {Map.fetch!(folders, ""), nil, folders}, fn name, {parent, above, folders} ->
        key = if above == nil, do: name, else: above <> "/" <> name

        case folders do
          %{^key => id} ->
            {id, key, folders}

          _ ->
            id =
              case DB.value!(
                     st.conn,
                     "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'folder' " <>
                       "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?) ORDER BY id LIMIT 1",
                     [{:blob, parent}, name, Tree.blob_or_nil(Amqhora.Sealing.name_mac(name))]
                   ) do
                nil -> create!(st, :folder, parent, name, sealed)
                id -> id
              end

            {id, key, Map.put(folders, key, id)}
        end
      end)

    {id, folders}
  end

  # The file a file entry updates with update_existing: one not in the
  # trash, or nil. First the checks of create_file before its name check,
  # without those of the new ID: comparing a plain name with a sealed one
  # needs the key (SPECIFICATION 2.13).
  defp imported_file!(st, parent, name, sealed) do
    Tree.check_name!(name)
    folder = Tree.existing!(st, parent)
    ensure!(not Node.file?(folder), :not_a_folder, "node #{ID.hex(parent)} is a file")
    ensure!(not Tree.inside_trash?(st, parent), :in_trash, "the parent is in the trash")
    # no node is the root's sibling: nothing in parent is excepted
    Tree.key_for_name!(st, sealed, parent, sealed, ID.root())

    DB.value!(
      st.conn,
      "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'file' " <>
        "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?) ORDER BY id LIMIT 1",
      [{:blob, parent}, name, Tree.blob_or_nil(Amqhora.Sealing.name_mac(name))]
    )
  end

  # The content of a file entry. An error reading it comes before the
  # checks of the write for content of at most a chunk, and as the last of
  # them (the hash) for larger content, as where the other libraries read it.
  defp entry_source!(st, item) do
    if item.size <= st.info.chunk_size do
      Content.source(read_entry!(item))
    else
      try do
        Content.source(read_entry!(item))
      rescue
        e in [DamagedArchiveError, File.Error] -> Content.failed_source(item.size, e)
      end
    end
  end

  defp read_entry!(item) do
    content = item.read.()

    if byte_size(content) != item.size,
      do: raise(DamagedArchiveError.new("content changed or is not as long as declared"))

    content
  end

  # --- sources: %{items: [%{path, size, read: nil | fun}], check: fun, close: fun} ---

  defp zip_source!(path) do
    zip = Zip.open!(path)
    # The reads go to the container's process in a message, which copies
    # each closure's terms in full: one that held the whole directory would
    # make the message grow with the square of the number of entries.
    reader = %{zip | entries: []}

    items =
      for e <- zip.entries do
        if e.dir?,
          do: %{path: e.name, size: 0, read: nil},
          else: %{path: e.name, size: e.size, read: fn -> Zip.read!(reader, e) end}
      end

    %{items: items, check: fn -> Zip.check!(zip) end, close: fn -> Zip.close(zip) end}
  end

  # The entries of a folder of the file system that are regular files or
  # folders, without following links, each folder before what is inside it
  # and a folder's entries by the bytes of their names; files are read when
  # they are imported.
  defp folder_source!(root) do
    stat =
      case File.stat(root) do
        {:ok, %File.Stat{type: :directory} = stat} -> stat
        {:ok, _} -> raise File.Error, reason: :enotdir, action: "open", path: root
        {:error, reason} -> raise File.Error, reason: reason, action: "open", path: root
      end

    # the folder itself may be a link; nothing below it is followed
    items = list_folder([{"", root, [{root, stat, &File.stat/1}], sorted_names!(root)}], [])
    %{items: items, check: fn -> :ok end, close: fn -> :ok end}
  end

  defp list_folder([], acc), do: Enum.reverse(acc)
  defp list_folder([{_, _, _, []} | stack], acc), do: list_folder(stack, acc)

  # way: the folders from dir up to the root, each as it was listed
  defp list_folder([{prefix, dir, way, [name | rest]} | stack], acc) do
    full = Path.join(dir, name)
    path = prefix <> name
    stack = [{prefix, dir, way, rest} | stack]

    case File.lstat(full) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        below = {path <> "/", full, [{full, stat, &File.lstat/1} | way], sorted_names!(full)}
        list_folder([below | stack], [%{path: path, size: 0, read: nil} | acc])

      {:ok, %File.Stat{type: :regular, size: size} = stat} ->
        list_folder(stack, [%{path: path, size: size, read: fn -> read_listed!(full, stat, way) end} | acc])

      {:ok, _} ->
        # links and special files
        list_folder(stack, acc)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read file stats", path: full
    end
  end

  defp sorted_names!(dir) do
    case :file.list_dir_all(dir) do
      {:ok, names} -> names |> Enum.map(&name_bytes/1) |> Enum.sort()
      {:error, reason} -> raise File.Error, reason: reason, action: "list directory", path: dir
    end
  end

  # The content of the file at path that a folder import listed as listed,
  # below the folders of way. A folder on the way or the file swapped since
  # for a link, another folder or another file (another device or inode), or
  # for anything but a regular file, is content that changed: the archive is
  # damaged. So no link is followed and nothing but a regular file is opened,
  # and the file opened is compared with the listing once more. At most one
  # byte more than listed is read: more is a damaged archive anyway.
  defp read_listed!(path, listed, way) do
    for {dir, stat, stat_of} <- Enum.reverse(way), do: same_entry!(stat_of.(dir), stat, dir)
    same_entry!(File.lstat(path), listed, path)

    f =
      case :file.open(path, [:read, :binary, :raw]) do
        {:ok, f} -> f
        {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
      end

    try do
      opened =
        case :file.read_file_info(f, time: :posix) do
          {:ok, info} -> {:ok, File.Stat.from_record(info)}
          error -> error
        end

      same_entry!(opened, listed, path)
      read_at_most!(f, path, listed.size + 1, [])
    after
      :file.close(f)
    end
  end

  defp same_entry!({:ok, %File.Stat{} = now}, listed, _path) do
    unless now.type == listed.type and now.inode == listed.inode and now.major_device == listed.major_device,
      do: raise(DamagedArchiveError.new("content changed: a file or folder was replaced after the listing"))
  end

  defp same_entry!({:error, reason}, _listed, path),
    do: raise(File.Error, reason: reason, action: "read file stats", path: path)

  defp read_at_most!(f, path, n, acc) when n > 0 do
    case :file.read(f, n) do
      {:ok, data} -> read_at_most!(f, path, n - byte_size(data), [acc | data])
      :eof -> IO.iodata_to_binary(acc)
      {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
    end
  end

  defp read_at_most!(_f, _path, _n, acc), do: IO.iodata_to_binary(acc)

  # a name as its bytes: a list of code points for UTF-8, a binary otherwise
  defp name_bytes(name) when is_binary(name), do: name
  defp name_bytes(name) when is_list(name), do: :unicode.characters_to_binary(name)

  # The entries of an SQLite Archive, opened read-only and without trusting
  # its schema. An archive that cannot be read fails as a ZIP file does;
  # one that is not an SQLite Archive is damaged.
  defp sqlar_source!(path) do
    readable!(path)

    conn =
      case DB.open(path, mode: [:readonly]) do
        {:ok, conn} -> conn
        {:error, reason} -> raise DamagedArchiveError.new("not an SQLite Archive: #{reason}")
      end

    try do
      items = sqlar_items!(conn)
      %{items: items, check: fn -> :ok end, close: fn -> Exqlite.Sqlite3.close(conn) end}
    rescue
      e ->
        Exqlite.Sqlite3.close(conn)

        case e do
          %DamagedArchiveError{} -> reraise e, __STACKTRACE__
          %Amqhora.SQLiteError{} -> raise DamagedArchiveError.new("not an SQLite Archive: " <> Exception.message(e))
          _ -> reraise e, __STACKTRACE__
        end
    end
  end

  defp readable!(path) do
    f = File.open!(path, [:read, :binary, :raw])

    try do
      case :file.pread(f, 0, 1) do
        {:error, reason} -> raise File.Error, reason: reason, action: "read", path: path
        _ -> :ok
      end
    after
      :file.close(f)
    end
  end

  defp archive_all!(conn, sql, params \\ []) do
    stmt =
      case Exqlite.Sqlite3.prepare(conn, sql) do
        {:ok, stmt} -> stmt
        {:error, reason} -> raise Amqhora.SQLiteError, message: to_string(reason), statement: sql
      end

    try do
      :ok = Exqlite.Sqlite3.bind(stmt, params)

      case Exqlite.Sqlite3.fetch_all(conn, stmt) do
        {:ok, rows} -> rows
        {:error, reason} -> raise Amqhora.SQLiteError, message: to_string(reason), statement: sql
      end
    after
      Exqlite.Sqlite3.release(conn, stmt)
    end
  end

  defp sqlar_items!(conn) do
    archive_all!(conn, "PRAGMA trusted_schema = OFF")

    case archive_all!(conn, "SELECT type FROM sqlite_schema WHERE name = 'sqlar' COLLATE NOCASE") do
      [["table"] | _] -> :ok
      _ -> raise DamagedArchiveError.new("not an SQLite Archive: no table sqlar")
    end

    rowid = sqlar_rowid!(conn)

    # in the order of the names' bytes, whatever collation the archive
    # declares: the IDs are drawn in this order
    conn
    |> archive_all!(
      "SELECT name, typeof(name), mode, typeof(mode), mtime, typeof(mtime), sz, typeof(sz), typeof(data), " <>
        (rowid || "NULL") <> " FROM sqlar ORDER BY name COLLATE BINARY"
    )
    |> Enum.flat_map(&sqlar_item!(conn, rowid, &1))
  end

  # a name of the rowid of sqlar that no column takes, or nil for a table
  # without rowid or with columns of all three names
  defp sqlar_rowid!(conn) do
    case archive_all!(conn, "SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = 'sqlar' COLLATE NOCASE") do
      [[1] | _] ->
        nil

      _ ->
        taken =
          for [name] <- archive_all!(conn, "SELECT name FROM pragma_table_xinfo('sqlar')"),
              is_binary(name),
              do: String.downcase(name, :ascii)

        Enum.find(["rowid", "_rowid_", "oid"], &(&1 not in taken))
    end
  end

  defp sqlar_item!(conn, rowid, [name, name_type, mode, mode_type, mtime, mtime_type, size, size_type, data_type, key]) do
    unless name_type == "text" and mode_type == "integer" and mtime_type == "integer" and size_type == "integer" and
             size >= 0,
           do: raise(DamagedArchiveError.new("an SQLite Archive row has a value of the wrong type"))

    if data_type not in ["blob", "null"], do: raise(DamagedArchiveError.new("an archive entry is not a BLOB"))

    # the range of times every implementation can hold: ±8.64e15 ms
    if mtime > 8_640_000_000_000 or mtime < -8_640_000_000_000,
      do: raise(DamagedArchiveError.new("an archive entry has an invalid time"))

    case Bitwise.band(mode, 0xF000) do
      0x4000 -> [%{path: name, size: 0, read: nil}]
      0x8000 -> [%{path: name, size: size, read: fn -> sqlar_content!(conn, rowid, key, name, size) end}]
      _ -> []
    end
  end

  # The data of one row: by the rowid the listing read, so that a crafted
  # name column that compares without case cannot give one entry another's
  # data; in a table without rowid by the exact bytes of its name, where two
  # rows with that name are a damaged archive.
  defp sqlar_content!(conn, rowid, key, name, size) do
    rows =
      try do
        if rowid != nil and is_integer(key),
          do: archive_all!(conn, "SELECT data, typeof(data) FROM sqlar WHERE #{rowid} = ?", [key]),
          else: archive_all!(conn, "SELECT data, typeof(data) FROM sqlar WHERE name = ? COLLATE BINARY", [name])
      rescue
        e in Amqhora.SQLiteError -> raise DamagedArchiveError.new(e.message)
      end

    stored =
      case rows do
        [[data, "blob"]] -> data
        [[nil, "null"]] -> <<>>
        [_, _ | _] -> raise DamagedArchiveError.new("two archive entries have one name")
        _ -> raise DamagedArchiveError.new("an archive entry is not a BLOB")
      end

    # zlib-compressed unless it is as long as the file
    if byte_size(stored) == size, do: stored, else: Zip.inflate!(stored, size, 15)
  end
end

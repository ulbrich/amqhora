defmodule Amqhora.Zip do
  @moduledoc false
  # A small ZIP reader and writer for export and import: stored and
  # deflated entries, UTF-8 names, no ZIP64 and no encryption.
  #
  # The reader allows one layout only, so that every reader sees the same
  # entries: the end record (the last one in the file) has a comment that
  # reaches the end of the file, the directory ends where the end record
  # starts, and the first entry starts the file. Every error of the reader
  # is an Amqhora.DamagedArchiveError.

  import Bitwise

  alias Amqhora.{DamagedArchiveError, TooLargeForZipError}

  @local 0x04034B50
  @central 0x02014B50
  @end_record 0x06054B50
  @descriptor 0x08074B50
  @utf8_flag 0x800
  # the flags a local header must repeat: encrypted, data descriptor, UTF-8
  @same_flags 1 ||| 8 ||| @utf8_flag
  @stored 0
  @deflated 8
  # a field at its maximum means "see ZIP64"
  @max_size 0xFFFFFFFF
  @max_entries 0xFFFF
  @max_name 0xFFFF

  defstruct [:fd, :directory, :entries]

  # an entry: %{name (decoded path, "/" at the end removed for a folder),
  # raw_name, dir?, flags, method, crc, compressed, size, offset}

  defp damaged!(what), do: raise(DamagedArchiveError.new(what))

  # --- reading ---

  @doc "Opens a ZIP file and reads its directory; File.Error if it cannot be read."
  def open!(path) do
    fd = File.open!(path, [:read, :binary])

    try do
      {:ok, size} = :file.position(fd, :eof)
      {directory, entries} = read_directory!(fd, size)
      %__MODULE__{fd: fd, directory: directory, entries: entries}
    rescue
      e ->
        File.close(fd)
        reraise e, __STACKTRACE__
    end
  end

  def close(%__MODULE__{fd: fd}), do: File.close(fd)

  defp pread(_fd, at, n) when n <= 0 or at < 0, do: if(n == 0 and at >= 0, do: <<>>, else: nil)

  defp pread(fd, at, n) do
    case :file.pread(fd, at, n) do
      {:ok, data} -> data
      :eof -> <<>>
      {:error, reason} -> raise File.Error, reason: reason, action: "read", path: "the ZIP file"
    end
  end

  defp read_directory!(fd, size) do
    tail_length = min(size, 22 + 0xFFFF)
    tail = pread(fd, size - tail_length, tail_length) || <<>>

    end_at =
      tail
      |> :binary.matches(<<@end_record::little-32>>)
      |> Enum.map(&elem(&1, 0))
      |> Enum.filter(&(&1 <= byte_size(tail) - 22))
      |> List.last()

    if end_at == nil, do: damaged!("not a ZIP file")

    <<_::binary-size(^end_at), _sig::32, _disks::32, _here::16, count::little-16, dir_size::little-32,
      dir_start::little-32, comment::little-16, _::binary>> = tail

    if end_at + 22 + comment != byte_size(tail), do: damaged!("damaged ZIP end record")
    if dir_start + dir_size != size - tail_length + end_at, do: damaged!("the ZIP directory is out of range")
    dir = pread(fd, dir_start, dir_size)
    if dir == nil or byte_size(dir) != dir_size, do: damaged!("the ZIP directory is out of range")

    {records, rest, first} = records!(dir, count, [], dir_start)
    # the directory holds exactly the entries the end record counts
    if rest != <<>>, do: damaged!("the ZIP directory holds more than its entries")
    if count > 0 and first != 0, do: damaged!("the ZIP file has data before its first entry")
    {dir_start, Enum.map(records, &entry!/1)}
  end

  defp records!(dir, 0, acc, first), do: {Enum.reverse(acc), dir, first}

  defp records!(dir, n, acc, first) do
    case dir do
      <<@central::little-32, _made::16, _needed::16, flags::little-16, method::little-16, _time::16, _date::16,
        crc::little-32, compressed::little-32, size::little-32, name_length::little-16, extra_length::little-16,
        comment_length::little-16, _disk::16, _internal::16, _external::32, offset::little-32,
        name::binary-size(name_length), extra::binary-size(extra_length), _comment::binary-size(comment_length),
        rest::binary>> ->
        dir? = name_length > 0 and :binary.last(name) == ?/

        # a folder holds no data, and no reader may see a method it lacks
        if dir? and (method not in [@stored, @deflated] or compressed != 0 or size != 0),
          do: damaged!("a ZIP folder entry has data")

        r = %{
          raw_name: name,
          extra: extra,
          dir?: dir?,
          flags: flags,
          method: method,
          crc: crc,
          compressed: compressed,
          size: size,
          offset: offset
        }

        records!(rest, n - 1, [r | acc], min(first, offset))

      _ ->
        damaged!("damaged ZIP directory")
    end
  end

  # what an entry declares, checked before anything is read
  defp entry!(r) do
    if (r.flags &&& 1) != 0, do: damaged!("encrypted ZIP entries are not supported")

    if r.compressed == @max_size or r.size == @max_size or r.offset == @max_size or zip64_extra?(r.extra),
      do: damaged!("ZIP64 is not supported")

    name =
      cond do
        String.valid?(r.raw_name) -> r.raw_name
        (r.flags &&& @utf8_flag) != 0 -> damaged!("a ZIP entry name is not valid UTF-8 despite its flag")
        # without the flag: UTF-8 if it is valid (many tools omit the flag), else Latin-1
        true -> :unicode.characters_to_binary(r.raw_name, :latin1)
      end

    if r.dir? do
      Map.put(r, :name, binary_part(name, 0, byte_size(name) - 1))
    else
      if r.method not in [@stored, @deflated], do: damaged!("ZIP compression method #{r.method} is not supported")
      Map.put(r, :name, name)
    end
  end

  defp zip64_extra?(<<0x0001::little-16, _size::16, _::binary>>), do: true

  defp zip64_extra?(<<_tag::16, size::little-16, rest::binary>>) do
    skip = min(size, byte_size(rest))
    zip64_extra?(binary_part(rest, skip, byte_size(rest) - skip))
  end

  defp zip64_extra?(_), do: false

  @doc """
  Checks what the directory declares of each entry, before an import writes
  anything and after it checked its target: a stored entry as long as its
  content, data inside the file and before the directory, a CRC-32 of 0 only
  for empty content, a local header (and data descriptor) that repeats the
  directory, and no entry reaching into the next one.
  """
  def check!(%__MODULE__{fd: fd, directory: directory, entries: entries}) do
    for e <- entries, not e.dir? do
      if e.method == @stored and e.compressed != e.size,
        do: damaged!("a stored ZIP entry is not as long as its content")

      if e.offset + 30 + e.compressed > directory, do: damaged!("a ZIP entry is out of range")
      if e.crc == 0 and e.size > 0, do: damaged!("a ZIP entry has no CRC-32")
    end

    order = Enum.sort_by(entries, & &1.offset)
    nexts = Enum.map(tl(order ++ [nil]), fn n -> if n, do: n.offset, else: directory end)

    Enum.zip(order, nexts)
    |> Enum.each(fn {e, next} ->
      if local_end!(fd, e, next) > next, do: damaged!("a ZIP entry overlaps another")
    end)

    :ok
  end

  # where an entry ends: its local header, data and data descriptor
  defp local_end!(fd, e, limit) do
    h = pread(fd, e.offset, 30) || <<>>

    case h do
      <<@local::little-32, _needed::16, flags::little-16, method::little-16, _time::16, _date::16, crc::little-32,
        compressed::little-32, size::little-32, name_length::little-16, extra_length::little-16>> ->
        if (flags &&& @same_flags) != (e.flags &&& @same_flags) or method != e.method or
             name_length != byte_size(e.raw_name),
           do: differs!()

        if pread(fd, e.offset + 30, name_length) != e.raw_name, do: differs!()
        stop = e.offset + 30 + name_length + extra_length + e.compressed

        if (flags &&& 8) == 0 do
          if crc != e.crc or compressed != e.compressed or size != e.size, do: differs!()
          stop
        else
          # the descriptor, with or without its signature, repeats the directory
          if stop >= limit, do: differs!()
          d = pread(fd, stop, min(16, limit - stop)) || <<>>
          want = <<e.crc::little-32, e.compressed::little-32, e.size::little-32>>

          cond do
            match?(<<@descriptor::little-32, ^want::binary-size(12), _::binary>>, d) -> stop + 16
            match?(<<^want::binary-size(12), _::binary>>, d) -> stop + 12
            true -> differs!()
          end
        end

      _ ->
        damaged!("the local header of a ZIP entry was not found")
    end
  end

  defp differs!, do: damaged!("the local header of a ZIP entry differs from the directory")

  @doc """
  The content of a file entry, checked against its declared size and
  CRC-32; inflating stops as soon as it would be longer than declared.
  """
  def read!(%__MODULE__{fd: fd, directory: directory}, e) do
    header = pread(fd, e.offset, 30) || <<>>

    {name_length, extra_length} =
      case header do
        <<@local::little-32, _::binary-size(22), n::little-16, x::little-16>> -> {n, x}
        _ -> damaged!("the local header of a ZIP entry was not found")
      end

    if zip64_extra?(pread(fd, e.offset + 30 + name_length, extra_length) || <<>>),
      do: damaged!("ZIP64 is not supported")

    data_at = e.offset + 30 + name_length + extra_length
    if e.compressed > directory - data_at, do: damaged!("the ZIP entry is out of range")
    raw = pread(fd, data_at, e.compressed) || <<>>
    if byte_size(raw) != e.compressed, do: damaged!("the ZIP entry is cut off")
    content = if e.method == @deflated, do: inflate!(raw, e.size, -15), else: raw

    if byte_size(content) > e.size, do: damaged!("a ZIP entry is longer than it declares")
    if byte_size(content) != e.size or :erlang.crc32(content) != e.crc, do: damaged!("a ZIP entry is damaged")
    content
  end

  @doc """
  Inflates zlib data (window_bits 15) or raw deflate (-15) that should give
  exactly size bytes: damaged as soon as the output exceeds size, and if the
  stream is cut off, followed by more data, or damaged otherwise.
  """
  def inflate!(data, size, window_bits) do
    z = :zlib.open()

    try do
      # :error: data after the end of the stream is an error
      :ok = :zlib.inflateInit(z, window_bits, :error)
      out = inflate_loop(z, :zlib.safeInflate(z, data), [], 0, size)
      # data_error unless the stream ended
      :zlib.inflateEnd(z)
      out
    rescue
      ErlangError -> damaged!("damaged compressed data")
    after
      :zlib.close(z)
    end
  end

  defp inflate_loop(z, result, acc, total, size) do
    {status, out} =
      case result do
        {s, out} when s in [:continue, :finished] -> {s, out}
        _ -> damaged!("damaged compressed data")
      end

    total = total + IO.iodata_length(out)
    if total > size, do: damaged!("compressed data is longer than declared")
    acc = [acc | out]

    case status do
      :continue -> inflate_loop(z, :zlib.safeInflate(z, []), acc, total, size)
      :finished -> IO.iodata_to_binary(acc)
    end
  end

  # --- writing ---

  @doc """
  Writes a new ZIP file of items (%{id, path, modified (ms), size, content:
  nil for a folder or a function giving the content}). What needs ZIP64
  fails with Amqhora.TooLargeForZipError before anything is written; the
  file is created only if path does not exist, and removed on failure.
  """
  def write!(path, items) do
    if length(items) >= @max_entries, do: too_large!("#{length(items)} entries")

    directory =
      Enum.reduce(items, 0, fn item, acc ->
        if item.size >= @max_size, do: too_large!("an entry has #{item.size} bytes")
        name = byte_size(item.path) + if(item.content == nil, do: 1, else: 0)
        if name > @max_name, do: too_large!("a path is longer than #{@max_name} bytes")
        acc + 46 + name + 9
      end)

    if directory >= @max_size, do: too_large!("the directory is too large")

    file = File.open!(path, [:write, :exclusive, :binary, :raw])

    try do
      {central, offset} =
        Enum.reduce(items, {[], 0}, fn item, {central, offset} ->
          if offset >= @max_size, do: too_large!("the file grows beyond 4 GiB")
          {local, record} = entry_bytes(item, offset)
          :ok = :file.write(file, local)
          {[central | record], offset + IO.iodata_length(local)}
        end)

      if offset >= @max_size, do: too_large!("the file grows beyond 4 GiB")
      central = IO.iodata_to_binary(central)
      count = length(items)

      :ok =
        :file.write(file, [
          central,
          <<@end_record::little-32, 0::16, 0::16, count::little-16, count::little-16, byte_size(central)::little-32,
            offset::little-32, 0::16>>
        ])

      :ok = :file.sync(file)
      :ok = :file.close(file)
    rescue
      e ->
        :file.close(file)
        File.rm(path)
        reraise e, __STACKTRACE__
    end

    :ok
  end

  defp too_large!(what), do: raise(TooLargeForZipError, message: "amqhora: too large for a ZIP file: " <> what)

  # the local header with the data, and the central directory record
  defp entry_bytes(item, offset) do
    dir? = item.content == nil
    name = if dir?, do: item.path <> "/", else: item.path
    {date, time} = dos_time(item.modified)
    extra = timestamp_extra(item.modified)
    flags = if ascii?(name), do: 0, else: @utf8_flag

    {method, crc, size, data} =
      if dir? do
        {@stored, 0, 0, <<>>}
      else
        content = item.content.()
        if byte_size(content) != item.size, do: raise("the content of #{item.path} changed while it was written")
        deflated = if content == <<>>, do: nil, else: deflate(content)

        # deflated when that makes it smaller
        if deflated != nil and byte_size(deflated) < byte_size(content),
          do: {@deflated, :erlang.crc32(content), byte_size(content), deflated},
          else: {@stored, :erlang.crc32(content), byte_size(content), content}
      end

    compressed = byte_size(data)
    if compressed >= @max_size, do: too_large!("an entry is too large")
    common = <<flags::little-16, method::little-16, time::little-16, date::little-16>>
    sizes = <<crc::little-32, compressed::little-32, size::little-32>>
    lengths = <<byte_size(name)::little-16, byte_size(extra)::little-16>>
    mode = if dir?, do: 0o40755 <<< 16 ||| 0x10, else: 0o100644 <<< 16

    local = [<<@local::little-32, 20::little-16>>, common, sizes, lengths, name, extra, data]

    record = [
      <<@central::little-32, 0x031E::little-16, 20::little-16>>,
      common,
      sizes,
      lengths,
      <<0::16, 0::16, 0::16, mode::little-32, offset::little-32>>,
      name,
      extra
    ]

    {local, record}
  end

  defp deflate(content) do
    z = :zlib.open()

    try do
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      out = :zlib.deflate(z, content, :finish)
      :zlib.deflateEnd(z)
      IO.iodata_to_binary(out)
    after
      :zlib.close(z)
    end
  end

  defp ascii?(name), do: not Enum.any?(:binary.bin_to_list(name), &(&1 >= 0x80))

  # MS-DOS date and time of Unix milliseconds in UTC. MS-DOS holds the years
  # 1980 to 2107 only, so earlier times are its first moment and later ones
  # its last.
  @doc false
  def dos_time(ms) do
    secs = Integer.floor_div(ms, 1000)

    cond do
      # 1980-01-01
      secs < 315_532_800 ->
        {1 <<< 5 ||| 1, 0}

      # 2108-01-01
      secs >= 4_354_819_200 ->
        {127 <<< 9 ||| 12 <<< 5 ||| 31, 23 <<< 11 ||| 59 <<< 5 ||| 29}

      true ->
        {{y, mo, d}, {h, mi, s}} = :calendar.gregorian_seconds_to_datetime(secs + 62_167_219_200)
        {(y - 1980) <<< 9 ||| mo <<< 5 ||| d, h <<< 11 ||| mi <<< 5 ||| div(s, 2)}
    end
  end

  # the "extended timestamp" extra field (0x5455) with the Unix time; a time
  # outside 32 bits keeps its low 32 bits, as other ZIP writers do
  defp timestamp_extra(ms) do
    secs = Integer.floor_div(ms, 1000) &&& 0xFFFFFFFF
    <<0x5455::little-16, 5::little-16, 1, secs::little-32>>
  end
end

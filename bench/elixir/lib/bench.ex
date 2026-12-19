defmodule Bench do
  @moduledoc """
  Runs one workload of the Amqhora benchmark on the Elixir implementation
  and prints the result as one line of JSON. The protocol and the workloads
  are described in ../README.md; the other programs do exactly the same.

  The result is kept in the process dictionary of the calling process, which
  runs every workload: the timed operations, the checks and the dumps.
  """

  import Bitwise

  alias Amqhora.{Encryption, Exchange, ID, Maintenance, Signatures, Testing}

  # ---------------------------------------------------------------------------
  # Deterministic sources, identical in every language

  # "Amqhora"
  @seed 0x416D71686F7261
  # the fixed time of the clock, in Unix milliseconds
  @t0 1_700_000_000_000
  @media_type "application/octet-stream"
  @password "correct horse battery staple"
  @mask 0xFFFFFFFFFFFFFFFF

  defp splitmix(state) do
    state = state + 0x9E3779B97F4A7C15 &&& @mask
    z = bxor(state, state >>> 30) * 0xBF58476D1CE4E5B9 &&& @mask
    z = bxor(z, z >>> 27) * 0x94D049BB133111EB &&& @mask
    {bxor(z, z >>> 31), state}
  end

  # n SplitMix64 outputs of state, little-endian, and the state after them
  defp outputs(state, n) do
    {parts, state} =
      Enum.map_reduce(1..n//1, state, fn _, s ->
        {v, s} = splitmix(s)
        {<<v::little-64>>, s}
      end)

    {IO.iodata_to_binary(parts), state}
  end

  # size bytes of the stream seed ^ tag << 48 ^ i: SplitMix64 outputs, little-endian
  defp content(tag, i, size) do
    {bytes, _} = outputs(bxor(bxor(@seed, tag <<< 48), i), div(size + 7, 8))
    binary_part(bytes, 0, size)
  end

  # The sources a container is created and opened with: the clock, IDs
  # stream‖n (8 bytes each, big-endian, n from 1) and random bytes from one
  # SplitMix64 stream. They run in the container's process; the state of the
  # IDs and of the random bytes is shared, so that a container opened again
  # with the same sources goes on where the last one stopped, as in the other
  # programs.
  defp sources(stream, ms) do
    ids = :atomics.new(1, signed: false)
    rng = make_ref()
    :ets.insert(:bench_rng, {rng, bxor(@seed, 0xFFFF <<< 48), <<>>})

    [
      clock: fn -> ms end,
      ids: fn -> <<stream::64, :atomics.add_get(ids, 1, 1)::64>> end,
      random: fn n -> random(rng, n) end
    ]
  end

  defp random(rng, n) do
    [{^rng, state, buf}] = :ets.lookup(:bench_rng, rng)

    {buf, state} =
      if byte_size(buf) >= n do
        {buf, state}
      else
        {more, state} = outputs(state, div(n - byte_size(buf) + 7, 8))
        {buf <> more, state}
      end

    :ets.insert(:bench_rng, {rng, state, binary_part(buf, n, byte_size(buf) - n)})
    binary_part(buf, 0, n)
  end

  defp create(path, s), do: Testing.create!(path, s)
  defp open(path, s), do: Testing.open!(path, s)

  defp folder_name(i), do: "folder-" <> pad(i, 3)
  defp file_name(i), do: "file-" <> pad(i, 4) <> ".bin"
  defp pad(i, n), do: i |> Integer.to_string() |> String.pad_leading(n, "0")

  # ---------------------------------------------------------------------------
  # The result

  defp put(key, value), do: Process.put(key, value)
  defp get(key), do: Process.get(key)

  # n times the scale factor, rounded, at least min
  defp scaled(n, min), do: max(floor(n * get(:scale) + 0.5), min)

  # runs f, records it as a phase and returns its result
  defp timed(name, ops, bytes, f) do
    start = System.monotonic_time()
    result = f.()
    seconds = System.convert_time_unit(System.monotonic_time() - start, :native, :nanosecond) / 1.0e9
    phase = %{"name" => name, "seconds" => seconds, "ops" => ops}
    phase = if bytes != 0, do: Map.put(phase, "bytes", bytes), else: phase
    put(:phases, [phase | get(:phases)])
    result
  end

  defp check(text), do: put(:check, [text | get(:check)])

  defp size(name, path), do: put(:sizes, Map.put(get(:sizes), name, File.stat!(path).size))

  defp path(name), do: Path.join(get(:dir), name)

  defp take_dump(name, c) do
    if get(:dump), do: put(:dumps, Map.put(get(:dumps), name, Testing.dump!(c)))
  end

  defp hash_all(parts) do
    parts
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # ---------------------------------------------------------------------------
  # Workloads

  # n files of 4 KiB with one version each: in the root, or in folders of 100
  # if folders is set. Returns the files and versions.
  defp fill_files(c, n, folders) do
    {pairs, _} =
      Enum.map_reduce(0..(n - 1)//1, ID.root(), fn i, parent ->
        parent =
          if folders and rem(i, 100) == 0,
            do: Amqhora.create_folder!(c, ID.root(), folder_name(div(i, 100))),
            else: parent

        f = Amqhora.create_file!(c, parent, file_name(i))
        v = Amqhora.write!(c, f, content(1, i, 4096), media_type: @media_type)
        {{f, v}, parent}
      end)

    Enum.unzip(pairs)
  end

  defp workload("tree") do
    path = path("tree.amqhora")
    c = create(path, sources(1, @t0))
    folders = scaled(100, 1)

    timed("create", folders * 100, 0, fn ->
      for f <- 0..(folders - 1)//1 do
        id = Amqhora.create_folder!(c, ID.root(), folder_name(f))
        for j <- 0..98, do: Amqhora.create_file!(c, id, file_name(j))
      end
    end)

    take_dump("tree", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("small-writes") do
    path = path("small.amqhora")
    c = create(path, sources(1, @t0))
    n = scaled(1000, 1)

    {files, data} =
      Enum.unzip(for i <- 0..(n - 1)//1, do: {Amqhora.create_file!(c, ID.root(), file_name(i)), content(1, i, 4096)})

    timed("write", n, n * 4096, fn ->
      Enum.zip_with(files, data, fn f, d -> Amqhora.write!(c, f, d, media_type: @media_type) end)
    end)

    take_dump("small", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("history") do
    path = path("history.amqhora")
    c = create(path, sources(1, @t0))
    f = Amqhora.create_file!(c, ID.root(), "history.bin")
    Amqhora.set_keep_copies!(c, f, 10)
    n = scaled(500, 12)
    data = for i <- 0..(n - 1)//1, do: content(3, i, 16384)

    timed("write", n, n * 16384, fn ->
      Enum.each(data, &Amqhora.write!(c, f, &1, media_type: @media_type))
    end)

    check("versions=#{length(Amqhora.versions!(c, f))}")
    take_dump("history", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("large") do
    path = path("large.amqhora")
    c = create(path, sources(1, @t0))
    mib = scaled(256, 1)
    block = content(4, 0, 1 <<< 20)
    total = mib <<< 20
    f = Amqhora.create_file!(c, ID.root(), "large.bin")
    # the block mib times, in pieces of 64 KiB
    pieces = Stream.flat_map(1..mib, fn _ -> for k <- 0..15, do: binary_part(block, k <<< 16, 1 <<< 16) end)
    timed("write", 1, total, fn -> Amqhora.write!(c, f, {:stream, pieces}, media_type: @media_type) end)

    read =
      timed("read", 1, total, fn ->
        c |> Amqhora.stream!(f) |> Enum.reduce(0, &(byte_size(&1) + &2))
      end)

    check("read_bytes=#{read}")
    take_dump("large", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("reads") do
    path = path("reads.amqhora")
    c = create(path, sources(1, @t0))
    n = scaled(1000, 1)
    {files, _} = fill_files(c, n, false)

    got =
      timed("read", 3 * n, 3 * n * 4096, fn ->
        for _pass <- 1..3, f <- files, do: Amqhora.read!(c, f)
      end)

    check("read=#{hash_all(got)}")
    take_dump("reads", c)
    :ok = Amqhora.close(c)
  end

  defp workload("encryption") do
    path = path("encryption.amqhora")
    c = create(path, sources(1, @t0))
    Encryption.add_key!(c, raw_key(), "bench")
    n = scaled(1000, 1)
    data = for i <- 0..(n - 1)//1, do: content(1, i, 4096)

    files =
      timed("write", n, n * 4096, fn ->
        Enum.with_index(data, fn d, i ->
          f = Amqhora.create_file!(c, ID.root(), file_name(i), sealed_name: true)
          Amqhora.write!(c, f, d, media_type: @media_type, sealing: :sealed)
          f
        end)
      end)

    got = timed("read", n, n * 4096, fn -> Enum.map(files, &Amqhora.read!(c, &1)) end)
    check("read=#{hash_all(got)}")
    take_dump("encryption", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("unlock") do
    path = path("unlock.amqhora")
    s = sources(1, @t0)
    c = create(path, s)
    Encryption.add_password!(c, @password, "bench")
    :ok = Amqhora.close(c)
    c = open(path, s)
    timed("unlock", 1, 0, fn -> Encryption.unlock!(c, @password) end)
    check("unlocked=#{Encryption.unlocked?(c)}")
    take_dump("unlock", c)
    :ok = Amqhora.close(c)
  end

  defp workload("seal") do
    path = path("seal.amqhora")
    c = create(path, sources(1, @t0))
    n = scaled(1000, 1)
    fill_files(c, n, false)
    Encryption.add_key!(c, raw_key(), "bench")
    timed("seal", 1, n * 4096, fn -> Encryption.seal!(c, ID.root()) end)
    take_dump("seal", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("signatures") do
    path = path("signatures.amqhora")
    c = create(path, sources(1, @t0))
    n = scaled(1000, 1)
    {files, versions} = fill_files(c, n, false)
    key = :binary.list_to_bin(Enum.to_list(0..31))

    sigs =
      timed("sign", n, 0, fn ->
        Enum.zip_with(files, versions, &Signatures.sign_version!(c, &1, &2, key, "Bench Signer"))
      end)

    valid = timed("verify", n, 0, fn -> Enum.count(sigs, &(Signatures.verify!(c, &1) == :valid)) end)
    check("valid=#{valid}")
    take_dump("signatures", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("exchange") do
    path = path("source.amqhora")
    c = create(path, sources(1, @t0))
    n = scaled(1000, 1)
    fill_files(c, n, true)

    [{"zip", :zip, "export.zip"}, {"sqlar", :sqlar, "export.sqlar"}, {"folder", :folder, "export"}]
    |> Enum.with_index()
    |> Enum.each(fn {{name, format, file}, k} ->
      out = path(file)
      exported = timed("export-" <> name, n, n * 4096, fn -> Exchange.export_to!(c, out, format, ID.root()) end)
      if format != :folder, do: size(name, out)
      d = create(path("import-" <> name <> ".amqhora"), sources(10 + k, @t0))
      imported = timed("import-" <> name, n, n * 4096, fn -> Exchange.import_from!(d, out, format, ID.root()) end)
      check("#{name}=#{exported}/#{imported}")
      take_dump("import-" <> name, d)
      :ok = Amqhora.close(d)
    end)

    :ok = Amqhora.close(c)
  end

  defp workload("merge") do
    base = path("base.amqhora")
    c = create(base, sources(1, @t0))
    n = scaled(2000, 4)
    changed = scaled(500, 1)
    renamed = scaled(100, 1)
    {files, _} = fill_files(c, n, true)
    files = List.to_tuple(files)
    :ok = Amqhora.close(c)
    {path_a, path_b} = {path("a.amqhora"), path("b.amqhora")}
    File.cp!(base, path_a)
    File.cp!(base, path_b)

    edit = fn path, stream, ms, from, suffix ->
      c = open(path, sources(stream, ms))

      for i <- from..(from + changed - 1)//1 do
        Amqhora.write!(c, elem(files, i), content(2, i, 4096), media_type: @media_type)
      end

      start = 2 * changed + div(from, changed) * renamed

      for i <- start..(start + renamed - 1)//1 do
        Amqhora.rename!(c, elem(files, i), "file-#{pad(i, 4)}-#{suffix}.bin")
      end

      c
    end

    a = edit.(path_a, 2, @t0 + 1000, 0, "a")
    b = edit.(path_b, 3, @t0 + 2000, changed, "b")
    conflicts = timed("merge", 1, 0, fn -> Amqhora.merge!(a, b) end)
    check("conflicts=#{length(conflicts)}")
    take_dump("merged", a)
    :ok = Amqhora.close(a)
    :ok = Amqhora.close(b)
    size("container", path_a)
  end

  defp workload("open") do
    path = path("open.amqhora")
    s = sources(1, @t0)
    c = create(path, s)
    folders = scaled(100, 1)
    versions = scaled(1000, 1)

    Enum.reduce(0..(folders - 1)//1, 0, fn f, written ->
      id = Amqhora.create_folder!(c, ID.root(), folder_name(f))

      Enum.reduce(0..98, written, fn j, written ->
        file = Amqhora.create_file!(c, id, file_name(j))

        if written < versions do
          Amqhora.write!(c, file, content(1, written, 4096), media_type: @media_type)
          written + 1
        else
          written
        end
      end)
    end)

    :ok = Amqhora.close(c)
    times = 20
    timed("open", times, 0, fn -> for _ <- 1..times, do: :ok = Amqhora.close(open(path, s)) end)
    c = open(path, s)
    take_dump("open", c)
    :ok = Amqhora.close(c)
    size("container", path)
  end

  defp workload("check") do
    path = path("check.amqhora")
    c = create(path, sources(1, @t0))
    n = scaled(1000, 1)
    fill_files(c, n, false)
    problems = timed("check", 1, n * 4096, fn -> Maintenance.check!(c, content: true) end)
    check("problems=#{length(problems)}")
    take_dump("check", c)
    :ok = Amqhora.close(c)
  end

  defp workload(name) do
    IO.puts(:stderr, "bench: unknown workload #{inspect(name)}")
    System.halt(2)
  end

  defp raw_key, do: content(5, 0, 32)

  # ---------------------------------------------------------------------------

  @doc "Runs the workload of the command line: [-scale f] [-dump file] <workload> <empty folder>."
  def main(argv) do
    {scale, dump, rest} = parse(argv, 1.0, nil, [])

    case rest do
      [workload, dir] ->
        {:ok, _} = Application.ensure_all_started(:amqhora_bench)
        :ets.new(:bench_rng, [:named_table, :public])
        for {k, v} <- [scale: scale, dump: dump, dir: dir, phases: [], sizes: %{}, check: [], dumps: %{}], do: put(k, v)
        workload(workload)
        if dump, do: File.write!(dump, JSON.encode!(get(:dumps)))

        result = %{
          "lang" => "elixir",
          "workload" => workload,
          "scale" => scale,
          "phases" => Enum.reverse(get(:phases)),
          "sizes" => get(:sizes),
          "check" => Enum.reverse(get(:check))
        }

        IO.puts(JSON.encode!(result))

      _ ->
        usage()
    end
  end

  defp parse(["-scale", s | rest], _, dump, acc) do
    case Float.parse(s) do
      {scale, ""} -> parse(rest, scale, dump, acc)
      _ -> usage()
    end
  end

  defp parse(["-dump", file | rest], scale, _, acc), do: parse(rest, scale, file, acc)
  defp parse([arg | rest], scale, dump, acc), do: parse(rest, scale, dump, [arg | acc])
  defp parse([], scale, dump, acc), do: {scale, dump, Enum.reverse(acc)}

  defp usage do
    IO.puts(:stderr, "usage: bench [-scale f] [-dump file] <workload> <empty folder>")
    System.halt(2)
  end
end

defmodule Amqhora.StreamWrite do
  @moduledoc false
  # The caller's side of a streamed write (write/4 and create_file/4 with
  # content that is not a binary): the first run of the checks and the
  # stage in the container's process, then the source read in the caller's
  # process in chunks of the container's chunk size, each chunk staged by
  # its own call, so that other operations run in between and the content
  # is never in memory as a whole; then the second run of the checks and
  # the write in one call. The stage is dropped in every case.

  alias Amqhora.{Container, Staging}

  # errors of a source that the write returns as its own: those of this
  # library (a stream of Amqhora.stream/3, for instance) and of File
  @returned [
    Amqhora.Error,
    Amqhora.ContentChangedError,
    Amqhora.ClosedError,
    Amqhora.SQLiteError,
    File.Error
  ]

  @doc false
  # The content of a write: {:memory, binary} or {:pieces, fun}, fun of the
  # chunk size giving an enumerable of binaries (or iodata).
  def source!(content) when is_binary(content), do: {:memory, content}
  def source!({:stream, enum}), do: {:pieces, fn _size -> enum end}
  def source!({:file, path}) when is_binary(path), do: {:pieces, &File.stream!(path, &1)}
  def source!({:io, device}) when is_pid(device) or is_atom(device), do: {:pieces, &IO.binstream(device, &1)}

  def source!(content) do
    raise ArgumentError,
          "content must be a binary, {:stream, enumerable}, {:file, path} or {:io, device}, not #{inspect(content)}"
  end

  @doc false
  # Runs a streamed write: begin(st, caller) in the container's process
  # returns the write's state with :stage and :chunk_size; pieces is the
  # source's function; finish(st, w) makes the version.
  def run(c, begin, pieces, finish) do
    caller = self()

    with {:ok, w} <- Container.run(c, &begin.(&1, caller)) do
      try do
        with :ok <- stage(c, w.stage, pieces.(w.chunk_size), w.chunk_size) do
          Container.run(c, &finish.(&1, w))
        end
      after
        Container.run(c, &Staging.drop(&1, w.stage))
      end
    end
  end

  defp stage(c, id, enum, size) do
    enum
    |> rechunk(size)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      case Container.run(c, &Staging.add(&1, id, chunk)) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  rescue
    e in @returned -> {:error, e}
  end

  # pieces of any size as chunks of size bytes, the last one shorter
  defp rechunk(enum, size) do
    Stream.transform(
      enum,
      fn -> {[], 0} end,
      fn piece, {pending, n} ->
        piece = binary!(piece)
        n = n + byte_size(piece)

        if n < size do
          {[], {[pending | piece], n}}
        else
          split(IO.iodata_to_binary([pending | piece]), size, [])
        end
      end,
      fn
        {_, 0} = acc -> {[], acc}
        {pending, _} -> {[IO.iodata_to_binary(pending)], {[], 0}}
      end,
      fn _ -> :ok end
    )
  end

  defp split(data, size, out) when byte_size(data) < size, do: {Enum.reverse(out), {[data], byte_size(data)}}

  defp split(data, size, out) do
    <<chunk::binary-size(^size), rest::binary>> = data
    split(rest, size, [chunk | out])
  end

  defp binary!(piece) when is_binary(piece), do: piece

  defp binary!(piece) when is_list(piece) do
    IO.iodata_to_binary(piece)
  rescue
    ArgumentError -> raise ArgumentError, "a piece of content is not iodata: #{inspect(piece)}"
  end

  defp binary!(piece), do: raise(ArgumentError, "a piece of content is not a binary: #{inspect(piece)}")
end

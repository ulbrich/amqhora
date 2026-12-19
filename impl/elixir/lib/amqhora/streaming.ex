defmodule Amqhora.ContentChangedError do
  @moduledoc """
  The content a stream of `Amqhora.stream/3` read went while it read:
  sealing, rekeying or collecting garbage after a change replaced or removed
  it. The container is fine; open a new stream to read what is there now.
  """
  defexception message: "amqhora: the content changed while it was read"
end

defmodule Amqhora.Streaming do
  @moduledoc false
  # Reading content one chunk at a time (Go's OpenReader): each chunk in its
  # own read transaction in the container's process, so that other
  # operations can run between them and a large file never has to fit in
  # memory. A whole read checks the hash at the end.

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{Container, Content, DB, Sealing, State}

  def open(c, file, opts) do
    version = Keyword.get(opts, :version)
    start = Keyword.get(opts, :start, 0)
    stop = Keyword.get(opts, :end)

    with {:ok, r} <- Container.run(c, &prepare(&1, file, version, start, stop)) do
      {:ok, stream(c, r)}
    end
  end

  defp prepare(st, file, version, start, stop) do
    State.read(st, fn ->
      n = Content.file!(st, file)

      case version || n.head do
        nil ->
          if start != 0, do: raise(ArgumentError, "start #{start} is not 0 for a file without content")
          if stop not in [nil, 0], do: raise(ArgumentError, "end #{stop} is not 0 for a file without content")
          nil

        id ->
          v = Content.version_of!(st, n, id)
          {hash, sealed} = Content.blob_of!(st, v)
          stop = stop || v.size

          if start < 0 or start > v.size,
            do: raise(ArgumentError, "start #{start} is not between 0 and #{v.size}")

          if stop < start or stop > v.size,
            do: raise(ArgumentError, "end #{stop} is not between #{start} and #{v.size}")

          sizes =
            for [seq, size] <-
                  DB.all!(st.conn, "SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [{:blob, hash}]),
                do: chunk_size!(seq, size)

          # only a whole read checks the hash, with a hash state of its own
          # for each enumeration (see init/1)
          hashing =
            cond do
              start != 0 or stop != v.size -> nil
              sealed -> {:hmac, State.key().content}
              true -> :sha256
            end

          %{hash: hash, sealed: sealed, size: v.size, sizes: sizes, start: start, stop: stop, hashing: hashing}
      end
    end)
  end

  defp chunk_size!(seq, size) do
    Amqhora.Domain.chunk!(seq, size)
    size
  end

  defp stream(_c, nil), do: []

  defp stream(c, r) do
    Stream.unfold(%{r | sizes: Enum.with_index(r.sizes)} |> Map.put(:offset, 0), &next(c, init(&1)))
  end

  defp init(%{hashing: {:hmac, key}} = r), do: %{r | hashing: :crypto.mac_init(:hmac, :sha256, key)}
  defp init(%{hashing: :sha256} = r), do: %{r | hashing: :crypto.hash_init(:sha256)}
  defp init(r), do: r

  defp next(_c, :done), do: nil

  defp next(c, %{sizes: [{size, seq} | rest]} = r) when r.hashing != nil or r.offset < r.stop do
    chunk_end = r.offset + size

    if chunk_end > r.start and r.offset < r.stop do
      data = chunk!(c, r, seq, size)
      hashing = update(r, data)
      from = max(r.start - r.offset, 0)
      to = min(r.stop - r.offset, size)
      {binary_part(data, from, to - from), %{r | sizes: rest, offset: chunk_end, hashing: hashing}}
    else
      next(c, %{r | sizes: rest, offset: chunk_end})
    end
  end

  defp next(_c, r) do
    finish!(r)
    nil
  end

  defp update(%{hashing: nil}, _data), do: nil
  defp update(%{sealed: true, hashing: h}, data), do: :crypto.mac_update(h, data)
  defp update(%{hashing: h}, data), do: :crypto.hash_update(h, data)

  defp finish!(%{hashing: nil}), do: :ok

  defp finish!(r) do
    sum = if r.sealed, do: :crypto.mac_final(r.hashing), else: :crypto.hash_final(r.hashing)

    if r.offset != r.size or sum != r.hash do
      raise Amqhora.Error,
        code: :corrupt,
        message: "content #{Base.encode16(r.hash, case: :lower)} does not match its hash"
    end
  end

  # one chunk in one read transaction, so that the chunk and the check
  # whether its blob is still there see one state
  defp chunk!(c, r, seq, size) do
    result =
      Container.run(c, fn st ->
        State.read(st, fn ->
          case DB.one!(st.conn, "SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", [{:blob, r.hash}, seq]) do
            nil ->
              if DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", [{:blob, r.hash}]),
                do: fail!(:corrupt, "chunk #{seq} is missing"),
                else: :changed

            [data] ->
              data =
                if r.sealed do
                  if State.key() == nil, do: fail!(:locked, "the container is locked")
                  Sealing.open_chunk!(r.hash, seq, data)
                else
                  data
                end

              ensure!(byte_size(data) == size, :corrupt, "chunk #{seq} is damaged")
              data
          end
        end)
      end)

    case result do
      {:ok, :changed} -> raise Amqhora.ContentChangedError
      {:ok, data} -> data
      {:error, e} -> raise e
    end
  end
end

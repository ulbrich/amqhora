defmodule Amqhora.Staging do
  @moduledoc false
  # Content of a streamed write, staged in the temporary table
  # temp.amqhora_stage of the container's connection between the two runs
  # of the write's checks, so that the source is read without holding the
  # content in memory and without a transaction open while it is read.
  #
  # Runs in the container's process; each stage's state is in its process
  # dictionary, so that neither the hash state nor a key leaves it. Sealed
  # content is hashed with the content key of the data key at the start of
  # the write and staged sealed with a throw-away key from :crypto (a
  # temporary table can reach the disk), never with the container's random
  # source: the key and its ciphertexts never reach the file, so they are
  # no draws of the operation. The staging key seals for one stage only, so
  # a counter is a safe nonce.
  #
  # Each stage monitors the process that writes; if that process ends
  # before it dropped the stage, the container drops it (abandoned/2).

  alias Amqhora.{Crypto, DB, State}

  @table "temp.amqhora_stage"

  @doc false
  # A new stage for content sealed or not; returns its ID.
  def begin(st, sealed, caller) do
    DB.exec!(
      st.conn,
      "CREATE TEMP TABLE IF NOT EXISTS amqhora_stage (stage INTEGER NOT NULL, seq INTEGER NOT NULL, " <>
        "data BLOB NOT NULL, PRIMARY KEY (stage, seq))"
    )

    id = Process.get(:amqhora_stages, 0) + 1
    Process.put(:amqhora_stages, id)
    key = if sealed, do: State.key()

    Process.put({:amqhora_stage, id}, %{
      sealed: sealed,
      key_id: key && key.key_id,
      hashing: if(sealed, do: :crypto.mac_init(:hmac, :sha256, key.content), else: :crypto.hash_init(:sha256)),
      throw_away: if(sealed, do: :crypto.strong_rand_bytes(32)),
      count: 0,
      size: 0,
      monitor: Process.monitor(caller)
    })

    id
  end

  @doc false
  # Adds the next chunk of the content.
  def add(st, id, chunk) do
    s = Process.get({:amqhora_stage, id}) || raise "amqhora: internal error: no stage #{id}"
    hashing = update(s, chunk)
    data = if s.throw_away, do: Crypto.xchacha_seal(s.throw_away, nonce(s.count), chunk, ""), else: chunk
    DB.run!(st.conn, "INSERT INTO #{@table} (stage, seq, data) VALUES (?, ?, ?)", [id, s.count, {:blob, data}])
    Process.put({:amqhora_stage, id}, %{s | hashing: hashing, count: s.count + 1, size: s.size + byte_size(chunk)})
    :ok
  end

  defp update(%{sealed: true, hashing: h}, chunk), do: :crypto.mac_update(h, chunk)
  defp update(%{hashing: h}, chunk), do: :crypto.hash_update(h, chunk)

  defp nonce(seq), do: <<0::128, seq::64>>

  @doc false
  # The staged content as the source of a version (Amqhora.Content): its
  # size and the stage, with the hash.
  def source(id) do
    s = Process.get({:amqhora_stage, id}) || raise "amqhora: internal error: no stage #{id}"
    sum = if s.sealed, do: :crypto.mac_final(s.hashing), else: :crypto.hash_final(s.hashing)

    %{
      size: s.size,
      staged: %{id: id, count: s.count, sum: sum, sealed: s.sealed, key_id: s.key_id, throw_away: s.throw_away}
    }
  end

  @doc false
  # The hash of staged content stored sealed or not: LOCKED if the data key
  # changed since the content was staged, also from none to one.
  def hash!(staged, sealed) do
    key = State.key()

    cond do
      sealed != staged.sealed -> raise "amqhora: internal error: content staged in the other form"
      sealed and (key == nil or key.key_id != staged.key_id) -> State.fail!(:locked, "the data key changed")
      true -> staged.sum
    end
  end

  @doc false
  # The plain chunks of staged content, read one at a time.
  def chunks(st, staged) do
    Stream.map(0..(staged.count - 1)//1, fn seq ->
      [data] = DB.one!(st.conn, "SELECT data FROM #{@table} WHERE stage = ? AND seq = ?", [staged.id, seq])

      if staged.throw_away do
        case Crypto.xchacha_open(staged.throw_away, nonce(seq), data, "") do
          {:ok, plain} -> plain
          :error -> raise "amqhora: internal error: staged chunk #{seq} does not open"
        end
      else
        data
      end
    end)
  end

  @doc false
  # Removes a stage; an error is ignored: the write has committed or failed
  # with its own error by then, and the temporary table goes with the
  # connection.
  def drop(st, id) do
    case Process.delete({:amqhora_stage, id}) do
      nil -> :ok
      s -> Process.demonitor(s.monitor, [:flush])
    end

    try do
      DB.run!(st.conn, "DELETE FROM #{@table} WHERE stage = ?", [id])
    rescue
      _ in Amqhora.SQLiteError -> :ok
    end

    :ok
  end

  @doc false
  # The process that wrote the stage with monitor ref ended: drops it.
  def abandoned(st, ref) do
    for {{:amqhora_stage, id}, %{monitor: ^ref}} <- Process.get(), do: drop(st, id)
    :ok
  end
end

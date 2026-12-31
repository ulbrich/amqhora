defmodule Amqhora.Keys do
  @moduledoc false
  # The data key and sealed values (SPECIFICATION 2.11): a sealed value is
  # the format version 0x01, the 16-byte key_id, a 24-byte nonce, then the
  # XChaCha20-Poly1305 ciphertext with its tag. The associated data is the
  # first 17 bytes, then the column, a zero byte and the row (context/2).

  alias Amqhora.{Crypto, State}

  defstruct [:key_id, :key, :seal, :name, :content]

  @type t :: %__MODULE__{}

  @version 1
  @overhead 1 + 16 + 24 + 16
  @data_key_size 32

  def overhead, do: @overhead
  def header_size, do: 1 + 16

  @doc "The first bytes of every value sealed with a data key."
  def header(%__MODULE__{key_id: <<_::128>> = key_id}), do: <<@version, key_id::binary>>

  def data_key_size, do: @data_key_size

  @doc "The data key with the keys HKDF derives from it."
  def data_key(<<_::128>> = key_id, <<_::256>> = key) do
    derive = &Crypto.hkdf(key, "", "amqhora/1 " <> &1, 32)
    %__MODULE__{key_id: key_id, key: key, seal: derive.("seal"), name: derive.("name"), content: derive.("content")}
  end

  @doc "The place a value is sealed for: the column, a zero byte, the row's bytes."
  def context(column, rows), do: IO.iodata_to_binary([column, 0 | rows])

  @doc "Seals plain with key and nonce for context."
  def seal_with(key, <<_::128>> = key_id, <<_::192>> = nonce, context, plain) do
    header = <<@version, key_id::binary>>
    header <> nonce <> Crypto.xchacha_seal(key, nonce, plain, header <> context)
  end

  @doc "Opens a sealed value: {:ok, plain}, or :error if it is damaged or sealed with another key or for another place."
  def open_with(key, key_id, context, sealed) do
    case sealed do
      <<@version, ^key_id::binary-16, nonce::binary-24, rest::binary>> when byte_size(rest) >= 16 ->
        Crypto.xchacha_open(key, nonce, rest, <<@version, key_id::binary>> <> context)

      _ ->
        :error
    end
  end

  @doc "Seals with the data key and a nonce of the container's random source; the caller has checked the key."
  def seal(st, context, plain) do
    %__MODULE__{} = key = State.key()
    seal_with(key.seal, key.key_id, State.random(st, 24), context, plain)
  end

  @doc "Opens a value sealed with the data key (key, default the container's): LOCKED without it, CORRUPT if it does not open."
  def open!(context, sealed, key \\ State.key()) do
    if key == nil, do: State.fail!(:locked, "the container is locked")

    case open_with(key.seal, key.key_id, context, sealed) do
      {:ok, plain} -> plain
      :error -> State.fail!(:corrupt, "a sealed value does not open")
    end
  end

  @doc "Opens sealed text: CORRUPT if it does not open or is not valid UTF-8."
  def open_text!(context, sealed, key \\ State.key()) do
    plain = open!(context, sealed, key)
    State.ensure!(String.valid?(plain), :corrupt, "sealed text is not valid UTF-8")
    plain
  end

  def be32(n), do: <<n::32>>
  def be64(n), do: <<n::64>>
end

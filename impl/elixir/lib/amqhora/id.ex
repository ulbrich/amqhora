defmodule Amqhora.ID do
  @moduledoc """
  IDs of nodes, versions, signatures and key wrappings: 16 bytes, UUIDv7 by
  default. The API takes and returns them as 16-byte binaries; `parse/1` and
  `to_string/1` convert from and to the UUID form, `hex/1` gives the 32 hex
  digits the conformance tests use. The root's ID is the nil UUID.
  """

  import Bitwise, only: [<<<: 2, |||: 2]

  @type t :: <<_::128>>

  @root <<0::128>>

  @doc "The root folder's ID, the nil UUID."
  @spec root() :: t()
  def root, do: @root

  @doc "Whether id is the root's."
  @spec root?(t()) :: boolean()
  def root?(id), do: id == @root

  @doc "Parses a UUID: 36 characters with dashes, or 32 hex digits, any case."
  @spec parse(String.t()) :: {:ok, t()} | :error
  def parse(<<a::binary-8, ?-, b::binary-4, ?-, c::binary-4, ?-, d::binary-4, ?-, e::binary-12>>),
    do: parse(a <> b <> c <> d <> e)

  def parse(<<hex::binary-32>>) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, id} -> {:ok, id}
      :error -> :error
    end
  end

  def parse(_), do: :error

  @doc "Parses a UUID; raises `ArgumentError` if it is not one."
  @spec parse!(String.t()) :: t()
  def parse!(text) do
    case parse(text) do
      {:ok, id} -> id
      :error -> raise ArgumentError, "not a UUID: #{inspect(text)}"
    end
  end

  @doc "The UUID form, lowercase with dashes."
  @spec to_string(t()) :: String.t()
  def to_string(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>) do
    Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))
  end

  @doc "32 lowercase hex digits."
  @spec hex(t()) :: String.t()
  def hex(<<_::128>> = id), do: Base.encode16(id, case: :lower)

  @doc false
  # A new UUIDv7 for the time ms, after last (monotonic within a source).
  @spec uuid_v7(integer(), t() | nil) :: t()
  def uuid_v7(ms, last) do
    <<a::12, b::62, _::6>> = :crypto.strong_rand_bytes(10)
    id = <<ms::48, 7::4, a::12, 2::2, b::62>>
    if last != nil and id <= last, do: next(last), else: id
  end

  # the next ID after id: one more in the bits that are neither the version
  # nor the variant (whatever they hold), carrying into the timestamp and
  # wrapping at the end, as Go's ID.next
  defp next(<<ms::48, version::4, a::12, variant::2, b::62>>) do
    <<ms::48, a::12, b::62>> = <<(ms <<< 74 ||| a <<< 62 ||| b) + 1::122>>
    <<ms::48, version::4, a::12, variant::2, b::62>>
  end
end

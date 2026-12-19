defmodule Amqhora.Validation do
  @moduledoc """
  Limits and valid values of the format (SPECIFICATION 2.2, R13). Names are
  bytes: never normalised, trimmed or case-folded.
  """

  @max_name_bytes 255
  @max_media_type_bytes 255

  @doc false
  def max_comment_bytes, do: 65_536
  @doc false
  def max_created_by_bytes, do: 1024
  @doc false
  def max_property_key_bytes, do: 255
  @doc false
  def max_property_value_bytes, do: 65_536
  @doc false
  def max_version_bytes, do: 255
  @doc "How many levels below the root a node may be."
  def max_depth, do: 255

  @doc """
  Whether a name is valid (SPECIFICATION 2.2): 1 to 255 bytes of UTF-8, no
  `/`, no control characters (U+0000 to U+001F, U+007F), not `.` or `..`.
  """
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name) when is_binary(name) do
    byte_size(name) in 1..@max_name_bytes and name not in [".", ".."] and String.valid?(name) and
      not plain_bytes_invalid?(name)
  end

  def valid_name?(_), do: false

  defp plain_bytes_invalid?(<<>>), do: false
  defp plain_bytes_invalid?(<<?/, _::binary>>), do: true
  defp plain_bytes_invalid?(<<c, _::binary>>) when c < 0x20 or c == 0x7F, do: true
  defp plain_bytes_invalid?(<<_, rest::binary>>), do: plain_bytes_invalid?(rest)

  @doc """
  Whether text is a media type such as `text/plain; charset=utf-8`: at most
  255 bytes, a type and a subtype of letters, digits and `!#$&^_.+-`
  (each starting with a letter or digit), then any printable ASCII.
  """
  @spec valid_media_type?(term()) :: boolean()
  def valid_media_type?(text) when is_binary(text) and byte_size(text) <= @max_media_type_bytes do
    {main, params} =
      case :binary.split(text, ";") do
        [main, params] -> {main, params}
        [main] -> {main, ""}
      end

    case :binary.split(main, "/") do
      [type, sub] -> token?(type) and token?(sub) and printable?(params)
      _ -> false
    end
  end

  def valid_media_type?(_), do: false

  defp token?(<<first, rest::binary>>), do: alnum?(first) and token_rest?(rest)
  defp token?(_), do: false

  defp token_rest?(<<>>), do: true

  defp token_rest?(<<c, rest::binary>>),
    do: (alnum?(c) or c in ~c"!#$&^_.+-") and token_rest?(rest)

  defp alnum?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9

  defp printable?(<<>>), do: true
  defp printable?(<<c, rest::binary>>) when c in 0x20..0x7E, do: printable?(rest)
  defp printable?(_), do: false

  @doc false
  # Text of at most max bytes that is valid UTF-8 (INVALID_TEXT otherwise).
  def valid_text?(nil, _max), do: true
  def valid_text?(text, max) when is_binary(text), do: byte_size(text) <= max and String.valid?(text)
  def valid_text?(_, _), do: false
end

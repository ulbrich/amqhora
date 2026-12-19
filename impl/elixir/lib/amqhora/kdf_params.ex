defmodule Amqhora.KdfParams do
  @moduledoc false
  # encryption_keys.kdf_params of a password, as written and as read from a
  # file (rule R10, SPECIFICATION 2.11): a JSON object whose members salt
  # (16 bytes in hex), memory_kib (8 to 1 GiB), passes (1 to 16) and lanes
  # (1) must have exactly these types and ranges; other members are ignored
  # whatever they hold, also escapes of lone surrogates. Of a member given
  # twice the last counts. Elixir's JSON refuses lone surrogates and keeps
  # the first of two members, so this module parses the text itself, as Go's
  # encoding/json reads it: a lone surrogate becomes U+FFFD, a number is an
  # integer only without fraction or exponent and within 64 bits.

  @min_memory_kib 8
  @max_memory_kib 1024 * 1024
  @max_passes 16
  @salt_size 16

  def salt_size, do: @salt_size

  @doc "Whether a cost may be used for new passwords."
  def valid_cost?(memory_kib, passes) do
    is_integer(memory_kib) and memory_kib in @min_memory_kib..@max_memory_kib and is_integer(passes) and
      passes in 1..@max_passes
  end

  @doc "The text of new kdf_params, as Go's encoding/json writes them."
  def encode(salt, memory_kib, passes) do
    ~s({"salt":"#{Base.encode16(salt, case: :lower)}","memory_kib":#{memory_kib},"passes":#{passes},"lanes":1})
  end

  @doc "{:ok, salt, memory_kib, passes} or :error for damaged kdf_params."
  def parse(text) when is_binary(text) do
    with true <- String.valid?(text),
         {:ok, {:object, members}, rest} <- value(skip(text)),
         "" <- skip(rest),
         fields = Map.new(members),
         {:string, salt_hex} <- Map.get(fields, "salt"),
         {:int, memory} <- Map.get(fields, "memory_kib"),
         {:int, passes} <- Map.get(fields, "passes"),
         {:int, 1} <- Map.get(fields, "lanes"),
         {:ok, <<_::binary-size(@salt_size)>> = salt} <- Base.decode16(salt_hex, case: :mixed),
         true <- valid_cost?(memory, passes) do
      {:ok, salt, memory, passes}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  # --- a JSON parser (RFC 8259) ---

  defp skip(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip(rest)
  defp skip(text), do: text

  defp value(<<?{, rest::binary>>), do: members(skip(rest), [])
  defp value(<<?[, rest::binary>>), do: elements(skip(rest))
  defp value(<<?", rest::binary>>), do: string(rest, [])
  defp value(<<"true", rest::binary>>), do: {:ok, true, rest}
  defp value(<<"false", rest::binary>>), do: {:ok, false, rest}
  defp value(<<"null", rest::binary>>), do: {:ok, :null, rest}
  defp value(<<c, _::binary>> = text) when c == ?- or c in ?0..?9, do: number(text)
  defp value(_), do: :error

  # an object's members in order: last wins in Map.new
  defp members(<<?}, rest::binary>>, []), do: {:ok, {:object, []}, rest}

  defp members(<<?", rest::binary>>, acc) do
    with {:ok, {:string, key}, rest} <- string(rest, []),
         <<?:, rest::binary>> <- skip(rest),
         {:ok, v, rest} <- value(skip(rest)) do
      case skip(rest) do
        <<?,, rest::binary>> -> members(skip(rest), [{key, v} | acc])
        <<?}, rest::binary>> -> {:ok, {:object, Enum.reverse([{key, v} | acc])}, rest}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp members(_, _), do: :error

  defp elements(<<?], rest::binary>>), do: {:ok, :array, rest}

  defp elements(text) do
    with {:ok, _, rest} <- value(text) do
      case skip(rest) do
        <<?,, rest::binary>> -> elements_next(skip(rest))
        <<?], rest::binary>> -> {:ok, :array, rest}
        _ -> :error
      end
    end
  end

  # after a comma a value must follow
  defp elements_next(<<?], _::binary>>), do: :error
  defp elements_next(text), do: elements(text)

  defp string(<<?", rest::binary>>, acc), do: {:ok, {:string, acc |> Enum.reverse() |> IO.iodata_to_binary()}, rest}

  defp string(<<?\\, e, rest::binary>>, acc) when e in [?", ?\\, ?/, ?b, ?f, ?n, ?r, ?t] do
    c = %{?" => ?", ?\\ => ?\\, ?/ => ?/, ?b => ?\b, ?f => ?\f, ?n => ?\n, ?r => ?\r, ?t => ?\t}[e]
    string(rest, [c | acc])
  end

  defp string(<<?\\, ?u, rest::binary>>, acc) do
    with {:ok, u, rest} <- hex4(rest) do
      cond do
        u in 0xD800..0xDBFF ->
          case rest do
            <<?\\, ?u, more::binary>> ->
              case hex4(more) do
                {:ok, l, after_low} when l in 0xDC00..0xDFFF ->
                  string(after_low, [<<0x10000 + (u - 0xD800) * 0x400 + (l - 0xDC00)::utf8>> | acc])

                {:ok, _, _} ->
                  string(rest, [<<0xFFFD::utf8>> | acc])

                :error ->
                  :error
              end

            _ ->
              string(rest, [<<0xFFFD::utf8>> | acc])
          end

        u in 0xDC00..0xDFFF ->
          string(rest, [<<0xFFFD::utf8>> | acc])

        true ->
          string(rest, [<<u::utf8>> | acc])
      end
    end
  end

  defp string(<<c, _::binary>>, _acc) when c < 0x20 or c == ?\\, do: :error
  defp string(<<c, rest::binary>>, acc), do: string(rest, [c | acc])
  defp string(<<>>, _acc), do: :error

  defp hex4(<<h::binary-4, rest::binary>>) do
    case Base.decode16(h, case: :mixed) do
      {:ok, <<u::16>>} -> {:ok, u, rest}
      :error -> :error
    end
  end

  defp hex4(_), do: :error

  # an integer without fraction or exponent within 64 bits is {:int, n};
  # any other number is :number
  defp number(text) do
    case Regex.run(~r/\A(-?(?:0|[1-9][0-9]*))(\.[0-9]+)?([eE][+-]?[0-9]+)?/, text) do
      [all, int] ->
        n = String.to_integer(int)
        rest = binary_part(text, byte_size(all), byte_size(text) - byte_size(all))
        if n >= -0x8000000000000000 and n <= 0x7FFFFFFFFFFFFFFF, do: {:ok, {:int, n}, rest}, else: {:ok, :number, rest}

      [all | _] ->
        {:ok, :number, binary_part(text, byte_size(all), byte_size(text) - byte_size(all))}

      nil ->
        :error
    end
  end
end

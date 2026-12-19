defmodule Amqhora.CryptoTest do
  # The small-order check of Ed25519 verification looks the y coordinate up
  # among the five of the points of order 1, 2, 4 and 8; here it is held to
  # the arithmetic it replaces, 8P = identity, on every kind of encoding.
  use ExUnit.Case, async: true

  import Bitwise

  alias Amqhora.Crypto

  @p (1 <<< 255) - 19
  @y8 0x7A03AC9277FDC74EC6CC392CFA53202A0F67100D760B3CBA4FD84D3D706A17C7

  test "the five y coordinates give the 8 points of order 1, 2, 4 and 8, with either sign" do
    points =
      for y <- [1, @p - 1, 0, @y8, @p - @y8], sign <- [0, 1] do
        point = decode(encode(y, sign))
        assert point != nil
        assert order(point) in [1, 2, 4, 8]
        point
      end

    # the points of order dividing 8 form a group of 8: these are all of them
    assert points |> Enum.uniq() |> length() == 8
    assert points |> Enum.map(&order/1) |> Enum.frequencies() == %{1 => 2, 2 => 2, 4 => 2, 8 => 4}
  end

  test "the lookup agrees with 8P = identity on small-order, non-canonical, valid and random encodings" do
    small = for y <- [1, @p - 1, 0, @y8, @p - @y8], sign <- [0, 1], do: encode(y, sign)
    # y >= p, taken mod p: p and p + 1 are 0 and 1 again
    non_canonical = for y <- @p..((1 <<< 255) - 1), sign <- [0, 1], do: encode(y, sign)

    valid =
      for _ <- 1..200 do
        {public, private} = :crypto.generate_key(:eddsa, :ed25519)
        <<r::binary-32, _::binary>> = :crypto.sign(:eddsa, :none, "m", [private, :ed25519])
        [public, r]
      end

    random = for _ <- 1..3000, do: :crypto.strong_rand_bytes(32)

    for b <- small ++ non_canonical ++ List.flatten(valid) ++ random do
      assert Crypto.small_order?(b) == reference_small_order?(b), "#{Base.encode16(b)}"
    end

    assert Enum.count(small ++ non_canonical, &Crypto.small_order?/1) == length(small) + 4
  end

  test "verification still refuses a small-order public key or R" do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    signature = :crypto.sign(:eddsa, :none, "m", [private, :ed25519])
    assert Crypto.ed25519_verify(public, "m", signature)

    <<_r::binary-32, s::binary-32>> = signature
    refute Crypto.ed25519_verify(public, "m", encode(1, 0) <> s)
    refute Crypto.ed25519_verify(encode(@y8, 1), "m", signature)
  end

  # --- the arithmetic the lookup replaced ---

  defp encode(y, sign), do: <<y ||| sign <<< 255::little-256>>

  defp reference_small_order?(b) do
    case decode(b) do
      nil -> false
      point -> point |> add(point) |> then(&add(&1, &1)) |> then(&add(&1, &1)) == {0, 1}
    end
  end

  defp order(point) do
    Enum.reduce_while(1..8, point, fn k, q ->
      if q == {0, 1}, do: {:halt, k}, else: {:cont, add(q, point)}
    end)
  end

  defp decode(b) do
    n = :binary.decode_unsigned(b, :little)
    sign = n >>> 255
    y = rem(n &&& (1 <<< 255) - 1, @p)
    u = mod(y * y - 1)
    v = mod(d() * y * y + 1)
    v3 = mod(v * v * v)
    x = mod(u * v3 * pow(mod(u * v3 * v3 * v), div(@p - 5, 8)))
    vx2 = mod(v * x * x)

    x =
      cond do
        vx2 == u -> x
        vx2 == mod(-u) -> mod(x * pow(2, div(@p - 1, 4)))
        true -> nil
      end

    cond do
      x == nil -> nil
      sign == 1 -> {mod(-x), y}
      true -> {x, y}
    end
  end

  defp d, do: mod(-121_665 * pow(121_666, @p - 2))

  defp add({x1, y1}, {x2, y2}) do
    t = mod(d() * x1 * x2 * y1 * y2)
    {mod((x1 * y2 + y1 * x2) * pow(mod(1 + t), @p - 2)), mod((y1 * y2 + x1 * x2) * pow(mod(1 - t), @p - 2))}
  end

  defp mod(a), do: Integer.mod(a, @p)
  defp pow(b, e), do: :crypto.mod_pow(b, e, @p) |> :binary.decode_unsigned()
end

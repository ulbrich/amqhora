defmodule Amqhora.Crypto do
  @moduledoc false
  # The cryptography of the format (SPECIFICATION 2.10, 2.11): HMAC and
  # HKDF with SHA-256, XChaCha20-Poly1305 (HChaCha20 here, the rest
  # Erlang's ChaCha20-Poly1305), Argon2id (the NIF, Amqhora.Native) and
  # Ed25519 (Erlang's, with the strict rule of verification checked here
  # first). conformance/crypto.json holds the vectors.

  import Bitwise

  def sha256(data), do: :crypto.hash(:sha256, data)
  def hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)

  @doc "HKDF-SHA-256 (RFC 5869); an empty salt is 32 zero bytes."
  def hkdf(ikm, salt, info, length) when length <= 255 * 32 do
    salt = if salt == "", do: <<0::256>>, else: salt
    prk = hmac(salt, ikm)

    {okm, _} =
      Enum.reduce(1..div(length + 31, 32)//1, {"", ""}, fn i, {acc, prev} ->
        t = hmac(prk, prev <> info <> <<i>>)
        {acc <> t, t}
      end)

    binary_part(okm, 0, length)
  end

  # --- XChaCha20-Poly1305 (draft-irtf-cfrg-xchacha) ---

  @doc "Seals plain: the ciphertext with its 16-byte tag appended."
  def xchacha_seal(<<_::256>> = key, <<prefix::binary-16, rest::binary-8>>, plain, aad) do
    {cipher, tag} =
      :crypto.crypto_one_time_aead(:chacha20_poly1305, hchacha20(key, prefix), <<0::32>> <> rest, plain, aad, true)

    cipher <> tag
  end

  @doc "Opens a sealed value: {:ok, plain} or :error."
  def xchacha_open(<<_::256>> = key, <<prefix::binary-16, rest::binary-8>>, sealed, aad) when byte_size(sealed) >= 16 do
    n = byte_size(sealed) - 16
    <<cipher::binary-size(^n), tag::binary-16>> = sealed

    case :crypto.crypto_one_time_aead(
           :chacha20_poly1305,
           hchacha20(key, prefix),
           <<0::32>> <> rest,
           cipher,
           aad,
           tag,
           false
         ) do
      :error -> :error
      plain -> {:ok, plain}
    end
  end

  def xchacha_open(_key, _nonce, _sealed, _aad), do: :error

  @mask32 0xFFFFFFFF

  @doc "HChaCha20: the subkey of a key and the first 16 bytes of a nonce."
  def hchacha20(key, nonce) do
    k = for <<w::little-32 <- key>>, do: w
    n = for <<w::little-32 <- nonce>>, do: w
    state = List.to_tuple([0x61707865, 0x3320646E, 0x79622D32, 0x6B206574] ++ k ++ n)
    s = Enum.reduce(1..10, state, fn _, s -> double_round(s) end)
    for i <- [0, 1, 2, 3, 12, 13, 14, 15], into: <<>>, do: <<elem(s, i)::little-32>>
  end

  defp double_round(s) do
    s
    |> quarter(0, 4, 8, 12)
    |> quarter(1, 5, 9, 13)
    |> quarter(2, 6, 10, 14)
    |> quarter(3, 7, 11, 15)
    |> quarter(0, 5, 10, 15)
    |> quarter(1, 6, 11, 12)
    |> quarter(2, 7, 8, 13)
    |> quarter(3, 4, 9, 14)
  end

  defp quarter(s, ia, ib, ic, id) do
    {a, b, c, d} = {elem(s, ia), elem(s, ib), elem(s, ic), elem(s, id)}
    a = a + b &&& @mask32
    d = rotl(bxor(d, a), 16)
    c = c + d &&& @mask32
    b = rotl(bxor(b, c), 12)
    a = a + b &&& @mask32
    d = rotl(bxor(d, a), 8)
    c = c + d &&& @mask32
    b = rotl(bxor(b, c), 7)
    s |> put_elem(ia, a) |> put_elem(ib, b) |> put_elem(ic, c) |> put_elem(id, d)
  end

  defp rotl(x, n), do: (x <<< n &&& @mask32) ||| x >>> (32 - n)

  # --- Argon2id ---

  @doc "Argon2id (RFC 9106, version 0x13) with one lane and a 32-byte output."
  def argon2id(password, salt, memory_kib, passes) do
    case Amqhora.Native.argon2id_nif(password, salt, memory_kib, passes, 32) do
      {:ok, key} -> key
      {:error, message} -> raise ArgumentError, "Argon2id: #{message}"
    end
  end

  # --- Ed25519 ---

  @doc "The public key of a 32-byte Ed25519 private key (the seed)."
  def ed25519_public(<<_::256>> = private) do
    {public, _} = :crypto.generate_key(:eddsa, :ed25519, private)
    public
  end

  def ed25519_sign(<<_::256>> = private, message), do: :crypto.sign(:eddsa, :none, message, [private, :ed25519])

  @doc """
  Verifies an Ed25519 signature with the strict rule of SPECIFICATION 2.10
  (libsodium's): A a canonical encoding of a point not of small order, R not
  of small order; Erlang's verification checks S < L and the cofactorless
  equation, R compared byte for byte.
  """
  def ed25519_verify(<<_::256>> = public, message, <<r::binary-32, _::binary-32>> = signature) do
    canonical_y?(public) and not small_order?(public) and not small_order?(r) and
      :crypto.verify(:eddsa, :none, message, signature, [public, :ed25519])
  end

  def ed25519_verify(_public, _message, _signature), do: false

  @p (1 <<< 255) - 19

  defp canonical_y?(<<_::binary-31, _::bitstring>> = b) do
    (:binary.decode_unsigned(b, :little) &&& (1 <<< 255) - 1) < @p
  end

  # whether an encoding is of a point of small order (8P is the identity);
  # one that is no point at all is not: verification fails for it anyway.
  # The y coordinate is taken mod p, as Go's edwards25519 does.
  defp small_order?(b) do
    case decode_point(b) do
      nil ->
        false

      point ->
        p8 = point |> add(point) |> then(&add(&1, &1)) |> then(&add(&1, &1))
        p8 == {0, 1}
    end
  end

  defp decode_point(b) do
    n = :binary.decode_unsigned(b, :little)
    sign = n >>> 255
    y = rem(n &&& (1 <<< 255) - 1, @p)
    d = d()
    u = mod(y * y - 1)
    v = mod(d * y * y + 1)
    # x = u v^3 (u v^7)^((p-5)/8)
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

  # d = -121665 / 121666
  defp d, do: mod(-121_665 * pow(121_666, @p - 2))

  defp add({x1, y1}, {x2, y2}) do
    t = mod(d() * x1 * x2 * y1 * y2)
    x3 = mod((x1 * y2 + y1 * x2) * pow(mod(1 + t), @p - 2))
    y3 = mod((y1 * y2 + x1 * x2) * pow(mod(1 - t), @p - 2))
    {x3, y3}
  end

  defp mod(a), do: Integer.mod(a, @p)
  defp pow(b, e), do: :crypto.mod_pow(b, e, @p) |> :binary.decode_unsigned()
end

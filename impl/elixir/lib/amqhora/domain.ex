defmodule Amqhora.Domain do
  @moduledoc false
  # The schema's CHECK constraints, applied to the rows a read decodes. A
  # read-only open does not check them (SPECIFICATION R10), so a value
  # outside a column's domain reaches the reads, which give CORRUPT for it
  # rather than handing it on. One function per table, shared by every read
  # and by merge.

  import Amqhora.State, only: [ensure!: 3]

  alias Amqhora.Validation

  @sealed "xchacha20poly1305"
  @max_chunk 67_108_864

  @doc "A node row; sealed tells whether the name is a BLOB."
  def node!(kind, parent, name, sealed, mac, head, writable, deletable, keep, deleted) do
    ensure!(kind in ["root", "folder", "file"], :corrupt, "a node has an unknown type")
    ensure!(kind == "root" == (parent == nil), :corrupt, "a node's parent does not match its type")
    ensure!(writable in [0, 1] and deletable in [0, 1], :corrupt, "a node's flag is not 0 or 1")
    ensure!(keep == nil or (is_integer(keep) and keep >= 0), :corrupt, "a node's keep_copies is negative")

    ensure!(
      kind == "file" or (head == nil and keep == 0),
      :corrupt,
      "a folder has a current version or keeps copies"
    )

    cond do
      kind == "root" ->
        ensure!(is_binary(name) and not sealed and name == "" and mac == nil, :corrupt, "the root has a name")
        ensure!(deleted == nil, :corrupt, "the root is in the trash")

      not is_binary(name) ->
        Amqhora.State.fail!(:corrupt, "a node's name is neither text nor sealed")

      sealed ->
        ensure!(is_binary(mac) and byte_size(mac) == 32, :corrupt, "a sealed name has no name_mac of 32 bytes")

      true ->
        ensure!(mac == nil and Validation.valid_name?(name), :corrupt, "a node's name is not a valid name")
    end

    :ok
  end

  @doc "A version row: its label, media type, comment and author (sealed: a BLOB)."
  def version!(label, media_type, hash, comment, comment_sealed, by, by_sealed) do
    ensure!(valid_label?(label), :corrupt, "a version string is not valid")
    ensure!(valid_media_type?(media_type), :corrupt, "a version's media type is not valid")
    ensure!(is_binary(hash) and byte_size(hash) == 32, :corrupt, "a content hash is not 32 bytes")
    ensure!(optional_text?(comment, comment_sealed, 65_536), :corrupt, "a version's comment is not valid")
    ensure!(optional_text?(by, by_sealed, 1024), :corrupt, "a version's author is not valid")
    :ok
  end

  @doc "A blob row: compression nil or 'deflate', encryption nil or the one cipher."
  def blob!(size, compression, encryption) do
    ensure!(is_integer(size) and size >= 0, :corrupt, "content has a negative size")
    ensure!(compression in [nil, "deflate"], :corrupt, "content has an unknown compression")
    ensure!(encryption in [nil, @sealed], :corrupt, "content has an unknown encryption")
    :ok
  end

  @doc "A chunk row."
  def chunk!(seq, size) do
    ensure!(is_integer(seq) and seq >= 0, :corrupt, "a chunk has a negative number")
    ensure!(is_integer(size) and size in 1..@max_chunk, :corrupt, "a chunk has a size outside 1 to 64 MiB")
    :ok
  end

  @doc "A property row of a node or the container: a text value, or a BLOB (sealed)."
  def property!(key, value, sealed \\ false) do
    ensure!(is_binary(key) and byte_size(key) in 1..255, :corrupt, "a property key is not 1 to 255 bytes")
    ensure!(sealed or not is_binary(value) or byte_size(value) <= 65_536, :corrupt, "a property value is too long")
    :ok
  end

  @doc "A preview row."
  def preview!(max_px, media_type, encryption) do
    ensure!(is_integer(max_px) and max_px in 16..4096, :corrupt, "a preview's size is outside 16 to 4096")

    ensure!(
      media_type in ["image/png", "image/jpeg", "image/webp"],
      :corrupt,
      "a preview's media type is not valid"
    )

    ensure!(encryption in [nil, @sealed], :corrupt, "a preview has an unknown encryption")
    :ok
  end

  @doc "A signature row."
  def signature!(scope, version, scheme, signer, public_key, signature) do
    ensure!(scope in ["version", "container"], :corrupt, "a signature has an unknown scope")
    ensure!(scheme in ["ed25519", "cms"], :corrupt, "a signature has an unknown scheme")
    ensure!(scope == "version" == (version != nil), :corrupt, "a signature's version does not match its scope")

    ensure!(
      scheme != "ed25519" or
        (is_binary(public_key) and byte_size(public_key) == 32 and is_binary(signature) and
           byte_size(signature) == 64),
      :corrupt,
      "an Ed25519 signature or key has the wrong size"
    )

    ensure!(signer == nil or byte_size(signer) <= 1024, :corrupt, "a signer is longer than 1 KiB")
    :ok
  end

  @doc "A tombstone row."
  def tombstone!(kind, node, version) do
    ensure!(kind in ["node", "version"], :corrupt, "a tombstone has an unknown kind")

    ensure!(
      kind == "version" == (node != nil and version != nil) and (kind == "version" or (node == nil and version == nil)),
      :corrupt,
      "a tombstone's file does not match its kind"
    )

    :ok
  end

  @doc "A row of extension_tables."
  def extension!(name, purpose, owner) do
    ensure!(
      is_binary(name) and Amqhora.Extensions.valid_name?(name),
      :corrupt,
      "an extension table's name is not valid"
    )

    ensure!(is_binary(purpose) and byte_size(purpose) in 1..65_536, :corrupt, "an extension's purpose is not valid")
    ensure!(owner == nil or byte_size(owner) in 1..1024, :corrupt, "an extension's owner is not valid")
    :ok
  end

  @doc "A row of encryption_keys."
  def key!(key_id, kdf, params, label) do
    ensure!(is_binary(key_id) and byte_size(key_id) == 16, :corrupt, "a key ID is not 16 bytes")
    ensure!(kdf in ["argon2id", "raw"], :corrupt, "a password or key has an unknown kdf")
    ensure!(kdf == "argon2id" == (params != nil), :corrupt, "kdf_params do not match the kdf")
    ensure!(label == nil or byte_size(label) <= 1024, :corrupt, "a key's label is longer than 1 KiB")
    :ok
  end

  # the schema's CHECK of versions.version
  defp valid_label?(label) when is_binary(label) and byte_size(label) in 1..255 do
    <<first, _::binary>> = label

    first in ?1..?9 and not String.contains?(label, [".."]) and not String.contains?(label, ".0") and
      not String.ends_with?(label, ".") and only_digits_and_dots?(label)
  end

  defp valid_label?(_), do: false

  defp only_digits_and_dots?(<<>>), do: true
  defp only_digits_and_dots?(<<c, rest::binary>>) when c in ?0..?9 or c == ?., do: only_digits_and_dots?(rest)
  defp only_digits_and_dots?(_), do: false

  # the schema's CHECK of versions.media_type, GLOB '[A-Za-z0-9]*/[A-Za-z0-9]*'
  defp valid_media_type?(<<first, rest::binary>> = text) when byte_size(text) <= 255,
    do: alnum?(first) and slash_alnum?(rest)

  defp valid_media_type?(_), do: false

  defp slash_alnum?(<<?/, c, _::binary>> = text),
    do: alnum?(c) or slash_alnum?(binary_part(text, 1, byte_size(text) - 1))

  defp slash_alnum?(<<_, rest::binary>>), do: slash_alnum?(rest)
  defp slash_alnum?(<<>>), do: false

  defp alnum?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9

  # nil, a BLOB (sealed) or text of at most max bytes
  defp optional_text?(nil, _sealed, _max), do: true
  defp optional_text?(value, true, _max), do: is_binary(value)
  defp optional_text?(value, false, max), do: is_binary(value) and byte_size(value) <= max
end

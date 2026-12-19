defmodule Amqhora.Sealing do
  @moduledoc false
  # Sealed values of the operations (SPECIFICATION 2.11): names, comments
  # and authors, chunks and previews, each bound to its place. While
  # locked, sealed names, comments and authors read as empty (nil); opening
  # sealed content or previews fails with LOCKED.

  alias Amqhora.{Crypto, DB, Keys, State, Validation}

  @encryption "xchacha20poly1305"

  def encryption, do: @encryption

  # a node's name: {name, sealed?}
  def open_name(_id, stored, false) do
    State.stored_text!(stored)
    {stored, false}
  end

  def open_name(id, stored, true) do
    case State.key() do
      nil ->
        {"", true}

      key ->
        name = Keys.open_text!(name_context(id), stored, key)
        State.ensure!(Validation.valid_name?(name), :corrupt, "a sealed name is not a valid name")
        {name, true}
    end
  end

  def name_context(id), do: Keys.context("nodes.name", [id])

  # the MAC of a plain name with the name MAC key; nil while locked
  def name_mac(name) do
    case State.key() do
      nil -> nil
      key -> Crypto.hmac(key.name, name)
    end
  end

  # the stored form of a name: {value param, name_mac}
  def stored_name(_st, _id, name, false), do: {name, nil}
  def stored_name(st, id, name, true), do: {{:blob, Keys.seal(st, name_context(id), name)}, name_mac(name)}

  # a version's comment or author: "" for none; "" while locked if sealed
  def open_text(_column, _id, nil, _sealed), do: ""

  def open_text(_column, _id, stored, false) do
    State.stored_text!(stored)
    stored
  end

  def open_text(column, id, stored, true) do
    case State.key() do
      nil -> ""
      key -> Keys.open_text!(Keys.context(column, [id]), stored, key)
    end
  end

  # the stored form of a comment or author: nil for none
  def seal_text(_st, _sealed, _column, _id, ""), do: nil
  def seal_text(_st, false, _column, _id, text), do: text
  def seal_text(st, true, column, id, text), do: {:blob, Keys.seal(st, Keys.context(column, [id]), text)}

  # the hash of sealed content: HMAC-SHA-256 with the content key
  def content_mac(content), do: Crypto.hmac(State.key().content, content)

  def chunk_context(hash, seq), do: Keys.context("blob_chunks.data", [hash, Keys.be64(seq)])

  def seal_chunk(st, hash, seq, chunk), do: Keys.seal(st, chunk_context(hash, seq), chunk)
  def open_chunk!(hash, seq, data), do: Keys.open!(chunk_context(hash, seq), data)

  # {:ok, plain} or :error for a chunk that does not open with the data key
  def try_open_chunk(hash, seq, data) do
    key = State.key()
    Keys.open_with(key.seal, key.key_id, chunk_context(hash, seq), data)
  end

  def preview_context(node, max_px), do: Keys.context("previews.data", [node, Keys.be32(max_px)])

  # seals the previews of a file that are not sealed yet, by max_px
  def seal_previews!(st, file) do
    for [max_px, data] <-
          DB.all!(
            st.conn,
            "SELECT max_px, data FROM previews WHERE node_id = ? AND encryption IS NULL ORDER BY max_px",
            [{:blob, file}]
          ) do
      DB.run!(
        st.conn,
        "UPDATE previews SET data = ?, encryption = '#{@encryption}' WHERE node_id = ? AND max_px = ?",
        [{:blob, Keys.seal(st, preview_context(file, max_px), data)}, {:blob, file}, max_px]
      )
    end

    :ok
  end

  # a preview's image: opened if sealed (LOCKED, CORRUPT)
  def preview_image!(_node, _max_px, data, false), do: data
  def preview_image!(node, max_px, data, true), do: Keys.open!(preview_context(node, max_px), data)

  # a preview's hash and size in the dump; the hash is nil for a sealed
  # one while locked
  def preview_digest(_st, node, max_px, data, sealed) do
    size = if sealed, do: byte_size(data) - Keys.overhead(), else: byte_size(data)

    if sealed and State.key() == nil do
      {nil, size}
    else
      image = preview_image!(node, max_px, data, sealed)
      {Base.encode16(Crypto.sha256(image), case: :lower), size}
    end
  end

  # copies the previews of a node to its copy, by max_px; sealed ones are
  # sealed anew for their new place
  def copy_previews!(st, from, to, now) do
    for [max_px, media_type, data, sealed] <-
          DB.all!(
            st.conn,
            "SELECT max_px, media_type, data, encryption IS NOT NULL FROM previews WHERE node_id = ? ORDER BY max_px",
            [{:blob, from}]
          ) do
      {data, encryption} =
        if sealed == 1 do
          image = preview_image!(from, max_px, data, true)
          {Keys.seal(st, preview_context(to, max_px), image), @encryption}
        else
          {data, nil}
        end

      DB.run!(
        st.conn,
        "INSERT INTO previews (node_id, max_px, media_type, encryption, data, created_at) VALUES (?, ?, ?, ?, ?, ?)",
        [{:blob, to}, max_px, media_type, encryption, {:blob, data}, now]
      )
    end

    :ok
  end
end

defmodule Amqhora.Reseal do
  @moduledoc false
  # Sealing what is stored (seal) and replacing the data key (rekey),
  # SPECIFICATION 2.11. Checks in the order of SPECIFICATION 3.3; the random
  # draws in the order of conformance/README.md, "Random bytes". A port of
  # Go's sealing.go.

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{
    Container,
    Crypto,
    DB,
    ID,
    KdfParams,
    Keys,
    Node,
    Rows,
    Sealing,
    State,
    Tree,
    Validation,
    Values,
    Wrappings
  }

  @signed_sealed "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " <>
                   "JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)"

  # --- seal ---

  def seal(st, id) do
    State.write(st, fn ->
      p = check_seal!(st, id)
      apply_seal!(st, p)
      :ok
    end)
  end

  # Order: SPECIFICATION 3.3, seal.
  defp check_seal!(st, id) do
    Tree.existing!(st, id)
    State.require_key!(st)
    key = State.key()
    sub = st |> subtree(id) |> Enum.sort()

    versions =
      sub
      |> Enum.flat_map(fn n ->
        DB.all!(
          st.conn,
          "SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash " <>
            "WHERE v.node_id = ? AND b.encryption IS NULL",
          [{:blob, n}]
        )
        |> Enum.map(fn [vid, hash] -> %{id: vid, node: n, hash: hash} end)
      end)
      |> Enum.sort_by(& &1.id)

    for v <- versions do
      signed = DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", [{:blob, v.id}])
      ensure!(not signed, :signed, "version #{ID.hex(v.id)} is signed")
    end

    # the content, then the comments and authors
    blobs =
      Enum.reduce(versions, %{}, fn v, acc ->
        if Map.has_key?(acc, v.hash), do: acc, else: Map.put(acc, v.hash, check_blob!(st, v.hash, nil, key))
      end)

    versions =
      Enum.map(versions, fn v ->
        [comment, created_by] =
          DB.one!(
            st.conn,
            "SELECT CASE WHEN typeof(comment) = 'blob' THEN NULL ELSE comment END, typeof(comment) = 'blob', " <>
              "CASE WHEN typeof(created_by) = 'blob' THEN NULL ELSE created_by END, typeof(created_by) = 'blob', " <>
              "comment, created_by FROM versions WHERE id = ?",
            [{:blob, v.id}]
          )
          |> columns()

        Map.merge(v, %{
          comment: check_column!("versions.comment", v.id, comment),
          created_by: check_column!("versions.created_by", v.id, created_by)
        })
      end)

    nodes = Enum.map(sub, &Tree.existing!(st, &1))

    previews =
      for n <- sub,
          rows = preview_rows(st, n),
          Enum.any?(rows, fn [_, _, _, sealed] -> sealed == 0 end),
          into: %{},
          do: {n, rows}

    %{nodes: nodes, versions: versions, blobs: blobs, previews: previews}
  end

  # [comment, created_by] as {:text, t}, {:sealed, bytes} or nil
  defp columns([c_text, c_sealed, b_text, b_sealed, c_raw, b_raw]) do
    [column(c_text, c_sealed, c_raw), column(b_text, b_sealed, b_raw)]
  end

  defp column(_text, 1, raw), do: {:sealed, raw}
  defp column(nil, 0, _raw), do: nil
  defp column(text, 0, _raw), do: {:text, text}

  # plain text must be valid UTF-8, a sealed value must open as text (CORRUPT)
  defp check_column!(_column, _id, nil), do: nil

  defp check_column!(_column, _id, {:text, t} = v) do
    State.stored_text!(t)
    v
  end

  defp check_column!(column, id, {:sealed, b} = v) do
    Keys.open_text!(Keys.context(column, [id]), b)
    v
  end

  defp seal_column(st, column, id, {:text, t}), do: {:blob, Keys.seal(st, Keys.context(column, [id]), t)}
  defp seal_column(_st, _column, _id, {:sealed, b}), do: {:blob, b}
  defp seal_column(_st, _column, _id, nil), do: nil

  defp apply_seal!(st, p) do
    texts =
      Enum.map(p.versions, fn v ->
        {seal_column(st, "versions.comment", v.id, v.comment),
         seal_column(st, "versions.created_by", v.id, v.created_by)}
      end)

    named =
      for %Node{} = n <- p.nodes, not Node.root?(n), not n.name_sealed do
        {value, mac} = Sealing.stored_name(st, n.id, n.name, true)
        DB.run!(st.conn, "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", [value, {:blob, mac}, {:blob, n.id}])
        n.id
      end

    for {_, b} <- Enum.sort(p.blobs), do: store_resealed!(st, b)

    content =
      for {v, {comment, created_by}} <- Enum.zip(p.versions, texts) do
        DB.run!(st.conn, "UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?", [
          {:blob, p.blobs[v.hash].new_hash},
          comment,
          created_by,
          {:blob, v.id}
        ])

        v.node
      end

    for {old, _} <- Enum.sort(p.blobs) do
      DB.run!(
        st.conn,
        "DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)",
        [
          {:blob, old}
        ]
      )
    end

    previewed =
      for %Node{id: id} <- p.nodes, Map.has_key?(p.previews, id) do
        Sealing.seal_previews!(st, id)
        id
      end

    for id <- Enum.uniq(named ++ content ++ previewed) do
      DB.run!(st.conn, "UPDATE nodes SET " <> Rows.count_change() <> " WHERE id = ?", [{:blob, id}])
    end

    :ok
  end

  defp subtree(st, id) do
    for [n] <-
          DB.all!(st.conn, "WITH RECURSIVE down(id) AS (SELECT ?" <> Rows.child_step() <> ") SELECT id FROM down", [
            {:blob, id}
          ]),
        do: n
  end

  defp preview_rows(st, node) do
    DB.all!(
      st.conn,
      "SELECT max_px, media_type, data, encryption IS NOT NULL FROM previews WHERE node_id = ? ORDER BY max_px",
      [{:blob, node}]
    )
    |> Enum.map(fn [_, media_type, _, _] = row ->
      State.stored_text!(media_type)
      row
    end)
  end

  # --- checking and storing content again ---

  # Checks the content of the blob hash, sealed with from (nil: plain), one
  # chunk at a time: chunks 0, 1, 2, … without gaps, each as long as its
  # size, together as long as the blob, the hash recomputed equal (CORRUPT);
  # compressed content is UNSUPPORTED_VERSION. With to, the new hash is the
  # MAC of the content with to's content key.
  def check_blob!(st, hash, from, to) do
    [size, compressed] =
      DB.one!(st.conn, "SELECT size, compression IS NOT NULL FROM blobs WHERE hash = ?", [{:blob, hash}])

    ensure!(compressed == 0, :unsupported_version, "compressed content needs a newer version of this library")
    damaged = fn -> fail!(:corrupt, "the content #{Base.encode16(hash, case: :lower)} does not match its hash") end
    chunks = DB.all!(st.conn, "SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [{:blob, hash}])

    parts =
      chunks
      |> Enum.with_index()
      |> Enum.map(fn {[seq, chunk_size], i} ->
        if seq != i, do: damaged.()
        data = chunk!(st, hash, seq, chunk_size, from, damaged)
        {seq, data}
      end)

    content = parts |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()
    old = if from, do: Crypto.hmac(from.content, content), else: Crypto.sha256(content)
    if byte_size(content) != size or old != hash, do: damaged.()

    %{
      hash: hash,
      size: size,
      chunks: parts,
      new_hash: if(to, do: Crypto.hmac(to.content, content))
    }
  end

  defp chunk!(st, hash, seq, chunk_size, from, damaged) do
    data =
      case DB.one!(st.conn, "SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", [{:blob, hash}, seq]) do
        [data] -> data
        nil -> damaged.()
      end

    data =
      if from do
        case Keys.open_with(from.seal, from.key_id, Sealing.chunk_context(hash, seq), data) do
          {:ok, plain} -> plain
          :error -> fail!(:corrupt, "a chunk of #{Base.encode16(hash, case: :lower)} does not open")
        end
      else
        data
      end

    if byte_size(data) != chunk_size, do: damaged.()
    data
  end

  # stores checked content sealed with the data key under its new hash, in
  # the same chunks; nothing if that blob exists
  defp store_resealed!(st, b) do
    unless DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", [{:blob, b.new_hash}]) do
      DB.run!(st.conn, "INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)", [
        {:blob, b.new_hash},
        b.size,
        Sealing.encryption()
      ])

      for {seq, data} <- b.chunks do
        DB.run!(st.conn, "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)", [
          {:blob, b.new_hash},
          seq,
          byte_size(data),
          {:blob, Sealing.seal_chunk(st, b.new_hash, seq, data)}
        ])
      end
    end
  end

  # --- rekey ---

  # {:ok, wrapping ID} or {:error, e}; password and raw are nil unless valid
  def rekey(c, password, raw, label) do
    if password != nil do
      with {:ok, {wid, now, fresh, salt, cost}} <- Container.run(c, &prepare_rekey(&1, password, raw, label)) do
        kek = {:argon2id, KdfParams.encode(salt, elem(cost, 0), elem(cost, 1)), Wrappings.derive(password, salt, cost)}
        Container.run(c, &rekey!(&1, wid, now, fresh, kek, :given, raw, label))
      end
    else
      Container.run(c, fn st ->
        wid = State.next_id(st)
        now = State.now(st)
        rekey!(st, wid, now, nil, raw && {:raw, raw}, nil, raw, label)
      end)
    end
  end

  # the first pass of a password: all checks, then the draws up to the salt
  defp prepare_rekey(st, password, raw, label) do
    Wrappings.refuse_in_read_transaction!()
    wid = State.next_id(st)
    now = State.now(st)

    fresh =
      State.read(st, fn ->
        check_rekey!(st, wid, password, raw, label)
        Wrappings.new_data_key(st)
      end)

    salt = State.random(st, KdfParams.salt_size())
    {wid, now, fresh, salt, {st.argon_memory, st.argon_passes}}
  end

  defp rekey!(st, wid, now, fresh, kek, password, raw, label) do
    old = State.key()

    try do
      State.write(st, fn ->
        p = check_rekey!(st, wid, password, raw, label)
        # the first draw of the writes, unless the first pass drew it
        fresh = fresh || Wrappings.new_data_key(st)
        apply_rekey!(st, p, wid, fresh, kek, label, now)
      end)

      wid
    rescue
      e ->
        State.put_key(old)
        reraise e, __STACKTRACE__
    end
  end

  # Order: SPECIFICATION 3.3, rekey. Opens everything sealed with the old key.
  defp check_rekey!(st, wid, password, raw, label) do
    State.check_new_id!(st, wid)
    Wrappings.check_secret!(password, raw, label)
    State.require_key!(st)
    ensure!(not DB.flag!(st.conn, @signed_sealed), :signed, "a sealed version is signed")
    old = State.key()

    blobs =
      for [hash] <- DB.all!(st.conn, "SELECT hash FROM blobs WHERE encryption IS NOT NULL ORDER BY hash"),
          do: check_blob!(st, hash, old, nil)

    names =
      for [id, sealed] <- DB.all!(st.conn, "SELECT id, name FROM nodes WHERE typeof(name) = 'blob' ORDER BY id") do
        place = Sealing.name_context(id)

        name =
          case Keys.open_with(old.seal, old.key_id, place, sealed) do
            {:ok, name} -> name
            :error -> nil
          end

        ensure!(name != nil and Validation.valid_name?(name), :corrupt, "a sealed name does not open or is not valid")
        %{row: id, place: place, plain: name}
      end

    texts =
      for [id, comment, c_sealed, created_by, b_sealed] <-
            DB.all!(
              st.conn,
              "SELECT id, comment, typeof(comment) = 'blob', created_by, typeof(created_by) = 'blob' FROM versions " <>
                "WHERE typeof(comment) = 'blob' OR typeof(created_by) = 'blob' ORDER BY id"
            ),
          {column, value, 1} <- [{"comment", comment, c_sealed}, {"created_by", created_by, b_sealed}] do
        place = Keys.context("versions." <> column, [id])
        %{row: id, column: column, place: place, plain: Keys.open_text!(place, value, old)}
      end

    previews =
      for [node, max_px, data] <-
            DB.all!(
              st.conn,
              "SELECT node_id, max_px, data FROM previews WHERE encryption IS NOT NULL ORDER BY node_id, max_px"
            ) do
        place = Sealing.preview_context(node, max_px)
        %{row: node, max_px: max_px, place: place, plain: Keys.open!(place, data, old)}
      end

    %{blobs: blobs, names: names, texts: texts, previews: previews, values: Values.check!(st, old), old: old}
  end

  # the draws: the wrapping's nonce, then the names, the comments and
  # authors, the chunks, the previews, the apps' values
  defp apply_rekey!(st, p, wid, fresh, kek, label, now) do
    wrapping = Wrappings.wrap(st, wid, fresh, kek)
    State.put_key(fresh)

    for n <- p.names do
      DB.run!(st.conn, "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", [
        {:blob, Keys.seal(st, n.place, n.plain)},
        {:blob, Sealing.name_mac(n.plain)},
        {:blob, n.row}
      ])
    end

    for t <- p.texts do
      DB.run!(st.conn, "UPDATE versions SET #{t.column} = ? WHERE id = ?", [
        {:blob, Keys.seal(st, t.place, t.plain)},
        {:blob, t.row}
      ])
    end

    for b <- p.blobs do
      content = b.chunks |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()
      b = %{b | new_hash: Crypto.hmac(fresh.content, content)}

      if b.new_hash != b.hash do
        store_resealed!(st, b)

        DB.run!(st.conn, "UPDATE versions SET blob_hash = ? WHERE blob_hash = ?", [{:blob, b.new_hash}, {:blob, b.hash}])

        DB.run!(st.conn, "DELETE FROM blobs WHERE hash = ?", [{:blob, b.hash}])
      end
    end

    for pv <- p.previews do
      DB.run!(st.conn, "UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?", [
        {:blob, Keys.seal(st, pv.place, pv.plain)},
        {:blob, pv.row},
        pv.max_px
      ])
    end

    Values.reseal!(st, p.values, p.old)

    DB.exec!(st.conn, "DELETE FROM encryption_keys")
    Wrappings.store!(st, wrapping, label, now)
  end
end

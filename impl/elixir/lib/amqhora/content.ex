defmodule Amqhora.Content do
  @moduledoc false
  # Content and versions: write, create_file_with_content, set_head,
  # revert, read, the version trash and pruning (SPECIFICATION 2.3, 2.4).
  # Checks in the order of spec/Amqhora/Content.lean.

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{DB, Domain, ID, Node, Rows, Sealing, State, Tree, Validation, Version}

  @octet_stream "application/octet-stream"

  @version_select "SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, b.size, v.media_type, " <>
                    "v.comment, typeof(v.comment) = 'blob', v.created_by, typeof(v.created_by) = 'blob', " <>
                    "v.created_at, v.deleted_at, b.encryption, b.compression " <>
                    "FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash"

  # --- options ---

  # {media_type | nil (the current version's), comment, created_by, sealing}
  def note(opts) do
    sealing = Keyword.get(opts, :sealing, :like_current)

    if sealing not in [:like_current, :sealed, :plain] do
      raise ArgumentError, "sealing must be :like_current, :sealed or :plain, not #{inspect(sealing)}"
    end

    %{
      media_type: Keyword.get(opts, :media_type),
      comment: Keyword.get(opts, :comment) || "",
      created_by: Keyword.get(opts, :author) || "",
      sealing: sealing
    }
  end

  defp resolve(:sealed, _current), do: true
  defp resolve(:plain, _current), do: false
  defp resolve(:like_current, current), do: current

  # INVALID_TEXT
  defp check_note!(note) do
    ensure!(
      Validation.valid_text?(note.comment, Validation.max_comment_bytes()) and
        Validation.valid_text?(note.created_by, Validation.max_created_by_bytes()),
      :invalid_text,
      "comment or author too long or not valid UTF-8"
    )
  end

  # --- writing ---

  def write(st, file, content, opts) when is_binary(content) do
    note = note(opts)
    src = source(st, content)

    Amqhora.WriteTx.catching(fn ->
      State.write(st, fn ->
        vid = State.next_id(st)
        now = State.now(st)
        plan = check_write!(st, vid, file, nil, note, src, now)
        apply_write!(st, plan)
        Amqhora.WriteTx.run!(st, now, file, vid, Keyword.get(opts, :transaction))
        vid
      end)
    end)
  end

  def create_file_with_content(st, parent, name, sealed_name, content, opts) when is_binary(content) do
    note = note(opts)
    src = source(st, content)

    Amqhora.WriteTx.catching(fn ->
      State.write(st, fn ->
        id = State.next_id(st)
        vid = State.next_id(st)
        now = State.now(st)
        plan = check_create_with_content!(st, id, vid, parent, name, sealed_name, note, src, now)
        Tree.apply_create!(st, id, :file, parent, name, sealed_name, now)
        apply_write!(st, plan)
        Amqhora.WriteTx.run!(st, now, id, vid, Keyword.get(opts, :transaction))
        id
      end)
    end)
  end

  defp check_create_with_content!(st, id, vid, parent, name, sealed_name, note, src, now) do
    Tree.check_create!(st, id, parent, name, sealed_name)
    file = %Node{id: id, kind: :file, parent: parent, is_writable: true}
    check_write!(st, vid, id, file, note, src, now)
  end

  # --- streamed writes (Amqhora.Staging) ---

  @doc false
  # The first run of write's checks, before the first piece of the content
  # is read, in a read transaction: draws the version's ID and the time,
  # decides whether the content is sealed and begins its stage.
  def begin_write(st, file, note, caller) do
    State.refuse_read_only!(st)
    vid = State.next_id(st)
    now = State.now(st)
    plan = State.read(st, fn -> check_write!(st, vid, file, nil, note, nil, now) end)
    streamed(st, %{vid: vid, now: now, file: file, note: note}, plan.sealed, caller)
  end

  @doc false
  # The second run of write's checks, with the staged content, and the write.
  def finish_write(st, w, opts) do
    src = Amqhora.Staging.source(w.stage)

    Amqhora.WriteTx.catching(fn ->
      State.write(st, fn ->
        plan = check_write!(st, w.vid, w.file, nil, w.note, src, w.now)
        apply_write!(st, plan)
        Amqhora.WriteTx.run!(st, w.now, w.file, w.vid, Keyword.get(opts, :transaction))
        w.vid
      end)
    end)
  end

  @doc false
  # begin_write for create_file with content: draws the IDs of the file and
  # its version and the time.
  def begin_create(st, parent, name, sealed_name, note, caller) do
    State.refuse_read_only!(st)
    id = State.next_id(st)
    vid = State.next_id(st)
    now = State.now(st)
    plan = State.read(st, fn -> check_create_with_content!(st, id, vid, parent, name, sealed_name, note, nil, now) end)
    w = %{id: id, vid: vid, now: now, parent: parent, name: name, sealed_name: sealed_name, note: note}
    streamed(st, w, plan.sealed, caller)
  end

  @doc false
  # finish_write for create_file with content.
  def finish_create(st, w, opts) do
    src = Amqhora.Staging.source(w.stage)

    Amqhora.WriteTx.catching(fn ->
      State.write(st, fn ->
        plan = check_create_with_content!(st, w.id, w.vid, w.parent, w.name, w.sealed_name, w.note, src, w.now)
        Tree.apply_create!(st, w.id, :file, w.parent, w.name, w.sealed_name, w.now)
        apply_write!(st, plan)
        Amqhora.WriteTx.run!(st, w.now, w.id, w.vid, Keyword.get(opts, :transaction))
        w.id
      end)
    end)
  end

  # the first run pins the sealing it resolved: the content is staged in that form
  defp streamed(st, w, sealed, caller) do
    note = %{w.note | sealing: if(sealed, do: :sealed, else: :plain)}
    stage = Amqhora.Staging.begin(st, sealed, caller)
    Map.merge(w, %{note: note, stage: stage, chunk_size: st.info.chunk_size})
  end

  @doc false
  # Write of an existing file inside the caller's transaction, with a source
  # of source/1 or failed_source/2 and a note of note/1; returns the
  # version's ID. For import.
  def write_source!(st, file_id, src, note) do
    vid = State.next_id(st)
    now = State.now(st)
    plan = check_write!(st, vid, file_id, nil, note, src, now)
    apply_write!(st, plan)
    vid
  end

  @doc false
  # the source of content in memory: size, plain hash, and the content
  def source(content), do: %{size: byte_size(content), sha: :crypto.hash(:sha256, content), data: content}

  @doc false
  # content that could not be read: the write fails with error where it
  # would hash the content, the last of its checks before the version string
  def failed_source(size, error), do: %{size: size, error: error}

  defp source(_st, content), do: source(content)

  defp hash_of(nil, _sealed), do: nil
  defp hash_of(%{error: e}, _sealed), do: raise(e)
  defp hash_of(%{staged: staged}, sealed), do: Amqhora.Staging.hash!(staged, sealed)
  defp hash_of(src, false), do: src.sha
  defp hash_of(src, true), do: Sealing.content_mac(src.data)

  # Order: SPECIFICATION 3.3, write. new_file is the file create_file_with_content makes, else nil.
  defp check_write!(st, vid, file_id, new_file, note, src, now) do
    State.check_new_id!(st, vid)
    if new_file != nil, do: ensure!(vid != new_file.id, :id_taken, "ID #{ID.hex(vid)} is in use")

    if note.media_type != nil do
      ensure!(Validation.valid_media_type?(note.media_type), :invalid_media_type, "invalid media type")
    end

    check_note!(note)

    {file, current} =
      if new_file != nil do
        {new_file, false}
      else
        f = file!(st, file_id)
        check_writable!(st, f)
        {f, head_sealed?(st, f)}
      end

    media_type = note.media_type || head_media_type(st, file)
    sealed = resolve(note.sealing, current)
    if sealed, do: State.require_key!(st)
    hash = hash_of(src, sealed)
    label = next_label!(st, file)

    %{
      vid: vid,
      file: file,
      label: label,
      hash: hash,
      media_type: media_type,
      note: note,
      sealed: sealed,
      src: src,
      now: now
    }
  end

  defp apply_write!(st, p) do
    store_blob!(st, p.hash, p.src, p.sealed)
    add_version!(st, p)
    prune!(st, p.file.id)
  end

  def set_head(st, file_id, to) do
    State.write(st, fn ->
      now = State.now(st)
      n = file!(st, file_id)
      v = version_of!(st, n, to)
      check_writable!(st, n)
      ensure!(v.deleted_at == nil, :in_trash, "version #{ID.hex(to)} is in the trash")

      if n.head != to do
        Tree.modify!(st, file_id, "head_version_id = ?, updated_at = ?", [{:blob, to}, now])
      end

      :ok
    end)
  end

  def revert(st, file_id, to, opts) do
    if Keyword.has_key?(opts, :media_type), do: raise(ArgumentError, "revert copies the old version's media type")
    if Keyword.has_key?(opts, :transaction), do: raise(ArgumentError, "revert takes no transaction callback")
    note = note(opts)

    State.write(st, fn ->
      vid = State.next_id(st)
      now = State.now(st)
      State.check_new_id!(st, vid)
      check_note!(note)
      file = file!(st, file_id)
      old = version_of!(st, file, to)
      check_writable!(st, file)
      current = head_sealed?(st, file)
      sealed = resolve(note.sealing, current or old.sealed)
      if old.sealed or sealed, do: State.require_key!(st)
      label = next_label!(st, file)

      {hash, src} =
        if sealed == old.sealed do
          {Base.decode16!(old.hash, case: :lower), nil}
        else
          content = read_blob!(st, old)
          src = source(st, content)
          {hash_of(src, sealed), src}
        end

      p = %{
        vid: vid,
        file: file,
        label: label,
        hash: hash,
        media_type: old.media_type,
        note: note,
        sealed: sealed,
        src: src,
        now: now
      }

      if src != nil, do: store_blob!(st, hash, src, sealed)
      add_version!(st, p)
      prune!(st, file.id)
      vid
    end)
  end

  defp store_blob!(st, hash, src, sealed) do
    unless DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", [{:blob, hash}]) do
      DB.run!(st.conn, "INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)", [
        {:blob, hash},
        src.size,
        if(sealed, do: "xchacha20poly1305", else: nil)
      ])

      st
      |> source_chunks(src)
      |> Stream.with_index()
      |> Enum.each(fn {chunk, seq} ->
        data = if sealed, do: Sealing.seal_chunk(st, hash, seq, chunk), else: chunk

        DB.run!(st.conn, "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)", [
          {:blob, hash},
          seq,
          byte_size(chunk),
          {:blob, data}
        ])
      end)
    end
  end

  defp source_chunks(st, %{staged: staged}), do: Amqhora.Staging.chunks(st, staged)
  defp source_chunks(st, %{data: data}), do: chunks(data, st.info.chunk_size)

  defp chunks(<<>>, _size), do: []

  defp chunks(data, size) when byte_size(data) <= size, do: [data]

  defp chunks(data, size) do
    <<chunk::binary-size(^size), rest::binary>> = data
    [chunk | chunks(rest, size)]
  end

  defp add_version!(st, p) do
    comment = Sealing.seal_text(st, p.sealed, "versions.comment", p.vid, p.note.comment)
    created_by = Sealing.seal_text(st, p.sealed, "versions.created_by", p.vid, p.note.created_by)

    DB.run!(
      st.conn,
      "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, created_at) " <>
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [
        {:blob, p.vid},
        {:blob, p.file.id},
        Tree.blob_or_nil(p.file.head),
        p.label,
        {:blob, p.hash},
        p.media_type,
        comment,
        created_by,
        p.now
      ]
    )

    if p.sealed, do: Sealing.seal_previews!(st, p.file.id)
    Tree.modify!(st, p.file.id, "head_version_id = ?, updated_at = ?", [{:blob, p.vid}, p.now])
  end

  # --- version strings ---

  defp next_label!(st, file) do
    label = next_label_of(st, file)
    ensure!(byte_size(label) <= Validation.max_version_bytes(), :version_too_long, "version string too long")
    label
  end

  defp next_label_of(_st, %Node{head: nil}), do: "1"

  defp next_label_of(st, %Node{head: head, id: file}) do
    parent_label =
      DB.value!(st.conn, "SELECT version FROM versions WHERE id = ? AND node_id = ?", [{:blob, head}, {:blob, file}]) ||
        ""

    has_child =
      DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM versions WHERE parent_id = ? AND node_id = ?)", [
        {:blob, head},
        {:blob, file}
      ])

    next = increment_label(parent_label)

    if not has_child and not label_used?(st, file, next, next <> <<0>>) do
      next
    else
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find_value(fn b ->
        prefix = parent_label <> "." <> Integer.to_string(b) <> "."

        if not label_used?(st, file, prefix, parent_label <> "." <> Integer.to_string(b) <> "/"),
          do: prefix <> "1"
      end)
    end
  end

  @doc false
  def increment_label(label) do
    {head, digits} =
      case :binary.matches(label, ".") do
        [] ->
          {"", label}

        matches ->
          {pos, 1} = List.last(matches)
          n = pos + 1
          <<h::binary-size(^n), d::binary>> = label
          {h, d}
      end

    head <> increment_digits(digits)
  end

  defp increment_digits(digits) do
    {rev, carry} =
      digits
      |> String.to_charlist()
      |> Enum.reverse()
      |> Enum.map_reduce(true, fn
        ?9, true -> {?0, true}
        d, true -> {d + 1, false}
        d, false -> {d, false}
      end)

    out = Enum.reverse(rev) |> List.to_string()
    if carry, do: "1" <> out, else: out
  end

  defp label_used?(st, file, from, to) do
    DB.flag!(
      st.conn,
      "SELECT EXISTS (SELECT 1 FROM versions WHERE node_id = ?1 AND version >= ?2 AND version < ?3) " <>
        "OR EXISTS (SELECT 1 FROM tombstones WHERE node_id = ?1 AND version >= ?2 AND version < ?3)",
      [{:blob, file}, from, to]
    )
  end

  # --- reading ---

  def read(st, file_id, version_id) do
    State.read(st, fn ->
      n = file!(st, file_id)

      case version_id || n.head do
        nil -> ""
        id -> read_blob!(st, version_of!(st, n, id))
      end
    end)
  end

  # the bytes start...stop of a version (the current one if version_id is
  # nil); ArgumentError for a range outside the content
  def read_range(st, file_id, version_id, start, stop) do
    State.read(st, fn ->
      n = file!(st, file_id)

      case version_id || n.head do
        nil ->
          if start != 0, do: raise(ArgumentError, "start #{start} is not 0 for a file without content")
          if stop not in [nil, 0], do: raise(ArgumentError, "end #{stop} is not 0 for a file without content")
          ""

        id ->
          v = version_of!(st, n, id)
          {hash, sealed} = blob_of!(st, v)
          stop = stop || v.size

          if start < 0 or start > v.size,
            do: raise(ArgumentError, "start #{start} is not between 0 and #{v.size}")

          if stop < start or stop > v.size,
            do: raise(ArgumentError, "end #{stop} is not between #{start} and #{v.size}")

          if start == 0 and stop == v.size do
            read_blob!(st, v)
          else
            read_part!(st, v, hash, sealed, start, stop)
          end
      end
    end)
  end

  defp read_part!(st, v, hash, sealed, start, stop) do
    st.conn
    |> DB.all!("SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [{:blob, hash}])
    |> Enum.reduce({0, []}, fn [seq, size], {offset, acc} ->
      Domain.chunk!(seq, size)

      if offset + size <= start or offset >= stop do
        {offset + size, acc}
      else
        [data] = DB.one!(st.conn, "SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", [{:blob, hash}, seq])
        data = if sealed, do: Sealing.open_chunk!(hash, seq, data), else: data
        ensure!(byte_size(data) == size, :corrupt, "chunk #{seq} of #{v.hash} is damaged")
        from = max(start - offset, 0)
        to = min(stop - offset, size)
        {offset + size, [binary_part(data, from, to - from) | acc]}
      end
    end)
    |> elem(1)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  def read_blob!(st, %Version{} = v) do
    {hash, sealed} = blob_of!(st, v)
    rows = DB.all!(st.conn, "SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [{:blob, hash}])

    {data, count, size} =
      Enum.reduce(rows, {[], 0, 0}, fn [seq, chunk_size, data], {acc, i, size} ->
        Domain.chunk!(seq, chunk_size)
        data = if sealed, do: Sealing.open_chunk!(hash, seq, data), else: data
        ensure!(seq == i and byte_size(data) == chunk_size, :corrupt, "chunk #{i} of #{v.hash} is damaged")
        {[data | acc], i + 1, size + chunk_size}
      end)

    _ = count
    content = data |> Enum.reverse() |> IO.iodata_to_binary()
    digest = if sealed, do: Sealing.content_mac(content), else: :crypto.hash(:sha256, content)

    ensure!(
      size == v.size and Base.encode16(digest, case: :lower) == v.hash,
      :corrupt,
      "content #{v.hash} does not match its hash"
    )

    content
  end

  @doc false
  def blob_of!(st, v) do
    ensure!(v.size >= 0, :corrupt, "content #{v.hash} has a negative size")
    hash = Base.decode16!(v.hash, case: :lower)

    case DB.one!(st.conn, "SELECT compression IS NOT NULL, encryption IS NOT NULL FROM blobs WHERE hash = ?", [
           {:blob, hash}
         ]) do
      nil ->
        fail!(:corrupt, "the content of version #{ID.hex(v.id)} is missing")

      [compressed, sealed] ->
        ensure!(compressed == 0, :unsupported_version, "compressed content needs a newer version of this library")
        if sealed == 1 and State.key() == nil, do: fail!(:locked, "the content is sealed and the container locked")
        {hash, sealed == 1}
    end
  end

  def version(st, id), do: State.read(st, fn -> version!(st, id) end)

  def versions_of(st, file_id) do
    State.read(st, fn ->
      file!(st, file_id)
      versions(st, "WHERE v.node_id = ? ORDER BY v.created_at, v.id", [{:blob, file_id}])
    end)
  end

  def versions(st, where, params \\ []) do
    st.conn
    |> DB.all!(@version_select <> " " <> where, params)
    |> Enum.map(fn [
                     id,
                     file,
                     parent,
                     label,
                     hash,
                     size,
                     media_type,
                     comment,
                     comment_sealed,
                     created_by,
                     by_sealed,
                     created,
                     deleted,
                     encryption,
                     compression
                   ] ->
      State.stored_ids!([id, file, parent])
      if size == nil, do: fail!(:corrupt, "the content of version #{ID.hex(id)} is missing")
      State.stored_text!([label, media_type])
      Domain.version!(label, media_type, hash, comment, comment_sealed == 1, created_by, by_sealed == 1)
      Domain.blob!(size, compression, encryption)

      %Version{
        id: id,
        file: file,
        parent: parent,
        version: label,
        hash: Base.encode16(hash, case: :lower),
        size: size,
        media_type: media_type,
        comment: Sealing.open_text("versions.comment", id, comment, comment_sealed == 1),
        created_by: Sealing.open_text("versions.created_by", id, created_by, by_sealed == 1),
        created_at: created,
        deleted_at: deleted,
        sealed: encryption != nil
      }
    end)
  end

  # --- helpers ---

  def file!(st, id) do
    n = Tree.existing!(st, id)
    ensure!(Node.file?(n), :not_a_file, "node #{ID.hex(id)} is not a file")
    n
  end

  def version!(st, id) do
    case versions(st, "WHERE v.id = ?", [{:blob, id}]) do
      [v] -> v
      [] -> fail!(:not_found, "no version #{ID.hex(id)}")
    end
  end

  def version_of!(st, n, id) do
    v = version!(st, id)
    ensure!(v.file == n.id, :not_found, "no version #{ID.hex(id)} of #{ID.hex(n.id)}")
    v
  end

  # IN_TRASH, NOT_WRITABLE
  def check_writable!(st, n) do
    ensure!(not Tree.inside_trash?(st, n.id), :in_trash, "the file is in the trash")
    ensure!(n.is_writable, :not_writable, "file #{ID.hex(n.id)} is read-only")
  end

  defp head_sealed?(_st, %Node{head: nil}), do: false

  defp head_sealed?(st, %Node{head: head}) do
    DB.flag!(
      st.conn,
      "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash WHERE v.id = ? AND b.encryption IS NOT NULL)",
      [{:blob, head}]
    )
  end

  defp head_media_type(_st, %Node{head: nil}), do: @octet_stream

  defp head_media_type(st, %Node{head: head}) do
    DB.value!(st.conn, "SELECT media_type FROM versions WHERE id = ?", [{:blob, head}]) || @octet_stream
  end

  # --- the trash of versions and pruning (SPECIFICATION 2.3) ---

  def soft_delete_version(st, file_id, vid) do
    State.write(st, fn ->
      now = State.now(st)
      n = file!(st, file_id)
      v = version_of!(st, n, vid)
      ensure!(v.deleted_at == nil, :in_trash, "version #{ID.hex(vid)} is in the trash already")
      check_writable!(st, n)
      ensure!(n.head != vid, :is_head, "version #{ID.hex(vid)} is the current one")
      DB.run!(st.conn, "UPDATE versions SET deleted_at = ? WHERE id = ?", [now, {:blob, vid}])
      :ok
    end)
  end

  def restore_version(st, file_id, vid) do
    State.write(st, fn ->
      n = file!(st, file_id)
      v = version_of!(st, n, vid)
      ensure!(v.deleted_at != nil, :not_in_trash, "version #{ID.hex(vid)} is not in the trash")
      check_writable!(st, n)
      DB.run!(st.conn, "UPDATE versions SET deleted_at = NULL WHERE id = ?", [{:blob, vid}])
      :ok
    end)
  end

  def set_keep_copies(st, file_id, copies) do
    check_keep_copies!(copies)
    State.write(st, fn -> set_keep_copies!(st, file_id, copies, State.now(st)) end)
  end

  @doc false
  # ArgumentError unless copies is :all or a number of at least 0
  def check_keep_copies!(copies) do
    unless copies == :all or (is_integer(copies) and copies >= 0) do
      raise ArgumentError, "keep copies must be :all or a number of at least 0, not #{inspect(copies)}"
    end
  end

  @doc false
  # set_keep_copies inside the caller's transaction, at time now
  def set_keep_copies!(st, file_id, copies, now) do
    n = Tree.existing!(st, file_id)
    ensure!(not Node.root?(n), :is_root, "the root has no versions")
    ensure!(Node.file?(n), :not_a_file, "node #{ID.hex(file_id)} is not a file")
    check_writable!(st, n)

    if n.keep_copies != copies do
      Tree.modify!(st, file_id, "keep_copies = ?, changed_at = ?", [if(copies == :all, do: nil, else: copies), now])
      prune!(st, file_id)
    end

    :ok
  end

  def empty_trash(st) do
    State.write(st, fn ->
      for [id] <- DB.all!(st.conn, "SELECT id FROM nodes WHERE deleted_at IS NOT NULL ORDER BY id") do
        if not Tree.subtree_has_non_deletable?(st, id) and
             DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?)", [{:blob, id}]) do
          DB.run!(st.conn, "DELETE FROM nodes WHERE id = ?", [{:blob, id}])
        end
      end

      files =
        DB.all!(
          st.conn,
          "SELECT DISTINCT v.node_id FROM versions v JOIN nodes n ON n.id = v.node_id " <>
            "WHERE v.deleted_at IS NOT NULL AND n.is_writable = 1 ORDER BY v.node_id"
        )

      for [file] <- files, not Tree.inside_trash?(st, file) do
        gone =
          for [id] <-
                DB.all!(st.conn, "SELECT id FROM versions WHERE node_id = ? AND deleted_at IS NOT NULL ORDER BY id", [
                  {:blob, file}
                ]),
              do: id

        remove_versions!(st, file, gone)
      end

      :ok
    end)
  end

  def gc_blobs(st) do
    State.write(st, fn ->
      DB.run!(st.conn, "DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)")
      :ok
    end)
  end

  # id => {parent, deleted?}
  defp links(st, file) do
    st.conn
    |> DB.all!("SELECT id, parent_id, deleted_at IS NOT NULL FROM versions WHERE node_id = ?", [{:blob, file}])
    |> Map.new(fn [id, parent, deleted] -> {id, {parent, deleted == 1}} end)
  end

  # where a walk up from start ends that skips the nodes skip? holds for:
  # the first node it does not hold for, nil, or where fuel steps end (a
  # cycle in a damaged file)
  defp skip_end(nil, _parent, _skip?, _fuel), do: nil

  defp skip_end(start, parent, skip?, fuel) do
    if fuel <= 0 or not skip?.(start), do: start, else: skip_end(parent.(start), parent, skip?, fuel - 1)
  end

  defp kept_versions(links, keep, head) do
    fuel = map_size(links)
    parent = fn id -> elem(Map.get(links, id, {nil, false}), 0) end
    deleted? = fn id -> match?({_, true}, Map.get(links, id)) end

    live_above = fn p ->
      case skip_end(p, parent, deleted?, fuel) do
        nil -> nil
        e -> if Map.has_key?(links, e) and not deleted?.(e), do: e, else: nil
      end
    end

    up = for {id, {p, false}} <- links, into: %{}, do: {id, live_above.(p)}
    not_tip = for {_, u} <- up, u != nil, into: MapSet.new(), do: u
    steps = min(keep, fuel)

    {kept, _} =
      links
      |> Enum.sort()
      |> Enum.reduce({MapSet.new(), %{}}, fn {id, {_, deleted}}, {kept, budgets} ->
        if deleted or (MapSet.member?(not_tip, id) and head != id) do
          {kept, budgets}
        else
          walk_up(Map.get(up, id), steps, up, MapSet.put(kept, id), budgets)
        end
      end)

    kept
  end

  defp walk_up(nil, _steps, _up, kept, budgets), do: {kept, budgets}
  defp walk_up(_x, 0, _up, kept, budgets), do: {kept, budgets}

  defp walk_up(x, steps, up, kept, budgets) do
    if Map.get(budgets, x, 0) >= steps,
      do: {kept, budgets},
      else: walk_up(Map.get(up, x), steps - 1, up, MapSet.put(kept, x), Map.put(budgets, x, steps))
  end

  def prune!(st, file) do
    case DB.one!(st.conn, "SELECT keep_copies, head_version_id FROM nodes WHERE id = ?", [{:blob, file}]) do
      [nil, _] ->
        :ok

      [keep, head] ->
        links = links(st, file)
        kept = kept_versions(links, max(keep, 0), head)

        signed =
          for [id] <-
                DB.all!(
                  st.conn,
                  "SELECT DISTINCT s.version_id FROM signatures s JOIN versions v ON v.id = s.version_id WHERE v.node_id = ?",
                  [{:blob, file}]
                ),
              into: MapSet.new(),
              do: id

        kept = MapSet.union(kept, signed)
        gone = for {id, {_, false}} <- Enum.sort(links), not MapSet.member?(kept, id), do: id
        remove_versions!(st, file, gone)
    end
  end

  @doc false
  def remove_versions!(_st, _file, []), do: :ok

  def remove_versions!(st, file, gone) do
    links = links(st, file)
    removed = MapSet.new(gone)
    parent = fn id -> elem(Map.get(links, id, {nil, false}), 0) end
    fuel = map_size(links)

    for {id, {p, _}} <- Enum.sort(links),
        not MapSet.member?(removed, id),
        p != nil and MapSet.member?(removed, p) do
      new_parent = skip_end(p, parent, &MapSet.member?(removed, &1), fuel)
      DB.run!(st.conn, "UPDATE versions SET parent_id = ? WHERE id = ?", [Tree.blob_or_nil(new_parent), {:blob, id}])
    end

    for id <- gone, do: DB.run!(st.conn, "UPDATE versions SET parent_id = NULL WHERE id = ?", [{:blob, id}])
    for id <- gone, do: DB.run!(st.conn, "DELETE FROM versions WHERE id = ?", [{:blob, id}])
    :ok
  end

  @doc false
  def rows_module, do: Rows
end

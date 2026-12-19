defmodule Amqhora.Conflict do
  @moduledoc """
  A conflict a merge fixed: what happened (`kind`) and to which node,
  version or signature (`id`).

  Kinds: `:branch` (a file was changed in both copies; the head is one
  copy's version, the other's stays a branch tip), `:renamed` (a node got a
  suffix such as " (2)"), `:cycle`, `:too_deep` and `:orphaned` (a node
  moved to the root, as it closed a cycle, was too deep, or its folder is
  gone), `:renumbered` (a version got a new version string), `:too_long` (a
  version got a new version string, and maybe a new parent, because the
  branch rule gave one longer than 255 bytes), `:restored` (a head came
  back from the trash), `:unsigned` (a signature no longer matched and was
  removed).
  """
  defstruct [:kind, :id]

  @type kind ::
          :branch | :renamed | :cycle | :too_deep | :orphaned | :renumbered | :restored | :unsigned | :too_long
  @type t :: %__MODULE__{kind: kind(), id: Amqhora.ID.t()}
end

defmodule Amqhora.Merge do
  @moduledoc false
  # Merging two copies of a container (SPECIFICATION section 6,
  # spec/Amqhora/Merge.lean): a pure computation of the merged state from
  # the rows of both copies, then one transaction that writes only what
  # differs. A port of the Go library's merge.go: the same steps in the same
  # order, so that the same random draws give the same bytes.

  import Amqhora.State, only: [ensure!: 3]

  alias Amqhora.{Conflict, Container, DB, Domain, ID, Keys, Sealing, State, Validation}

  @root ID.root()

  # the triggers that do not hold halfway through a merge; they come back,
  # unchanged, before the transaction ends
  @guards ~w(nodes_parent_insert nodes_parent_update versions_insert_check versions_immutable
             versions_soft_delete nodes_head_check nodes_soft_delete nodes_hard_delete)

  # --- running a merge across two container processes ---

  @doc false
  # Merges other into c. Both containers are taken in the order of their
  # processes (the lower pid first), so that two merges of the same pair in
  # opposite directions cannot deadlock: the merge runs in c's process, and
  # other's process waits meanwhile, its state lent to c's.
  def merge(%Container{pid: pid} = c, %Container{pid: pid}), do: Container.run(c, fn _ -> [] end)

  def merge(%Container{} = c, %Container{} = other) do
    if other.pid < c.pid do
      case hold(other) do
        {:ok, h} ->
          try do
            Container.run(c, &merge_in!(&1, h.st, h.key))
          after
            release(h)
          end

        error ->
          error
      end
    else
      Container.run(c, fn st ->
        case hold(other) do
          {:ok, h} ->
            try do
              merge_in!(st, h.st, h.key)
            after
              release(h)
            end

          {:error, e} ->
            raise e
        end
      end)
    end
  end

  # makes other's process wait and lends its state and key to the caller
  defp hold(other) do
    me = self()
    ref = make_ref()

    {helper, mref} =
      spawn_monitor(fn ->
        result =
          Container.run(other, fn ost ->
            watch = Process.monitor(me)
            send(me, {ref, :held, self(), ost, State.key()})

            receive do
              {^ref, :release} -> Process.demonitor(watch, [:flush])
              {:DOWN, ^watch, _, _, _} -> :ok
            end

            :ok
          end)

        send(me, {ref, :done, result})
      end)

    receive do
      {^ref, :held, pid, ost, key} ->
        {:ok, %{ref: ref, pid: pid, st: ost, key: key, helper: helper, mref: mref}}

      {^ref, :done, {:error, e}} ->
        Process.demonitor(mref, [:flush])
        {:error, e}

      {:DOWN, ^mref, _, _, _} ->
        {:error, %Amqhora.ClosedError{}}
    end
  end

  defp release(h) do
    send(h.pid, {h.ref, :release})

    receive do
      {:DOWN, ref, _, _, _} when ref == h.mref -> :ok
    end

    receive do
      {ref, :done, _} when ref == h.ref -> :ok
    after
      0 -> :ok
    end
  end

  # the merge in c's process: c's write transaction, other's read
  # transaction inside it, ended before c commits (other may be c's file)
  defp merge_in!(st, ost, okey) do
    State.write(st, fn ->
      before = State.key()

      try do
        DB.exec!(ost.conn, "BEGIN DEFERRED")

        try do
          okey = if okey != nil and key_known?(ost, okey), do: okey, else: nil
          {plan, conflicts} = check!(st, ost, okey)
          apply_checked!(st, plan, ost)
          conflicts
        after
          DB.forget(ost.conn)
          Exqlite.Sqlite3.execute(ost.conn, "ROLLBACK")
        end
      rescue
        e ->
          State.put_key(before)
          reraise e, __STACKTRACE__
      end
    end)
  end

  defp key_known?(ost, key),
    do: DB.flag!(ost.conn, "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)", [{:blob, key.key_id}])

  # --- the checks (SPECIFICATION 3.3, merge) ---

  defp check!(st, ost, okey) do
    ensure!(
      st.info.container_id == ost.info.container_id,
      :other_container,
      "the copies belong to different containers"
    )

    check_root!(st.conn)
    check_root!(ost.conn)
    mine = key_id(st.conn)
    theirs = key_id(ost.conn)
    ensure!(mine == nil or theirs == nil or mine == theirs, :wrong_key, "the copies have different data keys")
    key = State.key() || okey
    ensure!((mine == nil and theirs == nil) or key != nil, :locked, "both copies are locked")
    if State.key() == nil and key != nil, do: State.put_key(key)
    a = load(st.conn, :a)
    b = load(ost.conn, :b)
    m = run(a, b)
    check_chunks!(m, a, b, ost.conn)
    guards = guard_sql!(st.conn)
    {%{a: a, b: b, m: m, guards: guards}, m.conflicts}
  end

  defp check_root!(conn) do
    sound =
      DB.flag!(
        conn,
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1 AND type = 'root' AND parent_id IS NULL) " <>
          "AND NOT EXISTS (SELECT 1 FROM tombstones WHERE id = ?1 AND kind = 'node')",
        [{:blob, @root}]
      )

    ensure!(sound, :corrupt, "the root of a copy is damaged")
  end

  defp key_id(conn), do: DB.value!(conn, "SELECT key_id FROM encryption_keys LIMIT 1")

  # CORRUPT unless every blob the merge copies from other has all its chunks
  defp check_chunks!(m, a, b, oconn) do
    for {hash, blob} <- b.blobs, not Map.has_key?(a.blobs, hash), not MapSet.member?(m.dropped_blobs, hash) do
      overhead = if blob.compression == nil, do: if(blob.sealed, do: Keys.overhead(), else: 0), else: -1

      [n, total, last, wrong, outside] =
        DB.one!(
          oconn,
          "SELECT count(*), coalesce(sum(size), 0), coalesce(max(seq), -1), " <>
            "coalesce(sum(?1 >= 0 AND length(data) != size + ?1), 0), " <>
            "coalesce(sum(seq < 0 OR size NOT BETWEEN 1 AND 67108864), 0) FROM blob_chunks WHERE blob_hash = ?2",
          [overhead, {:blob, unhex(hash)}]
        )

      ensure!(
        total == blob.size and last == n - 1 and wrong == 0 and outside == 0,
        :corrupt,
        "the chunks of #{hash} are damaged"
      )
    end
  end

  defp guard_sql!(conn) do
    marks = Enum.map_join(@guards, ", ", fn _ -> "?" end)
    saved = DB.all!(conn, "SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND name IN (#{marks})", @guards)

    ensure!(
      length(saved) == length(@guards),
      :corrupt,
      "#{length(@guards) - length(saved)} of the triggers a merge suspends are missing"
    )

    Enum.map(saved, &hd/1)
  end

  # --- one copy as a merge sees it, sealed values opened ---

  # a value of any SQLite type as stored: a BLOB as {:blob, bytes}
  defp tagged(v, "blob"), do: {:blob, v}
  defp tagged(v, _), do: v

  defp load(conn, side) do
    %{
      nodes: load_nodes(conn),
      versions: load_versions(conn),
      tombstones: load_tombstones(conn),
      blobs: load_blobs(conn),
      previews: load_previews(conn, side),
      signatures: load_signatures(conn, side),
      properties: load_properties(conn),
      node_properties: load_node_properties(conn),
      extensions: load_extensions(conn),
      keys: load_keys(conn)
    }
    |> then(fn c ->
      {node_t, version_t} = c.tombstones
      c |> Map.delete(:tombstones) |> Map.merge(%{node_tombstones: node_t, version_tombstones: version_t})
    end)
  end

  defp load_nodes(conn) do
    for [
          id,
          parent,
          kind,
          name,
          name_type,
          mac,
          role,
          role_type,
          head,
          w,
          d,
          keep,
          count,
          created,
          updated,
          changed,
          deleted
        ] <-
          DB.all!(
            conn,
            "SELECT id, parent_id, type, name, typeof(name), name_mac, role, typeof(role), head_version_id, " <>
              "is_writable, is_deletable, keep_copies, change_count, created_at, updated_at, changed_at, deleted_at FROM nodes"
          ),
        into: %{} do
      State.stored_ids!([id, parent, head])
      sealed = name_type == "blob"
      Domain.node!(kind, parent, name, sealed, mac, head, w, d, keep, deleted)
      {plain, sealed} = Sealing.open_name(id, name, sealed)

      {id,
       %{
         id: id,
         parent: parent,
         kind: kind,
         name: plain,
         sealed: sealed,
         head: head,
         writable: w == 1,
         deletable: d == 1,
         keep: keep,
         change_count: count,
         created_at: created,
         updated_at: updated,
         changed_at: changed,
         deleted_at: deleted,
         stored_name: tagged(name, name_type),
         stored_mac: mac,
         role: tagged(role, role_type)
       }}
    end
  end

  defp load_versions(conn) do
    for [
          id,
          node,
          parent,
          label,
          hash,
          media_type,
          comment,
          comment_type,
          by,
          by_type,
          created,
          deleted,
          size,
          encryption,
          compression
        ] <-
          DB.all!(
            conn,
            "SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, v.media_type, v.comment, typeof(v.comment), " <>
              "v.created_by, typeof(v.created_by), v.created_at, v.deleted_at, b.size, b.encryption, b.compression " <>
              "FROM versions v JOIN blobs b ON b.hash = v.blob_hash"
          ),
        into: %{} do
      State.stored_ids!([id, node, parent])
      State.stored_text!([label, media_type])
      Domain.version!(label, media_type, hash, comment, comment_type == "blob", by, by_type == "blob")
      Domain.blob!(size, compression, encryption)

      {id,
       %{
         id: id,
         node: node,
         parent: parent,
         version: label,
         hash: Base.encode16(hash, case: :lower),
         size: size,
         media_type: media_type,
         comment: Sealing.open_text("versions.comment", id, comment, comment_type == "blob"),
         created_by: Sealing.open_text("versions.created_by", id, by, by_type == "blob"),
         raw_comment: tagged(comment, comment_type),
         raw_created_by: tagged(by, by_type),
         created_at: created,
         deleted_at: deleted,
         sealed: encryption != nil
       }}
    end
  end

  defp load_tombstones(conn) do
    DB.all!(conn, "SELECT id, kind, node_id, version FROM tombstones")
    |> Enum.reduce({MapSet.new(), %{}}, fn [id, kind, node, version], {nodes, versions} ->
      State.stored_text!(version)
      # an ID of a tombstone that is not 16 bytes is damage (G4)
      State.stored_ids!([id, node])
      Domain.tombstone!(kind, node, version)

      if kind == "node",
        do: {MapSet.put(nodes, id), versions},
        else: {nodes, Map.put(versions, id, %{id: id, node: node, version: version || ""})}
    end)
  end

  defp load_blobs(conn) do
    for [hash, size, compression, ctype, encryption] <-
          DB.all!(conn, "SELECT hash, size, compression, typeof(compression), encryption FROM blobs"),
        into: %{} do
      ensure!(is_binary(hash) and byte_size(hash) == 32, :corrupt, "a content hash is not 32 bytes")
      Domain.blob!(size, compression, encryption)

      {Base.encode16(hash, case: :lower),
       %{size: size, compression: tagged(compression, ctype), sealed: encryption != nil}}
    end
  end

  defp load_previews(conn, side) do
    for [node, max_px, media_type, encryption, data, created] <-
          DB.all!(conn, "SELECT node_id, max_px, media_type, encryption, data, created_at FROM previews"),
        into: %{} do
      State.stored_ids!([node])
      State.stored_text!(media_type)
      Domain.preview!(max_px, media_type, encryption)
      sealed = encryption != nil
      image = if sealed, do: Keys.open!(Sealing.preview_context(node, max_px), data), else: data

      {{node, max_px},
       %{
         node: node,
         max_px: max_px,
         media_type: media_type,
         image: image,
         created_at: created,
         sealed: sealed,
         src: side,
         raw_data: data,
         raw_sealed: sealed
       }}
    end
  end

  defp load_signatures(conn, side) do
    for [id, scope, version, scheme, signer, signer_type, public, public_type, payload, signature, created] <-
          DB.all!(
            conn,
            "SELECT id, scope, version_id, scheme, signer, typeof(signer), public_key, typeof(public_key), payload, " <>
              "signature, created_at FROM signatures"
          ),
        into: %{} do
      State.stored_ids!([id, version])
      Domain.signature!(scope, version, scheme, if(signer_type == "text", do: signer), public, signature)

      {id,
       %{
         id: id,
         scope: scope,
         version: version,
         scheme: scheme,
         signer: tagged(signer, signer_type),
         public_key: tagged(public, public_type),
         # not UTF-8: it matches no version, and the merge removes it
         payload: if(is_binary(payload) and String.valid?(payload), do: payload),
         raw_payload: payload,
         signature: signature,
         created_at: created,
         side: side
       }}
    end
  end

  defp load_properties(conn) do
    for [k, v] <- DB.all!(conn, "SELECT key, value FROM container_properties"), into: %{} do
      State.stored_text!([k, v])
      Domain.property!(k, v)
      {k, v}
    end
  end

  defp load_node_properties(conn) do
    for [node, k, v, type] <- DB.all!(conn, "SELECT node_id, key, value, typeof(value) FROM node_properties"),
        into: %{} do
      State.stored_ids!([node])
      State.stored_text!(k)
      Domain.property!(k, v, type != "text")
      {{node, k}, tagged(v, type)}
    end
  end

  defp load_extensions(conn) do
    for [name, purpose, owner, changed] <-
          DB.all!(conn, "SELECT name, purpose, owner, changed_at FROM extension_tables"),
        into: %{} do
      State.stored_text!([name, purpose, owner])
      Domain.extension!(name, purpose, owner)
      {name, %{purpose: purpose, owner: owner, changed_at: changed}}
    end
  end

  defp load_keys(conn) do
    for [id, key_id, kdf, params, ptype, wrapped, label, ltype, created] <-
          DB.all!(
            conn,
            "SELECT id, key_id, kdf, kdf_params, typeof(kdf_params), wrapped_key, label, typeof(label), created_at " <>
              "FROM encryption_keys"
          ),
        into: %{} do
      # labels and kdf_params pass on as stored, UTF-8 or not
      State.stored_ids!([id, key_id])
      Domain.key!(key_id, kdf, params, label)

      {id,
       %{
         id: id,
         key_id: key_id,
         kdf: kdf,
         kdf_params: tagged(params, ptype),
         wrapped: wrapped,
         label: tagged(label, ltype),
         created_at: created
       }}
    end
  end

  # --- the merged state (steps of SPECIFICATION section 6) ---

  defp run(a, b) do
    m = %{
      a: a,
      b: b,
      nodes: %{},
      node_order: [],
      versions: %{},
      version_order: [],
      previews: [],
      signatures: %{},
      signature_order: [],
      properties: %{},
      node_properties: %{},
      extensions: %{},
      conflicts: [],
      dropped_blobs: MapSet.new(),
      by_file: %{},
      dead_nodes: MapSet.new(),
      dead_versions: %{},
      version_tombstones: [],
      buried: %{},
      all_signatures: %{},
      all_signature_order: [],
      signatures_of: %{}
    }

    m =
      m
      |> merge_tombstones()
      |> merge_nodes()
      |> fix_tree()
      |> merge_versions()
      |> fix_version_strings()
      |> choose_heads()

    m = %{m | conflicts: Enum.filter(Enum.reverse(m.conflicts), &new?(m, &1)) |> Enum.reverse()}

    m =
      m
      |> prune()
      |> merge_previews()
      |> merge_signatures()
      |> merge_properties()
      |> drop_unused_content()

    tombstones =
      (m.dead_nodes |> Enum.sort() |> Enum.map(&%{id: &1, node: nil, version: ""})) ++
        Enum.reverse(m.version_tombstones)

    conflicts =
      m.conflicts
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.sort_by(fn {c, i} -> {Atom.to_string(c.kind), c.id, i} end)
      |> Enum.map(&elem(&1, 0))

    Map.merge(m, %{tombstones: tombstones, conflicts: conflicts})
  end

  defp conflict(m, kind, id), do: %{m | conflicts: [%Conflict{kind: kind, id: id} | m.conflicts]}

  defp sorted_ids(maps), do: maps |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

  # the later time, then the larger ID
  defp later?(t1, id1, t2, id2), do: {t1, id1} > {t2, id2}

  # Merge.isNew: whether x, which steps 4 to 7 found, is new to a
  defp new?(m, %Conflict{kind: kind, id: id}) when kind in [:renamed, :cycle, :too_deep, :orphaned] do
    case m.a.nodes[id] do
      nil ->
        true

      old ->
        n = m.nodes[id]
        if kind == :renamed, do: n != nil and n.name != old.name, else: n != nil and n.parent != old.parent
    end
  end

  defp new?(m, %Conflict{kind: kind, id: id}) when kind in [:renumbered, :too_long] do
    case m.a.versions[id] do
      nil ->
        true

      old ->
        v = m.versions[id]
        v != nil and (v.version != old.version or v.parent != old.parent)
    end
  end

  defp new?(m, %Conflict{kind: :restored, id: id}) do
    old = m.a.versions[id]
    old == nil or old.deleted_at != nil
  end

  defp new?(m, %Conflict{kind: :branch, id: id}) do
    mine = if r = m.a.nodes[id], do: r.head
    theirs = if r = m.b.nodes[id], do: r.head
    head = if n = m.nodes[id], do: n.head
    mine != head or (theirs != nil and m.a.versions[theirs] == nil)
  end

  defp new?(_m, _), do: true

  defp bury(m, t) do
    buried = Map.update(m.buried, t.node, MapSet.new([t.version]), &MapSet.put(&1, t.version))
    %{m | version_tombstones: [t | m.version_tombstones], buried: buried}
  end

  # step 2: the union of the tombstones; of two strings for one version, the later
  defp merge_tombstones(m) do
    dead_nodes = MapSet.union(m.a.node_tombstones, m.b.node_tombstones)

    dead_versions =
      for id <- sorted_ids([m.a.version_tombstones, m.b.version_tombstones]), into: %{} do
        x = m.a.version_tombstones[id]
        y = m.b.version_tombstones[id]

        cond do
          x == nil -> {id, y}
          y == nil -> {id, x}
          later_string(x.version, y.version) == x.version -> {id, x}
          true -> {id, y}
        end
      end

    %{m | dead_nodes: dead_nodes, dead_versions: dead_versions}
  end

  # step 3: the union of the nodes; of two rows, the one changed later
  defp merge_nodes(m) do
    ids = sorted_ids([m.a.nodes, m.b.nodes]) |> Enum.reject(&MapSet.member?(m.dead_nodes, &1))

    nodes =
      for id <- ids, into: %{} do
        x = m.a.nodes[id]
        y = m.b.nodes[id]

        n =
          cond do
            x == nil -> y
            y == nil -> x
            true -> pick_node(x, y)
          end

        {id, %{n | head: nil}}
      end

    %{m | nodes: nodes, node_order: ids}
  end

  defp modify(m, id, changes) do
    n = m.nodes[id]
    %{m | nodes: Map.put(m.nodes, id, Map.merge(%{n | change_count: n.change_count + 1}, changes))}
  end

  defp parent_of(m, id), do: m.nodes[id].parent

  # step 4: orphans, cycles and nodes too deep go to the root; clashing
  # names get suffixes
  defp fix_tree(m) do
    m =
      Enum.reduce(m.node_order, m, fn id, m ->
        n = m.nodes[id]

        if n.kind != "root" and n.parent != nil and m.nodes[n.parent] == nil,
          do: m |> modify(id, %{parent: @root}) |> conflict(:orphaned, id),
          else: m
      end)

    m |> fix_cycles() |> fix_depth() |> fix_names()
  end

  # moves the node of each cycle changed last to the root, the cycles in the
  # order of their first node
  defp fix_cycles(m) do
    {_, on_cycle} =
      m.node_order
      |> Enum.with_index()
      |> Enum.reduce({%{}, MapSet.new()}, fn {x, walk}, {walk_of, on_cycle} ->
        cycle_walk(m, x, walk, walk_of, on_cycle)
      end)

    {m, _} =
      Enum.reduce(m.node_order, {m, on_cycle}, fn id, {m, on_cycle} ->
        {cycle, on_cycle} = take_cycle(m, id, on_cycle, [])

        case cycle do
          [] ->
            {m, on_cycle}

          [first | rest] ->
            mover =
              Enum.reduce(rest, first, fn y, best ->
                if later?(m.nodes[y].changed_at, y, m.nodes[best].changed_at, best), do: y, else: best
              end)

            {m |> modify(mover, %{parent: @root}) |> conflict(:cycle, mover), on_cycle}
        end
      end)

    m
  end

  defp cycle_walk(m, x, walk, walk_of, on_cycle) do
    case m.nodes[x] do
      nil ->
        {walk_of, on_cycle}

      n ->
        case walk_of do
          %{^x => w} ->
            # back at a node of this walk: a cycle through it
            on_cycle = if w == walk, do: mark_cycle(m, x, on_cycle), else: on_cycle
            {walk_of, on_cycle}

          _ ->
            walk_of = Map.put(walk_of, x, walk)
            if n.parent == nil, do: {walk_of, on_cycle}, else: cycle_walk(m, n.parent, walk, walk_of, on_cycle)
        end
    end
  end

  defp mark_cycle(m, y, on_cycle) do
    if MapSet.member?(on_cycle, y), do: on_cycle, else: mark_cycle(m, parent_of(m, y), MapSet.put(on_cycle, y))
  end

  defp take_cycle(m, y, on_cycle, acc) do
    if MapSet.member?(on_cycle, y),
      do: take_cycle(m, parent_of(m, y), MapSet.delete(on_cycle, y), [y | acc]),
      else: {Enum.reverse(acc), on_cycle}
  end

  # Moves, of a path deeper than 255 levels, the node changed last that is
  # not in the root to the root, until no path is deeper: the nodes in ID
  # order, the first one too deep first. Moves only make paths shorter, so
  # each node is checked once, on its path in the tree as it is then.
  defp fix_depth(m) do
    Enum.reduce(m.node_order, m, &fix_depth_of(&2, &1))
  end

  defp fix_depth_of(m, id) do
    path = path_up(m, id, [])

    if length(path) - 1 > Validation.max_depth() do
      # best[i]: the node changed last of the first i + 1 nodes of the path
      best =
        path
        |> Enum.scan(fn y, b -> if later?(m.nodes[y].changed_at, y, m.nodes[b].changed_at, b), do: y, else: b end)
        |> List.to_tuple()

      move_up(m, best, path |> Enum.with_index() |> Map.new(), length(path))
    else
      m
    end
  end

  # Moves, of the first len nodes of the path, the node changed last at
  # depth 2 or deeper (all but the last two) to the root, until the path is
  # not too deep. After a move the path is its nodes up to the mover, then
  # the root, so each move takes constant time and a long chain linear time.
  defp move_up(m, best, index, len) do
    if len - 1 > Validation.max_depth() do
      mover = elem(best, len - 3)
      m = m |> modify(mover, %{parent: @root}) |> conflict(:too_deep, mover)
      move_up(m, best, index, index[mover] + 2)
    else
      m
    end
  end

  # x and the nodes above it, x first
  defp path_up(m, x, acc) do
    case m.nodes[x] do
      %{parent: p} when p != nil -> if m.nodes[p], do: path_up(m, p, [x | acc]), else: Enum.reverse([x | acc])
      _ -> Enum.reverse([x | acc])
    end
  end

  # gives clashing names suffixes; the node changed first keeps its name
  defp fix_names(m) do
    live = Enum.filter(m.node_order, &(m.nodes[&1].deleted_at == nil))

    {named, first} =
      Enum.reduce(live, {%{}, %{}}, fn id, {named, first} ->
        n = m.nodes[id]
        add_name(m, named, first, {n.parent, n.name}, id)
      end)

    by_change =
      live
      |> Enum.reject(&(m.nodes[&1].kind == "root"))
      |> Enum.sort_by(&{m.nodes[&1].changed_at, &1})

    {m, _, _, _} =
      Enum.reduce(by_change, {m, named, first, %{}}, fn id, {m, named, first, tried} ->
        n = m.nodes[id]
        k = {n.parent, n.name}

        if first[k] == id do
          {m, named, first, tried}
        else
          limit = map_size(m.nodes) + 4
          s = free_suffix(named, n, id, max(2, Map.get(tried, k, 0)), limit)
          tried = Map.put(tried, k, s)
          named = Map.update!(named, k, &MapSet.delete(&1, id))
          name = suffixed(n.name, s)
          m = m |> modify(id, %{name: name}) |> conflict(:renamed, id)
          {named, first} = add_name(m, named, first, {n.parent, name}, id)
          {m, named, first, tried}
        end
      end)

    m
  end

  defp add_name(m, named, first, k, id) do
    named = Map.update(named, k, MapSet.new([id]), &MapSet.put(&1, id))

    first =
      case first do
        %{^k => f} ->
          if later?(m.nodes[f].changed_at, f, m.nodes[id].changed_at, id), do: Map.put(first, k, id), else: first

        _ ->
          Map.put(first, k, id)
      end

    {named, first}
  end

  defp free_suffix(named, n, id, s, limit) do
    taken = Map.get(named, {n.parent, suffixed(n.name, s)}, MapSet.new()) |> MapSet.delete(id)
    if s < limit and MapSet.size(taken) > 0, do: free_suffix(named, n, id, s + 1, limit), else: s
  end

  # what a signature of v covers (LOCKED without the key)
  defp payload(v) do
    Amqhora.Signatures.version_payload(%{
      file: v.node,
      id: v.id,
      hash: v.hash,
      size: v.size,
      media_type: v.media_type,
      created_at: v.created_at,
      comment: v.comment,
      created_by: v.created_by,
      sealed: v.sealed
    })
  end

  # step 5: the union of the versions, without those of hard-deleted files;
  # parents follow what either copy pruned
  defp merge_versions(m) do
    signature_ids = sorted_ids([m.a.signatures, m.b.signatures])

    signatures_of =
      Enum.reduce(signature_ids, %{}, fn id, acc ->
        Enum.reduce([m.a.signatures[id], m.b.signatures[id]], acc, fn
          %{version: v} = g, acc when v != nil -> Map.update(acc, v, [g], &(&1 ++ [g]))
          _, acc -> acc
        end)
      end)

    covered = fn v ->
      Enum.any?(Map.get(signatures_of, v.id, []), fn g -> g.payload != nil and g.payload == payload(v) end)
    end

    rows =
      for id <- sorted_ids([m.a.versions, m.b.versions]),
          v = pick_version_of(m.a.versions[id], m.b.versions[id], covered),
          not Map.has_key?(m.dead_versions, id),
          do: v

    merged = Map.new(rows, &{&1.id, &1})

    all_signatures =
      for id <- signature_ids, into: %{} do
        x = m.a.signatures[id]
        y = m.b.signatures[id]

        cond do
          x == nil -> {id, y}
          y == nil -> {id, x}
          true -> {id, pick_signature(x, y, merged)}
        end
      end

    kept = Enum.filter(rows, &(m.nodes[&1.node] != nil))
    live = Map.new(kept, &{&1.id, &1.created_at})
    fuel = map_size(m.a.versions) + map_size(m.b.versions) + 1

    {versions, _memo} =
      Enum.reduce(kept, {%{}, %{}}, fn v, {versions, memo} ->
        {best, memo} =
          Enum.reduce([m.a.versions[v.id], m.b.versions[v.id]], {nil, memo}, fn
            nil, acc ->
              acc

            r, {best, memo} ->
              {p, memo} = resolve_parent(m, live, memo, fuel, r.parent)

              if p != nil and (best == nil or later?(live[p], p, live[best], best)),
                do: {p, memo},
                else: {best, memo}
          end)

        {Map.put(versions, v.id, %{v | parent: best}), memo}
      end)

    m = %{
      m
      | versions: versions,
        version_order: Enum.map(kept, & &1.id),
        all_signatures: all_signatures,
        all_signature_order: signature_ids,
        signatures_of: signatures_of
    }

    m = m.dead_versions |> Map.keys() |> Enum.sort() |> Enum.reduce(m, &bury(&2, m.dead_versions[&1]))

    Enum.reduce(rows, m, fn v, m ->
      if m.nodes[v.node] == nil, do: bury(m, %{id: v.id, node: v.node, version: v.version}), else: m
    end)
  end

  defp pick_version_of(nil, y, _covered), do: y
  defp pick_version_of(x, nil, _covered), do: x
  defp pick_version_of(x, y, covered), do: pick_version(x, y, covered)

  # the nearest of p and its ancestors in either copy that live has; of two,
  # the later one
  defp resolve_parent(_m, _live, memo, 0, _p), do: {nil, memo}
  defp resolve_parent(_m, _live, memo, _fuel, nil), do: {nil, memo}

  defp resolve_parent(m, live, memo, fuel, p) do
    cond do
      Map.has_key?(live, p) ->
        {p, memo}

      Map.has_key?(memo, p) ->
        {memo[p], memo}

      true ->
        created = fn i ->
          cond do
            v = m.a.versions[i] -> v.created_at
            v = m.b.versions[i] -> v.created_at
            true -> 0
          end
        end

        {best, memo} =
          Enum.reduce([m.a.versions[p], m.b.versions[p]], {nil, memo}, fn
            nil, acc ->
              acc

            r, {best, memo} ->
              {q, memo} = resolve_parent(m, live, memo, fuel - 1, r.parent)

              if q != nil and (best == nil or later?(created.(q), q, created.(best), best)),
                do: {q, memo},
                else: {best, memo}
          end)

        {best, Map.put(memo, p, best)}
    end
  end

  # every version above p
  defp version_ancestors(m, p), do: version_ancestors(m, p, map_size(m.versions), [])
  defp version_ancestors(_m, nil, _fuel, acc), do: acc
  defp version_ancestors(_m, _p, 0, acc), do: acc

  defp version_ancestors(m, p, fuel, acc) do
    case m.versions[p] do
      nil -> [p | acc]
      v -> version_ancestors(m, v.parent, fuel - 1, [p | acc])
    end
  end

  # step 6: a version whose string is taken, or that no longer descends from
  # its parent's, gets a new one
  defp fix_version_strings(m) do
    by_file =
      Enum.reduce(Enum.reverse(m.version_order), %{}, fn id, acc ->
        Map.update(acc, m.versions[id].node, [id], &[id | &1])
      end)

    m = %{m | by_file: by_file}
    count = map_size(m.versions)

    # parents before their children (device clocks may disagree), then the earliest
    {depth, _} = Enum.reduce(m.version_order, {%{}, nil}, fn id, {d, _} -> {version_depth(m, id, count, d), nil} end)

    order =
      Enum.sort_by(m.version_order, fn id ->
        v = m.versions[id]
        {depth[id], v.created_at, id}
      end)

    children =
      Enum.reduce(m.version_order, %{}, fn id, acc ->
        v = m.versions[id]
        if v.parent != nil, do: Map.update(acc, {v.node, v.parent}, 1, &(&1 + 1)), else: acc
      end)

    {m, _children} =
      Enum.reduce(order, {m, children}, fn id, {m, children} ->
        v = m.versions[id]
        buried = Map.get(m.buried, v.node, MapSet.new())
        taken = MapSet.member?(buried, v.version) or earliest(m, v.node, v.version) != id
        parent_string = if p = v.parent && m.versions[v.parent], do: p.version

        if not taken and descends_from?(parent_string, v.version) do
          {m, children}
        else
          {parent, label, long} = renumber(m, v, children)

          children =
            if parent != v.parent do
              children
              |> then(&if v.parent != nil, do: Map.update(&1, {v.node, v.parent}, -1, fn c -> c - 1 end), else: &1)
              |> then(&if parent != nil, do: Map.update(&1, {v.node, parent}, 1, fn c -> c + 1 end), else: &1)
            else
              children
            end

          m = %{m | versions: Map.put(m.versions, id, %{v | parent: parent, version: label})}
          {conflict(m, if(long, do: :too_long, else: :renumbered), id), children}
        end
      end)

    m
  end

  defp version_depth(m, id, fuel, depth) do
    if Map.has_key?(depth, id) do
      depth
    else
      v = m.versions[id]

      {d, depth} =
        cond do
          v.parent == nil -> {0, depth}
          m.versions[v.parent] == nil or fuel == 0 -> {1, depth}
          true -> depth |> then(&version_depth(m, v.parent, fuel - 1, &1)) |> then(&{&1[v.parent] + 1, &1})
        end

      Map.put(depth, id, min(d, map_size(m.versions)))
    end
  end

  defp file_versions(m, node), do: Enum.map(Map.get(m.by_file, node, []), &m.versions[&1])

  # the earliest version of the file that holds s, or nil
  defp earliest(m, node, s) do
    case m |> file_versions(node) |> Enum.filter(&(&1.version == s)) do
      [] -> nil
      held -> Enum.min_by(held, &{&1.created_at, &1.id}).id
    end
  end

  # whether a tombstone or a version but v holds s
  defp used?(m, s, v) do
    MapSet.member?(Map.get(m.buried, v.node, MapSet.new()), s) or
      Enum.any?(file_versions(m, v.node), &(&1.id != v.id and &1.version == s))
  end

  # whether a string a tombstone or a version but v holds starts with prefix.number.
  defp branch?(m, prefix, number, v) do
    start = prefix <> "." <> number <> "."

    Enum.any?(Map.get(m.buried, v.node, MapSet.new()), &String.starts_with?(&1, start)) or
      Enum.any?(file_versions(m, v.node), &(&1.id != v.id and String.starts_with?(&1.version, start)))
  end

  # v's new parent and string, and whether the branch rule gave one longer
  # than 255 bytes (Merge.renumber)
  defp renumber(m, v, children) do
    top = fn -> first_free(m, v, 1) end
    p = if v.parent != nil, do: m.versions[v.parent]

    cond do
      p == nil or p.id == v.id ->
        {nil, top.(), false}

      byte_size(s = branch_rule(m, v, p, children)) <= Validation.max_version_bytes() ->
        {p.id, s, false}

      true ->
        case renumber_up(m, v, p, map_size(m.versions)) do
          {q, s} -> {q, s, true}
          nil -> {nil, top.(), true}
        end
    end
  end

  defp first_free(m, v, n) do
    s = Integer.to_string(n)
    if used?(m, s, v), do: first_free(m, v, n + 1), else: s
  end

  # the smallest free string with q's numbers and a larger last one, at q
  # or further up, the first that fits
  defp renumber_up(_m, _v, nil, _fuel), do: nil
  defp renumber_up(_m, _v, _q, 0), do: nil

  defp renumber_up(m, v, q, fuel) do
    if q.id == v.id do
      nil
    else
      s = next_free(m, v, Amqhora.Content.increment_label(q.version))

      cond do
        byte_size(s) <= Validation.max_version_bytes() -> {q.id, s}
        q.parent == nil -> nil
        true -> renumber_up(m, v, m.versions[q.parent], fuel - 1)
      end
    end
  end

  defp next_free(m, v, s), do: if(used?(m, s, v), do: next_free(m, v, Amqhora.Content.increment_label(s)), else: s)

  # p's string incremented if free and p has no other child, else the first
  # free branch p.b.1
  defp branch_rule(m, v, p, children) do
    has_child = Map.get(children, {v.node, p.id}, 0) >= 2
    inc = Amqhora.Content.increment_label(p.version)

    if not has_child and not used?(m, inc, v) do
      inc
    else
      b = first_branch(m, p.version, v, 1)
      p.version <> "." <> Integer.to_string(b) <> ".1"
    end
  end

  defp first_branch(m, prefix, v, b),
    do: if(branch?(m, prefix, Integer.to_string(b), v), do: first_branch(m, prefix, v, b + 1), else: b)

  # step 7: the head of each file
  defp choose_heads(m) do
    Enum.reduce(m.node_order, m, fn id, m ->
      if m.nodes[id].kind == "file", do: choose_head(m, id), else: m
    end)
  end

  defp choose_head(m, id) do
    own = Map.get(m.by_file, id, [])
    owned? = fn i -> i in own end
    alive? = fn i -> owned?.(i) and m.versions[i].deleted_at == nil end

    heads =
      [m.a.nodes[id], m.b.nodes[id]]
      |> Enum.filter(&(&1 != nil and &1.head != nil and owned?.(&1.head)))
      |> Enum.map(&%{updated: &1.updated_at, created: m.versions[&1.head].created_at, head: &1.head})
      |> Enum.sort_by(&{&1.updated, &1.created, &1.head}, :desc)

    latest = fn alive ->
      own
      |> Enum.map(&m.versions[&1])
      |> Enum.reject(&(alive and &1.deleted_at != nil))
      |> case do
        [] -> nil
        vs -> Enum.max_by(vs, &{&1.created_at, &1.id}).id
      end
    end

    choice =
      Enum.find_value(heads, fn h -> if alive?.(h.head), do: h.head end) || latest.(true) ||
        (heads != [] && hd(heads).head) || latest.(false)

    m =
      case heads do
        [%{head: x}, %{head: y}] when x != y ->
          if y not in version_ancestors(m, m.versions[x].parent) and x not in version_ancestors(m, m.versions[y].parent),
            do: conflict(m, :branch, id),
            else: m

        _ ->
          m
      end

    m = %{m | nodes: Map.update!(m.nodes, id, &%{&1 | head: choice})}

    if choice != nil and not alive?.(choice) do
      m = %{m | versions: Map.update!(m.versions, choice, &%{&1 | deleted_at: nil})}
      conflict(m, :restored, choice)
    else
      m
    end
  end

  # step 8: pruning again, for every writable file
  defp prune(m) do
    signatures = m.all_signatures
    signed = for {_, %{version: v}} <- signatures, v != nil, into: MapSet.new(), do: v
    m = %{m | signatures: signatures, signature_order: m.all_signature_order}

    Enum.reduce(m.node_order, m, fn id, m ->
      n = m.nodes[id]
      if n.kind == "file" and n.writable, do: remove_versions(m, id, pruned(m, n, signed), signed), else: m
    end)
  end

  # the versions of n that pruning removes; signed versions stay
  defp pruned(_m, %{keep: nil}, _signed), do: []

  defp pruned(m, n, signed) do
    k = max(n.keep, 0)
    live = m |> file_versions(n.id) |> Enum.filter(&(&1.deleted_at == nil))
    fuel = map_size(m.versions)
    parent = fn id -> if v = m.versions[id], do: v.parent end
    deleted? = fn id -> (v = m.versions[id]) != nil and v.deleted_at != nil end

    up = fn x ->
      above = skip_end(parent.(x), parent, deleted?, fuel)
      if above != nil and (m.versions[above] == nil or m.versions[above].deleted_at != nil), do: nil, else: above
    end

    below =
      Enum.reduce(live, MapSet.new(), fn w, below -> mark_below(up, up.(w.id), below) end)

    {kept, _} =
      Enum.reduce(live, {MapSet.new(), %{}}, fn anchor, {kept, budgets} ->
        if MapSet.member?(below, anchor.id) and n.head != anchor.id do
          {kept, budgets}
        else
          budget_walk(up.(anchor.id), k, up, MapSet.put(kept, anchor.id), budgets)
        end
      end)

    for v <- live, not MapSet.member?(kept, v.id), not MapSet.member?(signed, v.id), do: v.id
  end

  defp mark_below(_up, nil, below), do: below

  defp mark_below(up, x, below) do
    if MapSet.member?(below, x), do: below, else: mark_below(up, up.(x), MapSet.put(below, x))
  end

  defp budget_walk(nil, _steps, _up, kept, budgets), do: {kept, budgets}
  defp budget_walk(_x, 0, _up, kept, budgets), do: {kept, budgets}

  defp budget_walk(x, steps, up, kept, budgets) do
    if Map.get(budgets, x, 0) >= steps,
      do: {kept, budgets},
      else: budget_walk(up.(x), steps - 1, up, MapSet.put(kept, x), Map.put(budgets, x, steps))
  end

  defp skip_end(nil, _parent, _skip?, _fuel), do: nil

  defp skip_end(start, parent, skip?, fuel) do
    if fuel <= 0 or not skip?.(start), do: start, else: skip_end(parent.(start), parent, skip?, fuel - 1)
  end

  # State.removeVersions: tombstones, parents move up, signatures go
  defp remove_versions(m, _file, [], _signed), do: m

  defp remove_versions(m, file, gone, signed) do
    own = Map.get(m.by_file, file, [])
    out = MapSet.new(gone)
    before = Map.new(own, &{&1, m.versions[&1].parent})
    kept = Enum.reject(own, &MapSet.member?(out, &1))

    parents =
      Enum.map(kept, fn id ->
        skip_end(before[id], &Map.get(before, &1), &MapSet.member?(out, &1), map_size(before))
      end)

    m =
      Enum.reduce(gone, m, fn id, m ->
        v = m.versions[id]
        m = %{m | versions: Map.delete(m.versions, id)}
        bury(m, %{id: id, node: v.node, version: v.version})
      end)

    versions =
      Enum.zip(kept, parents)
      |> Enum.reduce(m.versions, fn {id, p}, vs -> Map.update!(vs, id, &%{&1 | parent: p}) end)

    m = %{m | versions: versions, by_file: Map.put(m.by_file, file, kept)}

    if Enum.any?(gone, &MapSet.member?(signed, &1)) do
      signatures =
        for {id, g} <- m.signatures, not (g.version != nil and MapSet.member?(out, g.version)), into: %{}, do: {id, g}

      %{m | signatures: signatures}
    else
      m
    end
  end

  # step 9, previews: the later, then sealed, then the larger image;
  # previews of sealed content are sealed
  defp merge_previews(m) do
    keys = sorted_keys([m.a.previews, m.b.previews])
    sealed_nodes = for {_, v} <- m.versions, v.sealed, into: MapSet.new(), do: v.node

    previews =
      for k <- keys,
          p = pick_preview_of(m.a.previews[k], m.b.previews[k]),
          m.nodes[p.node] != nil do
        if MapSet.member?(sealed_nodes, p.node) and not p.sealed, do: %{p | sealed: true}, else: p
      end

    %{m | previews: previews}
  end

  defp sorted_keys(maps), do: maps |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

  defp pick_preview_of(nil, y), do: y
  defp pick_preview_of(x, nil), do: x
  defp pick_preview_of(x, y), do: pick_preview(x, y)

  # step 9, signatures: those of versions that are gone go too; those whose
  # payload no longer matches are removed (unsigned)
  defp merge_signatures(m) do
    Enum.reduce(m.signature_order, m, fn id, m ->
      g = m.signatures[id]

      cond do
        g == nil or g.version == nil ->
          m

        m.versions[g.version] == nil ->
          %{m | signatures: Map.delete(m.signatures, id)}

        g.payload == nil or payload(m.versions[g.version]) != g.payload ->
          m = %{m | signatures: Map.delete(m.signatures, id)}
          if m.a.signatures[id] != nil, do: conflict(m, :unsigned, id), else: m

        true ->
          m
      end
    end)
  end

  # step 9, properties: the union; of two values, the larger. The register:
  # per name, the later entry
  defp merge_properties(m) do
    properties =
      Enum.reduce(m.b.properties, m.a.properties, fn {k, y}, acc ->
        case acc do
          %{^k => x} when x >= y -> acc
          _ -> Map.put(acc, k, y)
        end
      end)

    extensions =
      Enum.reduce(m.b.extensions, m.a.extensions, fn {name, y}, acc ->
        case acc do
          %{^name => x} -> if later_extension?(y, x), do: Map.put(acc, name, y), else: acc
          _ -> Map.put(acc, name, y)
        end
      end)

    from_a = for {{node, _} = k, x} <- m.a.node_properties, m.nodes[node] != nil, into: %{}, do: {k, x}

    node_properties =
      Enum.reduce(m.b.node_properties, from_a, fn {{node, _} = k, y}, acc ->
        cond do
          m.nodes[node] == nil -> acc
          not Map.has_key?(acc, k) or cmp_value(acc[k], y) < 0 -> Map.put(acc, k, y)
          true -> acc
        end
      end)

    %{m | properties: properties, extensions: extensions, node_properties: node_properties}
  end

  # step 9, content: only content a merged version uses stays
  defp drop_unused_content(m) do
    used = for {_, v} <- m.versions, into: MapSet.new(), do: v.hash

    dropped =
      for side <- [m.a, m.b], {hash, _} <- side.blobs, not MapSet.member?(used, hash), into: MapSet.new(), do: hash

    %{m | dropped_blobs: dropped}
  end

  # --- writing the merged state over a, only what differs ---

  # This copy passed its checks when it was opened to write, so a CHECK
  # constraint that fails while the merge writes failed on a value from the
  # other copy, which may have been opened read-only (R10): damage.
  defp apply_checked!(st, plan, ost) do
    apply!(st, plan, ost)
  rescue
    e in Amqhora.SQLiteError ->
      if String.starts_with?(e.message, "CHECK constraint failed"),
        do: State.fail!(:corrupt, "the other copy holds a value outside the schema: " <> e.message),
        else: reraise(e, __STACKTRACE__)
  end

  defp apply!(st, %{m: m, a: a, b: b, guards: saved}, ost) do
    conn = st.conn
    DB.forget(conn)

    try do
      for g <- @guards, do: DB.exec!(conn, "DROP TRIGGER IF EXISTS " <> g)
      merge_content!(conn, m, a, b, ost.conn)
      merge_node_rows!(st, m, a)

      for {{node, key}, v} <- m.node_properties,
          a.node_properties[{node, key}] == nil or cmp_value(a.node_properties[{node, key}], v) != 0 do
        DB.run!(conn, "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", [
          {:blob, node},
          key,
          v
        ])
      end

      merge_version_rows!(conn, m, a)

      for hash <- m.dropped_blobs,
          Map.has_key?(a.blobs, hash),
          do: DB.run!(conn, "DELETE FROM blobs WHERE hash = ?", [{:blob, unhex(hash)}])

      merge_preview_rows!(st, m, a)
      merge_signature_rows!(conn, m, a)

      for {k, v} <- m.properties,
          a.properties[k] != v,
          do: DB.run!(conn, "INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", [k, v])

      for {name, e} <- m.extensions,
          not (Map.has_key?(a.extensions, name) and same_extension?(a.extensions[name], e)) do
        DB.run!(
          conn,
          "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
          [
            name,
            e.purpose,
            e.owner,
            e.changed_at
          ]
        )
      end

      for {id, k} <- b.keys do
        case a.keys[id] do
          nil ->
            DB.run!(
              conn,
              "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) " <>
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
              [{:blob, k.id}, {:blob, k.key_id}, k.kdf, k.kdf_params, {:blob, k.wrapped}, k.label, k.created_at]
            )

          mine ->
            # the same wrapping: the larger label by bytes wins, so the
            # result is the same in both directions
            if label_order(k.label, mine.label) > 0,
              do: DB.run!(conn, "UPDATE encryption_keys SET label = ? WHERE id = ?", [k.label, {:blob, k.id}])
        end
      end

      merge_tombstone_rows!(conn, m, a)
      Enum.each(saved, &DB.exec!(conn, &1))
    after
      DB.forget(conn)
    end
  end

  # what only b has, copied one chunk at a time and as stored
  defp merge_content!(conn, m, a, b, oconn) do
    for {hash, blob} <- b.blobs, not Map.has_key?(a.blobs, hash), not MapSet.member?(m.dropped_blobs, hash) do
      h = unhex(hash)

      DB.run!(conn, "INSERT INTO blobs (hash, size, compression, encryption) VALUES (?, ?, ?, ?)", [
        {:blob, h},
        blob.size,
        blob.compression,
        if(blob.sealed, do: Sealing.encryption())
      ])

      for [seq, size, data] <-
            DB.all!(oconn, "SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [{:blob, h}]) do
        DB.run!(conn, "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)", [
          {:blob, h},
          seq,
          size,
          {:blob, data}
        ])
      end
    end
  end

  # What moves, is renamed, changes its trash state or goes is first taken
  # out of the unique names (deleted_at -1, with the guards off).
  defp merge_node_rows!(st, m, a) do
    conn = st.conn

    for {id, n} <- a.nodes, n.kind != "root" do
      f = m.nodes[id]

      if f == nil or f.parent != n.parent or f.name != n.name or f.deleted_at != n.deleted_at or f.sealed != n.sealed,
        do: DB.run!(conn, "UPDATE nodes SET deleted_at = -1 WHERE id = ?", [{:blob, id}])
    end

    added = Enum.reject(m.node_order, &Map.has_key?(a.nodes, &1))
    {depth, _} = Enum.reduce(added, {%{}, nil}, fn id, {d, _} -> {node_depth(m, id, d), nil} end)

    for id <- Enum.sort_by(added, &depth[&1]) do
      n = m.nodes[id]

      DB.run!(
        conn,
        "INSERT INTO nodes (id, parent_id, type, name, role, created_at, updated_at, changed_at, deleted_at) " <>
          "VALUES (?, ?, ?, 'merge', ?, ?, ?, ?, -1)",
        [{:blob, id}, blob(n.parent), n.kind, n.role, n.created_at, n.updated_at, n.changed_at]
      )
    end

    for id <- m.node_order, n = m.nodes[id], not same_node_row?(n, a.nodes[id]) do
      {name, mac} = stored_name(st, n)

      DB.run!(
        conn,
        "UPDATE nodes SET parent_id = ?, name = ?, name_mac = ?, role = ?, keep_copies = ?, is_writable = ?, " <>
          "is_deletable = ?, change_count = ?, created_at = ?, updated_at = ?, changed_at = ?, deleted_at = ? WHERE id = ?",
        [
          blob(n.parent),
          name,
          mac,
          n.role,
          n.keep,
          n.writable,
          n.deletable,
          n.change_count,
          n.created_at,
          n.updated_at,
          n.changed_at,
          n.deleted_at,
          {:blob, id}
        ]
      )
    end

    for {id, _} <- a.nodes, m.nodes[id] == nil, do: DB.run!(conn, "DELETE FROM nodes WHERE id = ?", [{:blob, id}])
  end

  defp node_depth(m, id, depth) do
    cond do
      Map.has_key?(depth, id) ->
        depth

      m.nodes[id].parent == nil ->
        Map.put(depth, id, 0)

      true ->
        p = m.nodes[id].parent
        depth = node_depth(m, p, depth)
        Map.put(depth, id, depth[p] + 1)
    end
  end

  defp same_node_row?(_n, nil), do: false

  defp same_node_row?(n, x) do
    x.parent == n.parent and x.name == n.name and x.sealed == n.sealed and cmp_value(x.role, n.role) == 0 and
      x.keep == n.keep and x.writable == n.writable and x.deletable == n.deletable and
      x.change_count == n.change_count and x.created_at == n.created_at and x.updated_at == n.updated_at and
      x.changed_at == n.changed_at and x.deleted_at == n.deleted_at
  end

  # the name and name_mac to store: the row's own if the name did not
  # change, else sealed anew or plain
  defp stored_name(st, n) do
    same =
      case n.stored_name do
        {:blob, sealed} ->
          key = State.key()

          n.sealed and key != nil and
            Keys.open_with(key.seal, key.key_id, Sealing.name_context(n.id), sealed) == {:ok, n.name}

        text when is_binary(text) ->
          not n.sealed and text == n.name

        _ ->
          false
      end

    if same do
      {n.stored_name, blob(n.stored_mac)}
    else
      # a damaged copy: a sealed name in a container without keys
      ensure!(not n.sealed or State.key() != nil, :locked, "the container is locked")
      {value, mac} = Sealing.stored_name(st, n.id, n.name, n.sealed)
      {value, blob(mac)}
    end
  end

  # A version string that changes or goes first becomes one no final
  # string can be (two numbers), so the unique strings hold; then new
  # versions, parents first; then the changes; then what goes.
  defp merge_version_rows!(conn, m, a) do
    stored =
      MapSet.new(Enum.map(Map.values(a.versions), & &1.version) ++ Enum.map(Map.values(m.versions), & &1.version))

    Enum.reduce(Enum.sort(Map.keys(a.versions)), 0, fn id, temporary ->
      v = a.versions[id]
      f = m.versions[id]

      if f == nil or f.version != v.version do
        temporary = next_temporary(stored, temporary + 1)

        DB.run!(conn, "UPDATE versions SET version = ? WHERE id = ?", [
          "1." <> Integer.to_string(temporary),
          {:blob, id}
        ])

        temporary
      else
        temporary
      end
    end)

    added =
      m.version_order
      |> Enum.filter(&(Map.has_key?(m.versions, &1) and not Map.has_key?(a.versions, &1)))
      |> Enum.map(&m.versions[&1])
      |> Enum.sort_by(&{&1.created_at, &1.id})

    for v <- added do
      DB.run!(
        conn,
        "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, " <>
          "created_at, deleted_at) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
        [
          {:blob, v.id},
          {:blob, v.node},
          v.version,
          {:blob, unhex(v.hash)},
          v.media_type,
          v.raw_comment,
          v.raw_created_by,
          v.created_at,
          v.deleted_at
        ]
      )
    end

    for id <- m.version_order, v = m.versions[id], v != nil, not same_version_row?(v, a.versions[id]) do
      DB.run!(
        conn,
        "UPDATE versions SET parent_id = ?, version = ?, blob_hash = ?, comment = ?, created_by = ?, deleted_at = ? " <>
          "WHERE id = ?",
        [blob(v.parent), v.version, {:blob, unhex(v.hash)}, v.raw_comment, v.raw_created_by, v.deleted_at, {:blob, id}]
      )
    end

    for id <- m.node_order, n = m.nodes[id], n.kind == "file" do
      old = if x = a.nodes[id], do: x.head

      if n.head != old,
        do: DB.run!(conn, "UPDATE nodes SET head_version_id = ? WHERE id = ?", [blob(n.head), {:blob, id}])
    end

    gone = for {id, _} <- a.versions, m.versions[id] == nil, do: id
    for id <- gone, do: DB.run!(conn, "UPDATE versions SET parent_id = NULL WHERE id = ?", [{:blob, id}])
    for id <- gone, do: DB.run!(conn, "DELETE FROM versions WHERE id = ?", [{:blob, id}])
  end

  defp next_temporary(stored, t),
    do: if(MapSet.member?(stored, "1." <> Integer.to_string(t)), do: next_temporary(stored, t + 1), else: t)

  defp same_version_row?(_v, nil), do: false

  defp same_version_row?(v, x) do
    x.parent == v.parent and x.version == v.version and x.hash == v.hash and x.deleted_at == v.deleted_at and
      cmp_value(x.raw_comment, v.raw_comment) == 0 and cmp_value(x.raw_created_by, v.raw_created_by) == 0
  end

  # previews: what differs from this copy's; previews of sealed content are sealed
  defp merge_preview_rows!(st, m, a) do
    keep =
      for p <- m.previews, into: MapSet.new() do
        k = {p.node, p.max_px}
        x = a.previews[k]

        unless x != nil and p.src == :a and p.sealed == p.raw_sealed do
          {data, encryption} =
            cond do
              not p.sealed -> {p.raw_data, nil}
              p.raw_sealed -> {p.raw_data, Sealing.encryption()}
              true -> {Keys.seal(st, Sealing.preview_context(p.node, p.max_px), p.image), Sealing.encryption()}
            end

          DB.run!(
            st.conn,
            "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) " <>
              "VALUES (?, ?, ?, ?, ?, ?)",
            [{:blob, p.node}, p.max_px, p.media_type, encryption, {:blob, data}, p.created_at]
          )
        end

        k
      end

    for {{node, max_px} = k, _} <- a.previews,
        not MapSet.member?(keep, k),
        do: DB.run!(st.conn, "DELETE FROM previews WHERE node_id = ? AND max_px = ?", [{:blob, node}, max_px])
  end

  defp merge_signature_rows!(conn, m, a) do
    for {id, _} <- a.signatures,
        m.signatures[id] == nil,
        do: DB.run!(conn, "DELETE FROM signatures WHERE id = ?", [{:blob, id}])

    for {id, g} <- m.signatures, not (g.side == :a and Map.has_key?(a.signatures, id)) do
      if Map.has_key?(a.signatures, id), do: DB.run!(conn, "DELETE FROM signatures WHERE id = ?", [{:blob, id}])

      DB.run!(
        conn,
        "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) " <>
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [
          {:blob, id},
          g.scope,
          blob(g.version),
          g.scheme,
          g.signer,
          g.public_key,
          {:blob, g.raw_payload},
          {:blob, g.signature},
          g.created_at
        ]
      )
    end
  end

  # tombstones this copy does not have as they are; removing nodes and
  # versions above wrote some too (a trigger), which are written again here
  defp merge_tombstone_rows!(conn, m, a) do
    for t <- m.tombstones do
      skip =
        if t.node == nil,
          do: MapSet.member?(a.node_tombstones, t.id),
          else: a.version_tombstones[t.id] == t

      unless skip do
        {kind, version} = if t.node == nil, do: {"node", nil}, else: {"version", t.version}

        DB.run!(conn, "INSERT OR REPLACE INTO tombstones (id, kind, node_id, version) VALUES (?, ?, ?, ?)", [
          {:blob, t.id},
          kind,
          blob(t.node),
          version
        ])
      end
    end
  end

  # --- orders and helpers ---

  defp blob(nil), do: nil
  defp blob(b), do: {:blob, b}

  defp unhex(hash), do: Base.decode16!(hash, case: :lower)

  defp cmp(x, y) when x < y, do: -1
  defp cmp(x, y) when x > y, do: 1
  defp cmp(_, _), do: 0

  # nil first
  defp cmp_opt(nil, nil), do: 0
  defp cmp_opt(nil, _), do: -1
  defp cmp_opt(_, nil), do: 1
  defp cmp_opt(x, y), do: cmp(x, y)

  defp cmp_bool(x, x), do: 0
  defp cmp_bool(false, true), do: -1
  defp cmp_bool(true, false), do: 1

  # values of any SQLite type as SQLite orders them: NULL, numbers (an
  # integer before an equal real), text by bytes, BLOBs by bytes
  defp cmp_value(x, y) do
    rank = fn
      nil -> 0
      n when is_number(n) -> 1
      b when is_binary(b) -> 2
      {:blob, _} -> 3
    end

    case {rank.(x), rank.(y)} do
      {r, r} ->
        case {x, y} do
          {{:blob, p}, {:blob, q}} -> cmp(p, q)
          {p, q} when is_integer(p) and is_float(q) -> if p == q, do: -1, else: cmp(p, q)
          {p, q} when is_float(p) and is_integer(q) -> if p == q, do: 1, else: cmp(p, q)
          {p, q} -> cmp(p, q)
        end

      {rx, ry} ->
        cmp(rx, ry)
    end
  end

  # Merge.nodeOrder, then the role
  defp node_order(x, y) do
    Enum.find_value(
      [
        fn -> cmp(x.changed_at, y.changed_at) end,
        fn -> cmp(x.change_count, y.change_count) end,
        fn -> cmp(x.name, y.name) end,
        fn -> cmp_opt(x.deleted_at, y.deleted_at) end,
        fn -> cmp_opt(x.parent, y.parent) end,
        fn -> cmp_bool(x.deletable, y.deletable) end,
        fn -> cmp_bool(x.writable, y.writable) end,
        fn -> cmp_opt(x.keep, y.keep) end,
        fn -> cmp_bool(x.sealed, y.sealed) end,
        fn -> cmp_value(x.role, y.role) end
      ],
      0,
      fn f -> if (r = f.()) != 0, do: r end
    )
  end

  defp pick_node(x, y) do
    w = if node_order(x, y) < 0, do: y, else: x

    %{
      w
      | change_count: max(x.change_count, y.change_count),
        updated_at: max(x.updated_at, y.updated_at),
        created_at: min(x.created_at, y.created_at),
        # a sealed name stays sealed, as sealed content does
        sealed: x.sealed or y.sealed
    }
  end

  # of two strings for one version, the longer, then the larger
  defp later_string(x, y) do
    cond do
      byte_size(x) != byte_size(y) -> if byte_size(x) > byte_size(y), do: x, else: y
      x < y -> y
      true -> x
    end
  end

  defp pick_version(x, y, covered) do
    content =
      if x.hash != y.hash do
        {sealed_row, plain_row} = if x.sealed, do: {x, y}, else: {y, x}
        if covered.(plain_row) and not covered.(sealed_row), do: plain_row, else: sealed_row
      else
        x
      end

    deleted = if cmp_opt(x.deleted_at, y.deleted_at) < 0, do: y.deleted_at, else: x.deleted_at
    %{content | deleted_at: deleted, version: later_string(x.version, y.version)}
  end

  # by data, not by side: the one whose payload matches the merged version,
  # if exactly one does; otherwise the larger by payload, signature, public
  # key, signer (none first) and creation time; of two equal rows, x
  defp pick_signature(x, y, merged) do
    matches = fn g ->
      v = g.version && merged[g.version]
      v != nil and g.payload != nil and payload(v) == g.payload
    end

    mx = matches.(x)
    my = matches.(y)

    if mx != my do
      if mx, do: x, else: y
    else
      o =
        Enum.find_value(
          [
            fn -> cmp(x.raw_payload, y.raw_payload) end,
            fn -> cmp(x.signature, y.signature) end,
            fn -> cmp(bytes_of(x.public_key), bytes_of(y.public_key)) end,
            fn -> cmp_bool(x.signer != nil, y.signer != nil) end,
            fn -> cmp(bytes_of(x.signer), bytes_of(y.signer)) end,
            fn -> cmp(x.created_at, y.created_at) end
          ],
          0,
          fn f -> if (r = f.()) != 0, do: r end
        )

      if o < 0, do: y, else: x
    end
  end

  # the bytes of a TEXT or BLOB value, "" for anything else (as Go's nil)
  defp bytes_of({:blob, b}), do: b
  defp bytes_of(b) when is_binary(b), do: b
  defp bytes_of(_), do: <<>>

  defp pick_preview(x, y) do
    o =
      Enum.find_value(
        [
          fn -> cmp(x.created_at, y.created_at) end,
          fn -> cmp_bool(x.sealed, y.sealed) end,
          fn -> cmp(x.image, y.image) end
        ],
        0,
        fn f -> if (r = f.()) != 0, do: r end
      )

    if o < 0, do: y, else: x
  end

  defp later_extension?(x, y) do
    cond do
      x.changed_at != y.changed_at -> x.changed_at > y.changed_at
      x.purpose != y.purpose -> x.purpose > y.purpose
      x.owner == nil != (y.owner == nil) -> y.owner == nil
      true -> x.owner != nil and x.owner > y.owner
    end
  end

  defp same_extension?(x, y), do: not later_extension?(x, y) and not later_extension?(y, x)

  # key labels: no label first, then by bytes
  defp label_order(x, y) do
    bx = label_bytes(x)
    by = label_bytes(y)

    cond do
      bx == nil != (by == nil) -> if bx == nil, do: -1, else: 1
      true -> cmp(bx, by)
    end
  end

  defp label_bytes({:blob, b}), do: b
  defp label_bytes(b) when is_binary(b), do: b
  defp label_bytes(_), do: nil

  # State.descendsFrom: whether version string v can be a child of parent
  defp descends_from?(nil, _v), do: true

  defp descends_from?(parent, v) do
    ps = String.split(parent, ".")
    vs = String.split(v, ".")
    k = length(ps) - 1

    if Enum.take(ps, k) != Enum.take(vs, k) or length(vs) < k or length(ps) > length(vs) do
      false
    else
      order = compare_numbers(Enum.at(ps, k), Enum.at(vs, k))
      if length(ps) == length(vs), do: order < 0, else: order <= 0
    end
  end

  defp compare_numbers(a, b) do
    if byte_size(a) != byte_size(b), do: cmp(byte_size(a), byte_size(b)), else: cmp(a, b)
  end

  # Merge.suffixed: notes.md with suffix 2 is "notes (2).md"; too long a
  # name loses characters at the end of the part before the extension, or,
  # if that is not enough, of the whole name
  @doc false
  def suffixed(name, k) do
    cs = String.to_charlist(name)

    {base, ext} =
      case Enum.find_index(Enum.reverse(cs), &(&1 == ?.)) do
        nil ->
          {cs, []}

        r ->
          i = length(cs) - 1 - r
          if i > 0, do: Enum.split(cs, i), else: {cs, []}
      end

    tag = String.to_charlist(" (#{k})")
    max = 255
    size = fn parts -> parts |> Enum.concat() |> List.to_string() |> byte_size() end

    fit = fn b, tail ->
      Enum.find_value(length(b)..0//-1, [], fn j ->
        part = Enum.take(b, j)
        if size.([part, tail]) <= max, do: part
      end)
    end

    if size.([tag, ext]) <= max do
      tail = tag ++ ext
      List.to_string(fit.(base, tail) ++ tail)
    else
      List.to_string(fit.(cs, tag) ++ tag)
    end
  end
end

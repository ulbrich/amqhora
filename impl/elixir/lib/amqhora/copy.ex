defmodule Amqhora.Copy do
  @moduledoc false
  # Copies of files and folders (SPECIFICATION 2.12). Checks in the order of
  # spec/Amqhora/Copy.lean: the node and the target first, then the new IDs.

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{DB, ID, Node, Sealing, State, Tree}

  def copy(st, id, into, name) do
    State.write(st, fn ->
      now = State.now(st)
      plan = check!(st, id, into, name)
      new_ids = Map.new(plan, &{&1.node.id, &1.id})

      for e <- plan do
        {parent, new_name} =
          if e.node.id == id, do: {into, name || e.node.name}, else: {Map.fetch!(new_ids, e.node.parent), e.node.name}

        copy_node!(st, e, parent, new_name, now)
      end

      hd(plan).id
    end)
  end

  defp check!(st, id, into, name) do
    n = Tree.existing!(st, id)
    ensure!(not Node.root?(n), :is_root, "the root cannot be copied")
    p = Tree.existing!(st, into)
    ensure!(not Node.file?(p), :not_a_folder, "node #{ID.hex(into)} is a file")

    plan =
      for m <- plan_nodes(st, n) do
        new_id = State.next_id(st)
        version = if m.head != nil, do: State.next_id(st)
        %{node: m, id: new_id, version: version}
      end

    fresh = Enum.flat_map(plan, &[&1.id | List.wrap(&1.version)])
    check_fresh!(st, fresh)
    if name != nil, do: Tree.check_name!(name)

    for t <- [id, into] do
      ensure!(not Tree.inside_trash?(st, t), :in_trash, "the node or the folder is in the trash")
    end

    top = hd(plan).id
    if needs_key?(st, plan), do: State.require_key!(st)
    Tree.key_for_name!(st, false, into, n.name_sealed, top)

    {plain, mac} = if name != nil, do: {name, Sealing.name_mac(name)}, else: Tree.own_name(n)
    ensure!(not Tree.name_taken?(st, into, plain, mac, top), :name_taken, "the name exists in the target")
    ensure!(Tree.depth(st, into) + 1 + plan_height(plan) <= 255, :nested_too_deep, "the copy would be too deep")
    plan
  end

  # the node and everything below it outside the trash, each node before
  # what is inside it, children by ID; CORRUPT for a damaged file's cycle,
  # as in Rust, Kotlin and TypeScript
  defp plan_nodes(st, n), do: walk(st, [n], MapSet.new(), [])

  defp walk(_st, [], _seen, acc), do: Enum.reverse(acc)

  defp walk(st, [n | rest], seen, acc) do
    if MapSet.member?(seen, n.id) do
      fail!(:corrupt, "node #{ID.hex(n.id)} is inside itself")
    else
      children = Amqhora.Rows.nodes(st, "WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id", [{:blob, n.id}])
      walk(st, children ++ rest, MapSet.put(seen, n.id), [n | acc])
    end
  end

  defp plan_height([top | rest]) do
    {_, h} =
      Enum.reduce(rest, {%{top.node.id => 0}, 0}, fn e, {level, h} ->
        l = Map.fetch!(level, e.node.parent) + 1
        {Map.put(level, e.node.id, l), max(h, l)}
      end)

    h
  end

  defp check_fresh!(st, fresh) do
    if length(Enum.uniq(fresh)) != length(fresh), do: fail!(:id_taken, "an ID is used twice")
    for id <- fresh, do: ensure!(not State.id_used?(st, id), :id_taken, "ID #{ID.hex(id)} is in use")
    for id <- fresh, do: ensure!(not State.id_buried?(st, id), :hard_deleted, "ID #{ID.hex(id)} was hard-deleted")
  end

  defp needs_key?(st, plan) do
    Enum.any?(plan, fn e ->
      e.node.name_sealed or
        DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NOT NULL)", [
          {:blob, e.node.id}
        ])
    end)
  end

  defp copy_node!(st, e, parent, name, now) do
    m = e.node
    {value, mac} = Sealing.stored_name(st, e.id, name, m.name_sealed)

    DB.run!(
      st.conn,
      "INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, created_at, updated_at, changed_at) " <>
        "SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? FROM nodes WHERE id = ?",
      [{:blob, e.id}, {:blob, parent}, value, Tree.blob_or_nil(mac), now, now, now, {:blob, m.id}]
    )

    if e.version != nil do
      DB.run!(
        st.conn,
        "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) " <>
          "SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
        [{:blob, e.version}, {:blob, e.id}, now, {:blob, m.head}]
      )

      DB.run!(st.conn, "UPDATE nodes SET head_version_id = ? WHERE id = ?", [{:blob, e.version}, {:blob, e.id}])
    end

    if not m.is_writable, do: DB.run!(st.conn, "UPDATE nodes SET is_writable = 0 WHERE id = ?", [{:blob, e.id}])

    DB.run!(
      st.conn,
      "INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties WHERE node_id = ?",
      [{:blob, e.id}, {:blob, m.id}]
    )

    Sealing.copy_previews!(st, m.id, e.id, now)
  end
end

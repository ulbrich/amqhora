defmodule Amqhora.Tree do
  @moduledoc false
  # The folder tree: reading it, changing it, the trash of nodes and the
  # flags. Each operation runs its checks in the order of SPECIFICATION 3.3
  # (spec/Amqhora/Tree.lean) before its first write; a check that fails
  # raises Amqhora.Error and the transaction rolls back.

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{DB, ID, Node, Rows, Sealing, State, Validation}

  @max_depth 255

  # --- reading ---

  def node(st, id), do: State.read(st, fn -> existing!(st, id) end)

  def role(st, id) do
    State.read(st, fn ->
      existing!(st, id)

      case DB.one!(st.conn, "SELECT role, typeof(role) FROM nodes WHERE id = ?", [{:blob, id}]) do
        [nil, _] -> nil
        [role, "text"] -> if String.valid?(role), do: role, else: fail!(:corrupt, "the role is not UTF-8")
        _ -> fail!(:corrupt, "the role of #{ID.hex(id)} is not text")
      end
    end)
  end

  def children(st, parent, all?) do
    State.read(st, fn -> sorted_children(st, parent, all?) end)
  end

  def sorted_children(st, parent, all?) do
    existing!(st, parent)
    filter = if all?, do: "", else: " AND deleted_at IS NULL"

    st
    |> Rows.nodes("WHERE parent_id = ?" <> filter, [{:blob, parent}])
    |> Enum.sort_by(&{&1.name, &1.id})
  end

  def in_trash?(st, id) do
    State.read(st, fn ->
      existing!(st, id)
      inside_trash?(st, id)
    end)
  end

  def node_at(st, path) do
    State.read(st, fn ->
      root = existing!(st, ID.root())

      path
      |> String.split("/")
      |> Enum.reject(&(&1 == ""))
      |> Enum.reduce(root, fn name, current ->
        found =
          Rows.nodes(
            st,
            "WHERE parent_id = ? AND deleted_at IS NULL AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
            [{:blob, current.id}, name, blob_or_nil(Sealing.name_mac(name))]
          )

        case found do
          [n | _] ->
            n

          [] ->
            if State.key() == nil and
                 DB.flag!(
                   st.conn,
                   "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND typeof(name) = 'blob')",
                   [{:blob, current.id}]
                 ) do
              fail!(:locked, "the container is locked")
            end

            fail!(:not_found, "no node of that name in #{ID.hex(current.id)}")
        end
      end)
    end)
  end

  def path_of(st, id) do
    State.read(st, fn -> path_names(st, existing!(st, id), id, []) |> Enum.join("/") end)
  end

  defp path_names(_st, %Node{kind: :root}, _id, names), do: names

  defp path_names(st, %Node{} = n, id, names) do
    if length(names) >= @max_depth or n.parent == nil,
      do: fail!(:corrupt, "node #{ID.hex(id)} is more than #{@max_depth} levels deep")

    if n.name_sealed and State.key() == nil, do: fail!(:locked, "the path has a sealed name")
    path_names(st, existing!(st, n.parent), id, [n.name | names])
  end

  # --- creating ---

  def create(st, kind, parent, name, sealed) do
    State.write(st, fn ->
      id = State.next_id(st)
      now = State.now(st)
      check_create!(st, id, parent, name, sealed)
      apply_create!(st, id, kind, parent, name, sealed, now)
      id
    end)
  end

  # Order: SPECIFICATION 3.3, create_folder and create_file.
  def check_create!(st, id, parent, name, sealed) do
    State.check_new_id!(st, id)
    check_name!(name)
    folder = existing!(st, parent)
    ensure!(not Node.file?(folder), :not_a_folder, "node #{ID.hex(parent)} is a file")
    ensure!(not inside_trash?(st, parent), :in_trash, "the parent is in the trash")
    key_for_name!(st, sealed, parent, sealed, id)
    ensure!(not name_taken?(st, parent, name, Sealing.name_mac(name), id), :name_taken, "the name exists")
    check_depth!(st, parent, nil)
  end

  def apply_create!(st, id, kind, parent, name, sealed, now) do
    {value, mac} = Sealing.stored_name(st, id, name, sealed)
    keep = if kind == :file, do: Amqhora.default_keep_copies(), else: 0

    DB.run!(
      st.conn,
      "INSERT INTO nodes (id, parent_id, type, name, name_mac, keep_copies, created_at, updated_at, changed_at) " <>
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [{:blob, id}, {:blob, parent}, Atom.to_string(kind), value, blob_or_nil(mac), keep, now, now, now]
    )
  end

  # --- renaming and moving ---

  def rename(st, id, name) do
    State.write(st, fn ->
      now = State.now(st)
      n = existing!(st, id)
      ensure!(not Node.root?(n), :is_root, "the root has no name")
      check_name!(name)

      if n.name_sealed or not Node.deleted?(n) do
        key_for_name!(st, n.name_sealed, n.parent, n.name_sealed, id)
      end

      if not Node.deleted?(n) do
        ensure!(not name_taken?(st, n.parent, name, Sealing.name_mac(name), id), :name_taken, "the name exists")
      end

      if n.name != name, do: apply_rename!(st, n, name, "", [], now)
    end)
  end

  defp apply_rename!(st, n, name, columns, params, now) do
    {value, mac} = Sealing.stored_name(st, n.id, name, n.name_sealed)
    modify!(st, n.id, columns <> "name = ?, name_mac = ?, changed_at = ?", params ++ [value, blob_or_nil(mac), now])
  end

  def move(st, id, into) do
    State.write(st, fn ->
      now = State.now(st)
      n = existing!(st, id)
      ensure!(not Node.root?(n), :is_root, "the root cannot be moved")
      folder = existing!(st, into)
      ensure!(not Node.file?(folder), :not_a_folder, "node #{ID.hex(into)} is a file")
      ensure!(not ancestor_or_self?(st, id, into), :cycle, "a folder cannot move into itself")
      ensure!(not inside_trash?(st, into), :in_trash, "the target folder is in the trash")

      if not Node.deleted?(n) do
        key_for_name!(st, false, into, n.name_sealed, id)
        {plain, mac} = own_name(n)
        ensure!(not name_taken?(st, into, plain, mac, id), :name_taken, "the name exists in the target")
      end

      check_depth!(st, into, id)
      if n.parent != into, do: modify!(st, id, "parent_id = ?, changed_at = ?", [{:blob, into}, now])
    end)
  end

  def move_as(st, id, into, name) do
    State.write(st, fn ->
      now = State.now(st)
      n = existing!(st, id)
      ensure!(not Node.root?(n), :is_root, "the root cannot be moved")
      folder = existing!(st, into)
      ensure!(not Node.file?(folder), :not_a_folder, "node #{ID.hex(into)} is a file")
      check_name!(name)
      ensure!(not ancestor_or_self?(st, id, into), :cycle, "a folder cannot move into itself")
      stays = n.parent == into
      if not stays, do: ensure!(not inside_trash?(st, into), :in_trash, "the target folder is in the trash")

      if n.name_sealed or not Node.deleted?(n) do
        key_for_name!(st, n.name_sealed, into, n.name_sealed, id)
      end

      if not Node.deleted?(n) do
        ensure!(not name_taken?(st, into, name, Sealing.name_mac(name), id), :name_taken, "the name exists")
      end

      check_depth!(st, into, id)

      cond do
        n.name == name and stays -> :ok
        # the same name keeps its stored form: a sealed one is not sealed anew
        n.name == name -> modify!(st, id, "parent_id = ?, changed_at = ?", [{:blob, into}, now])
        # nodes_parent_update refuses a folder in the trash whenever parent_id is set: only when it moves
        not stays -> apply_rename!(st, n, name, "parent_id = ?, ", [{:blob, into}], now)
        true -> apply_rename!(st, n, name, "", [], now)
      end
    end)
  end

  # --- the trash ---

  def soft_delete(st, id) do
    State.write(st, fn ->
      now = State.now(st)
      n = existing!(st, id)
      ensure!(not Node.root?(n), :is_root, "the root cannot be deleted")
      ensure!(not Node.deleted?(n), :in_trash, "already in the trash")
      ensure!(not subtree_has_non_deletable?(st, id), :not_deletable, "something is not deletable")
      modify!(st, id, "deleted_at = ?, changed_at = ?", [now, now])
    end)
  end

  def restore(st, id, new_name) do
    State.write(st, fn ->
      now = State.now(st)
      n = existing!(st, id)
      ensure!(not Node.root?(n), :is_root, "the root is never in the trash")
      ensure!(Node.deleted?(n), :not_in_trash, "not soft-deleted")
      if new_name != nil, do: check_name!(new_name)
      key_for_name!(st, new_name != nil and n.name_sealed, n.parent, n.name_sealed, id)

      {plain, mac} =
        if new_name != nil, do: {new_name, Sealing.name_mac(new_name)}, else: own_name(n)

      ensure!(not name_taken?(st, n.parent, plain, mac, id), :name_taken, "the name exists")

      if new_name == nil,
        do: modify!(st, id, "deleted_at = NULL, changed_at = ?", [now]),
        else: apply_rename!(st, n, new_name, "deleted_at = NULL, ", [], now)
    end)
  end

  def purge(st, id) do
    State.write(st, fn ->
      n = existing!(st, id)
      ensure!(not Node.root?(n), :is_root, "the root cannot be deleted")
      ensure!(not subtree_has_non_deletable?(st, id), :not_deletable, "something is not deletable")
      DB.run!(st.conn, "DELETE FROM nodes WHERE id = ?", [{:blob, id}])
      :ok
    end)
  end

  # --- flags ---

  def set_deletable(st, id, deletable) when is_boolean(deletable) do
    set_flag(st, id, false, &(&1.is_deletable == deletable), "is_deletable = ?, changed_at = ?", deletable)
  end

  def set_writable(st, id, writable) when is_boolean(writable) do
    set_flag(st, id, true, &(&1.is_writable == writable), "is_writable = ?, changed_at = ?", writable)
  end

  defp set_flag(st, id, file_only, unchanged, assignments, value) do
    State.write(st, fn ->
      now = State.now(st)
      n = existing!(st, id)
      ensure!(not Node.root?(n), :is_root, "the root has no flags")
      if file_only, do: ensure!(Node.file?(n), :not_a_file, "node #{ID.hex(id)} is not a file")
      if not unchanged.(n), do: modify!(st, id, assignments, [value, now])
      :ok
    end)
  end

  # --- helpers; the caller runs a transaction ---

  def existing!(st, id) do
    case Rows.nodes(st, "WHERE id = ?", [{:blob, id}]) do
      [n] -> n
      [] -> fail!(:not_found, "no node #{ID.hex(id)}")
    end
  end

  # existing! that also checks the argument's form (a 16-byte ID)
  def check_name!(name) do
    ensure!(Validation.valid_name?(name), :invalid_name, "invalid name")
  end

  def modify!(st, id, assignments, params) do
    DB.run!(
      st.conn,
      "UPDATE nodes SET " <> assignments <> ", " <> Rows.count_change() <> " WHERE id = ?",
      params ++ [{:blob, id}]
    )

    :ok
  end

  # NESTED_TOO_DEEP: the node moved (nil for a new one) with everything
  # below it would be at most 255 levels below the root inside into
  def check_depth!(st, into, moved) do
    d = depth(st, into)
    h = if moved == nil, do: 0, else: height(st, moved)
    ensure!(d + 1 + h <= @max_depth, :nested_too_deep, "more than #{@max_depth} levels deep")
  end

  # whether a node in parent that is not soft-deleted, other than except,
  # has the plain name or, sealed, the MAC; either may be nil
  def name_taken?(st, parent, plain, mac, except) do
    DB.flag!(
      st.conn,
      "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? " <>
        "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?))",
      [{:blob, parent}, {:blob, except}, plain, blob_or_nil(mac)]
    )
  end

  # what name_taken? compares for a node's current name
  def own_name(%Node{name_sealed: false, name: name}), do: {name, Sealing.name_mac(name)}

  def own_name(%Node{name: name, name_mac: mac}) do
    if State.key() == nil, do: {nil, mac}, else: {name, mac}
  end

  # the key is needed to seal a name (seal), or to compare a name that is
  # sealed (or not, sealed) with the names in parent of the other kind
  def key_for_name!(st, seal, parent, sealed, except) do
    mixed =
      not seal and
        DB.flag!(
          st.conn,
          "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? " <>
            "AND (typeof(name) = 'blob') <> ?)",
          [{:blob, parent}, {:blob, except}, sealed]
        )

    if seal or mixed, do: State.require_key!(st), else: :ok
  end

  def ancestor_or_self?(st, id, target) do
    DB.flag!(
      st.conn,
      "WITH RECURSIVE up(id) AS (SELECT ?1 UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id " <>
        "WHERE n.parent_id IS NOT NULL) SELECT EXISTS (SELECT 1 FROM up WHERE id = ?2)",
      [{:blob, target}, {:blob, id}]
    )
  end

  def depth(st, id) do
    DB.value!(
      st.conn,
      "WITH RECURSIVE up(id, depth) AS (SELECT ?, 0 UNION ALL SELECT n.parent_id, up.depth + 1 FROM nodes n " <>
        "JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL AND up.depth <= ?) SELECT max(depth) FROM up",
      [{:blob, id}, @max_depth]
    )
  end

  def height(st, id) do
    DB.value!(
      st.conn,
      "WITH RECURSIVE down(id, depth) AS (SELECT ?, 0 UNION ALL SELECT n.id, down.depth + 1 FROM nodes n " <>
        "JOIN down ON n.parent_id = down.id WHERE down.depth <= ?) SELECT max(depth) FROM down",
      [{:blob, id}, @max_depth]
    )
  end

  def inside_trash?(st, id) do
    DB.flag!(
      st.conn,
      "WITH RECURSIVE up(id) AS (SELECT ? UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id " <>
        "WHERE n.parent_id IS NOT NULL) SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id " <>
        "WHERE n.deleted_at IS NOT NULL)",
      [{:blob, id}]
    )
  end

  def subtree_has_non_deletable?(st, id) do
    DB.flag!(
      st.conn,
      "WITH RECURSIVE down(id) AS (SELECT ?" <>
        Rows.child_step() <>
        ") SELECT EXISTS (SELECT 1 FROM down JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0)",
      [{:blob, id}]
    )
  end

  def blob_or_nil(nil), do: nil
  def blob_or_nil(b), do: {:blob, b}
end

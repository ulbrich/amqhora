defmodule Amqhora.Rows do
  @moduledoc false
  # Reading nodes and versions from their rows.

  alias Amqhora.{DB, Domain, Node, Sealing, State}

  # countChange: counts one change of a node; wraps from the largest to the
  # smallest 64-bit integer, as in Go, instead of failing with an overflow
  def count_change,
    do:
      "change_count = CASE change_count WHEN 9223372036854775807 THEN -9223372036854775807 - 1 ELSE change_count + 1 END"

  def node_select,
    do:
      "SELECT id, parent_id, type, name, head_version_id, is_writable, is_deletable, keep_copies, change_count, " <>
        "created_at, updated_at, changed_at, deleted_at, name_mac, typeof(name) = 'blob' FROM nodes"

  # the recursive step of a walk down the tree in a CTE down(id); UNION
  # keeps a damaged file with a cycle from looping
  def child_step, do: " UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id"

  def nodes(%State{conn: conn}, where, params \\ []) do
    conn
    |> DB.all!(node_select() <> " " <> where, params)
    |> Enum.map(&from_row/1)
  end

  def from_row(row) do
    [id, parent, type, name, head, writable, deletable, keep, count, created, updated, changed, deleted, mac, sealed] =
      row

    # a damaged file (G4): IDs of 16 bytes and the schema's CHECKs, which a
    # read-only open does not check
    State.stored_ids!([id, parent, head])
    Domain.node!(type, parent, name, sealed == 1, mac, head, writable, deletable, keep, deleted)

    {name, sealed?} = Sealing.open_name(id, name, sealed == 1)

    %Node{
      id: id,
      parent: parent,
      kind: kind(type),
      name: name,
      name_sealed: sealed?,
      head: head,
      is_writable: writable == 1,
      is_deletable: deletable == 1,
      keep_copies: if(keep == nil, do: :all, else: keep),
      change_count: count,
      created_at: created,
      updated_at: updated,
      changed_at: changed,
      deleted_at: deleted,
      name_mac: mac
    }
  end

  defp kind("root"), do: :root
  defp kind("folder"), do: :folder
  defp kind("file"), do: :file
  defp kind(_), do: State.fail!(:corrupt, "unknown node type")
end

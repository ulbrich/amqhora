defmodule Amqhora.Trash do
  @moduledoc """
  The trash of nodes: soft delete, restore, purge (SPECIFICATION 2.5).
  """

  use Amqhora.Bang

  alias Amqhora.{Container, Content, Tree}
  import Amqhora, only: [ok: 1]

  @doc "Moves a node to the trash with everything inside it; `:in_trash` only if the node itself is there already."
  def delete(c, id), do: ok(Container.run(c, &Tree.soft_delete(&1, id)))

  @doc "Takes a node out of the trash under its old name; `:not_in_trash` unless it is soft-deleted itself."
  def restore(c, id), do: ok(Container.run(c, &Tree.restore(&1, id, nil)))

  @doc "`restore/2` under a new name."
  def restore_as(c, id, name), do: ok(Container.run(c, &Tree.restore(&1, id, name)))

  @doc "Deletes a node, everything inside it and their versions for good; their IDs become tombstones."
  def purge(c, id), do: ok(Container.run(c, &Tree.purge(&1, id)))

  @doc "Whether a node is soft-deleted itself or inside a soft-deleted folder."
  def contains?(c, id), do: Container.run(c, &Tree.in_trash?(&1, id))

  @doc "Moves a version to the trash; `:is_head` for the current one."
  def delete_version(c, file, version), do: ok(Container.run(c, &Content.soft_delete_version(&1, file, version)))

  @doc "Takes a version out of the trash."
  def restore_version(c, file, version), do: ok(Container.run(c, &Content.restore_version(&1, file, version)))

  @doc """
  Purges every soft-deleted node that holds nothing protected, and every
  version in the trash of a writable file outside the trash.
  """
  def empty(c), do: ok(Container.run(c, &Content.empty_trash/1))
end

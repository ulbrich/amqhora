defmodule Amqhora.Node do
  @moduledoc """
  A folder, a file or the root.

  `name` is empty only for the root, and for a sealed name while the
  container is locked. `head` is the current version of a file (nil while
  it has no content). `keep_copies` is how many previous versions per branch
  pruning keeps (`:all` keeps every one). Times are Unix milliseconds;
  `deleted_at` is set only on a node that is itself in the trash.
  """

  defstruct [
    :id,
    :parent,
    :kind,
    :name,
    :head,
    :keep_copies,
    :created_at,
    :updated_at,
    :changed_at,
    :deleted_at,
    name_sealed: false,
    is_writable: true,
    is_deletable: true,
    change_count: 0,
    name_mac: nil
  ]

  @type kind :: :root | :folder | :file
  @type t :: %__MODULE__{
          id: Amqhora.ID.t(),
          parent: Amqhora.ID.t() | nil,
          kind: kind(),
          name: String.t(),
          name_sealed: boolean(),
          head: Amqhora.ID.t() | nil,
          is_writable: boolean(),
          is_deletable: boolean(),
          keep_copies: non_neg_integer() | :all,
          change_count: integer(),
          created_at: integer(),
          updated_at: integer(),
          changed_at: integer(),
          deleted_at: integer() | nil
        }

  def root?(%__MODULE__{kind: kind}), do: kind == :root
  def folder?(%__MODULE__{kind: kind}), do: kind == :folder
  def file?(%__MODULE__{kind: kind}), do: kind == :file
  def deleted?(%__MODULE__{deleted_at: d}), do: d != nil
end

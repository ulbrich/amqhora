defmodule Amqhora.Version do
  @moduledoc """
  A version of a file. `version` is its version string (`"2.1.1"`), `hash`
  the hex SHA-256 of its content (HMAC-SHA-256 with the content key if
  sealed), `size` the content's length. `comment` and `created_by` are
  empty when not set, and also for sealed ones while the container is
  locked. Times are Unix milliseconds; `deleted_at` is set while the version
  is in the trash.
  """
  defstruct [
    :id,
    :file,
    :parent,
    :version,
    :hash,
    :size,
    :media_type,
    :created_at,
    :deleted_at,
    comment: "",
    created_by: "",
    sealed: false
  ]

  @type t :: %__MODULE__{}

  @doc "Whether the version is in the trash."
  @spec deleted?(t()) :: boolean()
  def deleted?(%__MODULE__{deleted_at: deleted_at}), do: deleted_at != nil
end

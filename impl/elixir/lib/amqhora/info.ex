defmodule Amqhora.Info do
  @moduledoc """
  What the format records about a container (the table `meta`). It never
  changes. `created_at` is Unix milliseconds; `document_type` is nil when
  not set.
  """
  defstruct [:container_id, :format_version, :min_reader_version, :created_at, :created_by, :document_type, :chunk_size]

  @type t :: %__MODULE__{
          container_id: Amqhora.ID.t(),
          format_version: String.t(),
          min_reader_version: String.t(),
          created_at: integer(),
          created_by: String.t(),
          document_type: String.t() | nil,
          chunk_size: pos_integer()
        }
end

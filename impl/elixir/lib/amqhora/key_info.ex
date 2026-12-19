defmodule Amqhora.KeyInfo do
  @moduledoc """
  One way of unlocking a container's data key, without any secret: `kdf` is
  `"argon2id"` (a password) or `"raw"` (a key from the app), `key_id` the
  data key it unlocks, `label` what it is (empty if none). `created_at` is
  Unix milliseconds.
  """
  defstruct [:id, :key_id, :kdf, :created_at, label: ""]

  @type t :: %__MODULE__{
          id: Amqhora.ID.t(),
          key_id: binary(),
          kdf: String.t(),
          label: String.t(),
          created_at: integer()
        }
end

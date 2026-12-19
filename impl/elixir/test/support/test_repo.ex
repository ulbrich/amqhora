defmodule Amqhora.TestRepo do
  @moduledoc false
  # The repo of the Ecto tests, started per test as a dynamic repo on a
  # container's file.
  use Amqhora.Ecto.Repo, otp_app: :amqhora
end

defmodule Amqhora.Problem do
  @moduledoc "One problem `Amqhora.Maintenance.check/2` found: its `kind` and a description for people."
  defstruct [:kind, :detail]
  @type t :: %__MODULE__{kind: atom(), detail: String.t()}
end

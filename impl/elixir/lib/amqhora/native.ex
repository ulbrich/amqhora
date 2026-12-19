defmodule Amqhora.Native do
  @moduledoc false
  # The NIF of c_src/amqhora_nif.c: Argon2id with the reference
  # implementation, on a dirty CPU scheduler.

  @on_load :load
  def load do
    path = :amqhora |> :code.priv_dir() |> Path.join("amqhora_nif") |> String.to_charlist()
    :erlang.load_nif(path, 0)
  end

  @doc "Argon2id with one lane: {:ok, key} or {:error, message}."
  def argon2id_nif(_password, _salt, _memory_kib, _passes, _length), do: :erlang.nif_error(:not_loaded)
end

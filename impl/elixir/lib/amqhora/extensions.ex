defmodule Amqhora.Extensions do
  @moduledoc """
  The register of extension tables (`extension_tables`, SPECIFICATION
  2.14): what each app table `x_…` or derived table `cache_…` is for, read
  by people, tools and LLMs. A name is `x_` or `cache_`, then lowercase
  ASCII letters, digits and `_`, at most 255 bytes (`:invalid_table`
  otherwise); a purpose has 1 byte to 64 KiB and an owner at most 1 KiB of
  UTF-8 (`:invalid_property`).
  """

  use Amqhora.Bang

  alias Amqhora.{Container, DB, State}
  import Amqhora, only: [ok: 1]

  defmodule Extension do
    @moduledoc "An entry of the register; `owner` is nil when not said, `changed_at` Unix ms."
    defstruct [:name, :purpose, :owner, :changed_at]
    @type t :: %__MODULE__{}
  end

  @doc "Whether a name is one for an extension table."
  def valid_name?(name) when is_binary(name),
    do: byte_size(name) <= 255 and Regex.match?(~r/\A(x_|cache_)[a-z0-9_]+\z/, name)

  def valid_name?(_), do: false

  @doc "Registers a table or changes its entry; `owner` nil or \"\" for none."
  def register(c, name, purpose, owner \\ nil) do
    owner = if owner == "", do: nil, else: owner
    check_register!(name, purpose, owner)

    ok(
      Container.run(c, fn st ->
        State.write(st, fn ->
          now = State.now(st)

          same =
            DB.flag!(
              st.conn,
              "SELECT EXISTS (SELECT 1 FROM extension_tables WHERE name = ? AND purpose = ? AND owner IS ?)",
              [name, purpose, owner]
            )

          if not same do
            DB.run!(
              st.conn,
              "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
              [name, purpose, owner, now]
            )
          end
        end)
      end)
    )
  rescue
    e in Amqhora.Error -> {:error, e}
  end

  # Order: SPECIFICATION 3.3, register_extension.
  defp check_register!(name, purpose, owner) do
    State.ensure!(valid_name?(name), :invalid_table, "not x_… or cache_… with a-z, 0-9 and _")

    State.ensure!(
      is_binary(purpose) and byte_size(purpose) in 1..65_536 and String.valid?(purpose),
      :invalid_property,
      "the purpose must have 1 to 65536 bytes of UTF-8"
    )

    State.ensure!(
      owner == nil or (is_binary(owner) and byte_size(owner) <= 1024 and String.valid?(owner)),
      :invalid_property,
      "the owner must have at most 1024 bytes of UTF-8"
    )
  end

  @doc "One entry, or nil."
  def get(c, name) do
    case extensions(c, " WHERE name = ?", [name]) do
      {:ok, [e | _]} -> {:ok, e}
      {:ok, []} -> {:ok, nil}
      error -> error
    end
  end

  @doc "Every entry, by name."
  def all(c), do: extensions(c, " ORDER BY name", [])

  @doc "Removes an entry; never fails."
  def remove(c, name) do
    ok(
      Container.run(c, fn st ->
        State.write(st, fn -> DB.run!(st.conn, "DELETE FROM extension_tables WHERE name = ?", [name]) end)
      end)
    )
  end

  defp extensions(c, where, params) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        for [name, purpose, owner, changed] <-
              DB.all!(st.conn, "SELECT name, purpose, owner, changed_at FROM extension_tables" <> where, params) do
          State.stored_text!([name, purpose, owner])
          Amqhora.Domain.extension!(name, purpose, owner)
          %Extension{name: name, purpose: purpose, owner: owner, changed_at: changed}
        end
      end)
    end)
  end
end

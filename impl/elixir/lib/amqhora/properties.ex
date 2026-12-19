defmodule Amqhora.Properties do
  @moduledoc """
  The app's own key-value metadata of the container (`container_properties`,
  SPECIFICATION 2.8). Keys have 1 to 255 bytes, values at most 64 KiB, both
  valid UTF-8; otherwise `:invalid_property`.
  """

  use Amqhora.Bang, except: [:well_known_keys]

  alias Amqhora.{Container, DB, State}

  @well_known [
    title: "title",
    description: "description",
    purpose: "purpose",
    tags: "tags",
    language: "language",
    source: "source",
    license: "license"
  ]

  @doc """
  The recommended keys of SPECIFICATION 2.8, for properties of the
  container and of nodes, as a keyword list from atom to key: `title` (one
  line), `description`, `purpose` (why it exists and how to use it, for
  people and LLMs), `tags` (a JSON array of strings), `language` (a BCP 47
  tag), `source` (a URL or text) and `license` (an SPDX expression).
  Nothing enforces them.
  """
  @spec well_known_keys() :: keyword(String.t())
  def well_known_keys, do: @well_known
  import Amqhora, only: [ok: 1]

  @doc "All properties as a map."
  def all(c) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        st.conn
        |> DB.all!("SELECT key, value FROM container_properties")
        |> Map.new(fn [k, v] ->
          State.stored_text!([k, v])
          Amqhora.Domain.property!(k, v)
          {k, v}
        end)
      end)
    end)
  end

  @doc "The value of one property, or nil."
  def get(c, key) do
    Container.run(c, fn st ->
      case DB.one!(st.conn, "SELECT value FROM container_properties WHERE key = ?", [key]) do
        nil -> nil
        [v] -> State.stored_text!(v) && property!(key, v)
      end
    end)
  end

  @doc "Sets a property."
  def set(c, key, value) do
    ok(
      Container.run(c, fn st ->
        check_set!(key, value)

        State.write(st, fn ->
          DB.run!(st.conn, "INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", [key, value])
        end)
      end)
    )
  end

  @doc false
  # Order: SPECIFICATION 3.3, set_property.
  def check_set!(key, value) do
    State.ensure!(
      is_binary(key) and byte_size(key) in 1..255 and String.valid?(key),
      :invalid_property,
      "invalid property key"
    )

    State.ensure!(
      is_binary(value) and byte_size(value) <= 65_536 and String.valid?(value),
      :invalid_property,
      "invalid property value"
    )
  end

  @doc "Removes a property; nothing happens if it is not set."
  def remove(c, key) do
    ok(
      Container.run(c, fn st ->
        State.write(st, fn -> DB.run!(st.conn, "DELETE FROM container_properties WHERE key = ?", [key]) end)
      end)
    )
  end

  defp property!(key, value) do
    Amqhora.Domain.property!(key, value)
    value
  end
end

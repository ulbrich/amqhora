defmodule Amqhora.NodeProperties do
  @moduledoc """
  Free-form properties of a node, such as `"title"` or `"tags"`
  (SPECIFICATION 2.8). Keys have 1 to 255 bytes, values at most 64 KiB,
  both valid UTF-8; otherwise `:invalid_property`. Setting or removing a
  property changes no node row.
  """

  use Amqhora.Bang

  alias Amqhora.{Container, DB, State, Tree}
  import Amqhora, only: [ok: 1]

  @doc "The value of one property of a node, or nil."
  def get(c, node, key) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        Tree.existing!(st, node)

        case DB.one!(
               st.conn,
               "SELECT value FROM node_properties WHERE node_id = ? AND key = ? AND typeof(value) = 'text'",
               [{:blob, node}, key]
             ) do
          nil ->
            nil

          [v] ->
            State.stored_text!(v)
            Amqhora.Domain.property!(key, v)
            v
        end
      end)
    end)
  end

  @doc "All properties of a node as a map."
  def all(c, node) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        Tree.existing!(st, node)

        st.conn
        |> DB.all!("SELECT key, value FROM node_properties WHERE node_id = ? AND typeof(value) = 'text'", [
          {:blob, node}
        ])
        |> Map.new(fn [k, v] ->
          State.stored_text!([k, v])
          Amqhora.Domain.property!(k, v)
          {k, v}
        end)
      end)
    end)
  end

  @doc "Sets a property of a node."
  def set(c, node, key, value) do
    ok(
      Container.run(c, fn st ->
        State.write(st, fn ->
          # Order: SPECIFICATION 3.3, set_node_property
          Tree.existing!(st, node)
          Amqhora.Properties.check_set!(key, value)

          same =
            DB.flag!(
              st.conn,
              "SELECT EXISTS (SELECT 1 FROM node_properties WHERE node_id = ? AND key = ? AND typeof(value) = 'text' AND value = ?)",
              [{:blob, node}, key, value]
            )

          if not same do
            DB.run!(st.conn, "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", [
              {:blob, node},
              key,
              value
            ])
          end
        end)
      end)
    )
  end

  @doc "Removes a property of a node; nothing happens if it is not set."
  def remove(c, node, key) do
    ok(
      Container.run(c, fn st ->
        State.write(st, fn ->
          Tree.existing!(st, node)
          DB.run!(st.conn, "DELETE FROM node_properties WHERE node_id = ? AND key = ?", [{:blob, node}, key])
        end)
      end)
    )
  end
end

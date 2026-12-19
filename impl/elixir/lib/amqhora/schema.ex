defmodule Amqhora.Schema do
  @moduledoc false
  # The canonical schema (schema.sql beside this file, a copy that
  # scripts/schema-sync.sh writes, read when this module compiles) and the
  # comparison of a file's schema with it (rules R9, R12).

  alias Amqhora.DB

  @external_resource Path.expand("schema.sql", __DIR__)
  @sql File.read!(Path.expand("schema.sql", __DIR__))

  # indexes of the canonical schema a file may lack (R9)
  @optimisation_indexes ["nodes_parent", "nodes_head", "tombstones_version"]

  # SQLite's own tables for AUTOINCREMENT and ANALYZE, with their fixed SQL
  @sqlite_internal %{
    "sqlite_sequence" => "CREATE TABLE sqlite_sequence(name,seq)",
    "sqlite_stat1" => "CREATE TABLE sqlite_stat1(tbl,idx,stat)",
    "sqlite_stat4" => "CREATE TABLE sqlite_stat4(tbl,idx,neq,nlt,ndlt,sample)"
  }

  def sql, do: @sql
  def optimisation_indexes, do: @optimisation_indexes

  @doc "The objects the canonical schema creates, name => {type, normalised SQL}."
  def canonical do
    case :persistent_term.get({__MODULE__, :canonical}, nil) do
      nil ->
        objects = objects(@sql)
        :persistent_term.put({__MODULE__, :canonical}, objects)
        objects

      objects ->
        objects
    end
  end

  defp objects(schema) do
    {:ok, conn} = Exqlite.Sqlite3.open(":memory:")

    try do
      DB.exec!(conn, schema)

      conn
      |> DB.all!("SELECT type, name, sql FROM sqlite_schema WHERE sql IS NOT NULL")
      |> Map.new(fn [type, name, text] -> {name, {type, normalize(text)}} end)
    after
      DB.forget(conn)
      Exqlite.Sqlite3.close(conn)
    end
  end

  @doc """
  Drops `--` comments and turns every run of SQLite's white space into one
  space (U+00A0 is part of a name to SQLite, so not white space here).
  """
  def normalize(text) do
    text
    |> String.replace(~r/--[^\n]*/, " ")
    |> String.replace(~r/[ \t\n\f\r]+/, " ")
    |> String.trim(" ")
  end

  @doc "Whether a table may be added to a container (R12): x_… or cache_…."
  def extension_table?(name), do: String.starts_with?(name, "x_") or String.starts_with?(name, "cache_")

  @doc "Rules R9 and R12: NOT_A_CONTAINER unless the schema is the canonical one plus extensions."
  def check!(conn) do
    canonical = canonical()

    rows =
      DB.all!(
        conn,
        "SELECT type, name, tbl_name, sql, typeof(type) = 'text' AND typeof(name) = 'text' AND " <>
          "typeof(tbl_name) = 'text' AND typeof(sql) IN ('text', 'null') FROM sqlite_schema"
      )

    found =
      Enum.reduce(rows, %{}, fn [type, name, table, text, is_text], found ->
        if is_text != 1, do: Amqhora.State.fail!(:not_a_container, "the schema has an entry that is not text")

        unless Enum.all?([type, name, table, text], &(&1 == nil or String.valid?(&1))) do
          Amqhora.State.fail!(:not_a_container, "the schema has text that is not valid UTF-8")
        end

        cond do
          Map.has_key?(canonical, name) ->
            Map.put(found, name, {type, normalize(text || "")})

          text == nil and type == "index" and Map.has_key?(canonical, table) ->
            found

          type == "table" and text != nil and Map.get(@sqlite_internal, name) == normalize(text) ->
            found

          type in ["table", "index"] and extension_table?(table) ->
            found

          true ->
            Amqhora.State.fail!(:not_a_container, "unknown #{type} #{name}")
        end
      end)

    Enum.each(canonical, fn {name, want} ->
      cond do
        not Map.has_key?(found, name) and name in @optimisation_indexes -> :ok
        Map.get(found, name) == want -> :ok
        true -> Amqhora.State.fail!(:not_a_container, "schema object #{name} is missing or changed")
      end
    end)
  end
end

defmodule Amqhora.Values do
  @moduledoc false
  # Sealed values in the app's own tables (SPECIFICATION 2.11, "Values in
  # extension tables"): the app stores what Amqhora.Encryption.seal_value/5
  # returns, and a rekey finds it there and seals it again.

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{Container, DB, Extensions, Keys, State}

  # A table of an app that can hold sealed values: STRICT, so that a key has
  # one type, with its primary key as [{column, kind}] in the key's order and
  # the columns that can hold a sealed value in the table's order. A kind is
  # :integer, :text or :blob.
  defstruct [:name, :key, :columns]

  # SQLite's codes of the types, in the row bytes of the context
  @codes %{integer: 1, text: 3, blob: 4}
  @kinds %{"INTEGER" => :integer, "INT" => :integer, "TEXT" => :text, "BLOB" => :blob}

  def seal(c, table, column, row, plain) when is_binary(plain) do
    with :ok <- check_table_name(table) do
      Container.run(c, fn st ->
        State.read(st, fn ->
          State.require_key!(st)
          key = key_parts!(row)
          check_place!(st, table, column, key)
          Keys.seal(st, context(table, column, key), plain)
        end)
      end)
    end
  end

  def open(c, table, column, row, sealed) when is_binary(sealed) do
    with :ok <- check_table_name(table) do
      Container.run(c, fn st ->
        State.read(st, fn ->
          State.require_key!(st)
          Keys.open!(context(table, column, key_parts!(row)), sealed)
        end)
      end)
    end
  end

  defp check_table_name(table) do
    ensure!(Extensions.valid_name?(table), :invalid_table, "not x_… or cache_… with a-z, 0-9 and _")
  rescue
    e in Amqhora.Error -> {:error, e}
  end

  # the row of an app's call as [{kind, value}]
  defp key_parts!(row) when is_list(row) do
    Enum.map(row, fn
      n when is_integer(n) and n in -0x8000000000000000..0x7FFFFFFFFFFFFFFF ->
        {:integer, n}

      {:blob, b} when is_binary(b) ->
        {:blob, b}

      part ->
        if not (is_binary(part) and String.valid?(part)),
          do: raise(ArgumentError, "a row's key is made of 64-bit integers, valid UTF-8 and {:blob, binary}")

        {:text, part}
    end)
  end

  # Binds a sealed value to its table, column and row. Each part of the key
  # comes with its type and length, so that no two keys look the same.
  @doc false
  def context(table, column, key) do
    parts =
      for {kind, value} <- key do
        bytes = if kind == :integer, do: Keys.be64(value), else: value
        [@codes[kind], Keys.be64(byte_size(bytes)), bytes]
      end

    Keys.context("#{table}.#{column}", parts)
  end

  # Whether a rekey would find a value sealed for this place: else an ArgumentError.
  defp check_place!(st, table, column, key) do
    found = table(st, table)

    cond do
      found == nil ->
        raise ArgumentError, "#{table} is not a STRICT table with a primary key of INTEGER, TEXT or BLOB"

      column not in found.columns ->
        raise ArgumentError, "#{table} has no column #{inspect(column)} of type BLOB or ANY outside its key"

      Enum.map(found.key, &elem(&1, 1)) != Enum.map(key, &elem(&1, 0)) ->
        raise ArgumentError, "the row does not match the primary key of #{table}"

      true ->
        # a collation or function only the app's connection has would make
        # the rekey fail: better now
        DB.all!(st.conn, "EXPLAIN " <> find_sql(found, column), [nil])
        DB.all!(st.conn, "EXPLAIN " <> update_sql(found, column), [nil | Enum.map(key, fn _ -> nil end)])
        :ok
    end
  end

  # the table if it can hold sealed values, or nil
  defp table(st, name) do
    strict =
      DB.flag!(
        st.conn,
        "SELECT EXISTS (SELECT 1 FROM pragma_table_list(?) WHERE schema = 'main' AND type = 'table' AND strict)",
        [name]
      )

    info =
      if strict,
        do: DB.all!(st.conn, "SELECT name, upper(type), pk, hidden FROM pragma_table_xinfo(?) ORDER BY cid", [name]),
        else: []

    key =
      for [column, type, pk, _] <- Enum.sort_by(info, &Enum.at(&1, 2)), pk > 0, do: {column, @kinds[type]}

    if key != [] and Enum.all?(key, fn {_, kind} -> kind != nil end) do
      columns = for [column, type, 0, 0] <- info, type in ["BLOB", "ANY"], do: column
      %__MODULE__{name: name, key: key, columns: columns}
    end
  end

  @doc """
  Finds every value sealed with the data key `from` in the apps' tables: by
  table name, then the column's place, then the key. One that does not open
  is CORRUPT. Returns where they are, not what they hold, since an app's
  table can be large.
  """
  def check!(st, from) do
    # a virtual table has no root page
    names =
      DB.all!(
        st.conn,
        "SELECT name FROM sqlite_schema WHERE type = 'table' AND rootpage > 0 " <>
          "AND (substr(name, 1, 2) = 'x_' OR substr(name, 1, 6) = 'cache_') ORDER BY name"
      )

    for [name] <- names,
        Extensions.valid_name?(name),
        table = table(st, name),
        column <- table.columns,
        row <- DB.all!(st.conn, find_sql(table, column), [{:blob, Keys.header(from)}]) do
      kinds = Enum.map(table.key, &elem(&1, 1))
      stored = {table, column, Enum.zip(kinds, row)}
      open_stored!(st, stored, from)
      stored
    end
  end

  @doc "Seals with the data key what `check!/2` found, sealed with `from` now, in that order."
  def reseal!(st, values, from) do
    for {table, column, key} = stored <- values do
      sealed = Keys.seal(st, context(table.name, column, key), open_stored!(st, stored, from))
      1 = DB.run!(st.conn, update_sql(table, column), [{:blob, sealed} | params(key)])
    end

    :ok
  end

  defp open_stored!(st, {table, column, key}, from) do
    [sealed] = DB.one!(st.conn, "SELECT #{quoted(column)} FROM #{quoted(table.name)}#{row_sql(table)}", params(key))

    case Keys.open_with(from.seal, from.key_id, context(table.name, column, key), sealed) do
      {:ok, plain} ->
        plain

      :error ->
        fail!(
          :corrupt,
          "a sealed value in #{table.name}.#{column} does not open: it is damaged, or its row or name changed"
        )
    end
  end

  defp params(key) do
    Enum.map(key, fn
      {:blob, b} -> {:blob, b}
      {_, value} -> value
    end)
  end

  # the keys of the rows whose column holds a value sealed under the header ?, in the key's order
  defp find_sql(table, column) do
    c = quoted(column)
    order = Enum.map_join(table.key, ", ", fn {k, _} -> quoted(k) <> " COLLATE BINARY" end)

    "SELECT #{Enum.map_join(table.key, ", ", fn {k, _} -> quoted(k) end)} FROM #{quoted(table.name)} " <>
      "WHERE typeof(#{c}) = 'blob' AND length(#{c}) >= #{Keys.overhead()} " <>
      "AND substr(#{c}, 1, #{Keys.header_size()}) = ? ORDER BY #{order}"
  end

  defp update_sql(table, column), do: "UPDATE #{quoted(table.name)} SET #{quoted(column)} = ?#{row_sql(table)}"

  defp row_sql(table),
    do: " WHERE " <> Enum.map_join(table.key, " AND ", fn {k, _} -> quoted(k) <> " = ? COLLATE BINARY" end)

  # a name as an identifier in SQL
  defp quoted(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")
end

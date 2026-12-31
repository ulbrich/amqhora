defmodule Amqhora.ValuesTest do
  # Sealed values in the app's own tables, beyond what the conformance tests
  # reach: places a rekey could not search, damage, other connections.
  use ExUnit.Case, async: true

  alias Amqhora.{Encryption, Error, Testing, Values}
  alias Exqlite.Sqlite3

  @note [{:blob, "n1"}]
  @tables """
  CREATE TABLE x_acme_notes (id BLOB PRIMARY KEY, title TEXT, body BLOB) STRICT;
  CREATE TABLE x_acme_log (day TEXT, seq INT, a ANY, "odd ""name?" BLOB, PRIMARY KEY (seq, day)) STRICT;
  CREATE TABLE x_acme_loose (id INTEGER PRIMARY KEY, body BLOB);
  CREATE TABLE x_acme_real (id REAL PRIMARY KEY, body BLOB) STRICT;
  CREATE TABLE x_acme_keyless (id INTEGER, body BLOB) STRICT;
  CREATE VIRTUAL TABLE x_acme_find USING fts5(t);
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-values-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "a.amqhora")
    {:ok, c} = Testing.create(path, argon2: {8, 1})
    {:ok, app} = Amqhora.open_app_connection(c)

    on_exit(fn ->
      Sqlite3.close(app)
      File.rm_rf!(dir)
    end)

    :ok = Sqlite3.execute(app, @tables)
    Encryption.add_password!(c, "old")
    %{c: c, app: app, path: path}
  end

  defp run!(app, sql, params \\ []) do
    {:ok, stmt} = Sqlite3.prepare(app, sql)
    :ok = Sqlite3.bind(stmt, params)
    {:ok, rows} = Sqlite3.fetch_all(app, stmt)
    :ok = Sqlite3.release(app, stmt)
    rows
  end

  defp code({:error, %Error{code: code}}), do: code

  # every implementation must bind a value to the same bytes
  test "the context is the format's" do
    want =
      "x_acme_notes.body" <>
        <<0, 4, 2::64, 7, 8>> <>
        <<1, 8::64, 255, 255, 255, 255, 255, 255, 255, 254>> <> <<3, 2::64, 0xC3, 0xA9>>

    assert Values.context("x_acme_notes", "body", blob: <<7, 8>>, integer: -2, text: "é") == want
  end

  test "a place that a rekey could not search is refused", %{c: c, app: app} do
    for {table, column, row} <- [
          {"x_acme_none", "body", @note},
          {"x_acme_loose", "body", [1]},
          {"x_acme_real", "body", [1]},
          {"x_acme_real", "body", [1.5]},
          {"x_acme_keyless", "body", [1]},
          {"x_acme_find", "t", [1]},
          {"x_acme_notes", "title", @note},
          {"x_acme_notes", "id", @note},
          {"x_acme_notes", "gone", @note},
          {"x_acme_notes", "body", [1]},
          {"x_acme_notes", "body", []},
          {"x_acme_log", "a", ["mon", 1]},
          {"x_acme_log", "a", [1, <<0xFF>>]},
          {"x_acme_log", "a", [0x8000000000000000, "mon"]}
        ] do
      assert_raise ArgumentError, fn -> Encryption.seal_value(c, table, column, row, "x") end
    end

    # a table the app has just created is usable at once
    run!(app, "CREATE TABLE x_acme_late (id INTEGER PRIMARY KEY, body BLOB) STRICT")
    assert {:ok, _} = Encryption.seal_value(c, "x_acme_late", "body", [1], "x")
  end

  test "a rekey by another program seals the values again", %{c: c, app: app, path: path} do
    before = Encryption.seal_value!(c, "x_acme_notes", "body", @note, "one")
    run!(app, "INSERT INTO x_acme_notes VALUES (?, 't', ?)", [{:blob, "n1"}, {:blob, before}])
    odd = [-5, "\uFEFFa\0b"]
    a = Encryption.seal_value!(c, "x_acme_log", "a", odd, "")
    named = Encryption.seal_value!(c, "x_acme_log", ~s(odd "name?), odd, "odd")
    run!(app, "INSERT INTO x_acme_log VALUES (?, -5, ?, ?)", [List.last(odd), {:blob, a}, {:blob, named}])

    {:ok, other} = Testing.open(path, argon2: {8, 1})
    Encryption.unlock!(other, "old")
    Encryption.rekey_with_password!(other, "new")
    :ok = Amqhora.close(other)

    assert code(Encryption.open_value(c, "x_acme_notes", "body", @note, before)) == :locked
    Encryption.unlock!(c, "new")
    assert code(Encryption.open_value(c, "x_acme_notes", "body", @note, before)) == :corrupt
    [[now]] = run!(app, "SELECT body FROM x_acme_notes")
    assert Encryption.open_value!(c, "x_acme_notes", "body", @note, now) == "one"
    [[a, named]] = run!(app, ~s(SELECT a, "odd ""name?" FROM x_acme_log))
    assert Encryption.open_value!(c, "x_acme_log", "a", odd, a) == ""
    assert Encryption.open_value!(c, "x_acme_log", ~s(odd "name?), odd, named) == "odd"
  end

  test "a rekey changes nothing if a value does not open", %{c: c, app: app} do
    sealed = Encryption.seal_value!(c, "x_acme_notes", "body", @note, "one")
    run!(app, "INSERT INTO x_acme_notes VALUES (x'6e31', 't', ?1), (x'6e32', 't', ?1)", [{:blob, sealed}])
    assert code(Encryption.rekey_with_password(c, "new")) == :corrupt
    assert run!(app, "SELECT DISTINCT body FROM x_acme_notes") == [[sealed]]
    Encryption.lock(c)
    Encryption.unlock!(c, "old")
    assert Encryption.open_value!(c, "x_acme_notes", "body", @note, sealed) == "one"
  end

  # sealing inside the app's write transaction keeps a rekey out until the value is stored
  test "a rekey waits for a value that is being stored", %{c: c, app: app, path: path} do
    run!(app, "BEGIN IMMEDIATE")
    sealed = Encryption.seal_value!(c, "x_acme_notes", "body", @note, "one")
    {:ok, other} = Testing.open(path, argon2: {8, 1})
    Encryption.unlock!(other, "old")
    rekey = Task.async(fn -> Encryption.rekey_with_password(other, "new") end)
    assert Task.yield(rekey, 200) == nil
    run!(app, "INSERT INTO x_acme_notes VALUES (x'6e31', 't', ?)", [{:blob, sealed}])
    run!(app, "COMMIT")
    assert {:ok, _} = Task.await(rekey, 30_000)
    Encryption.unlock!(c, "new")
    [[now]] = run!(app, "SELECT body FROM x_acme_notes")
    assert Encryption.open_value!(c, "x_acme_notes", "body", @note, now) == "one"
  end
end

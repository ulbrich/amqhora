defmodule Amqhora.WriteTxTest do
  # The callback of a write and the app's own connection: the line every
  # library draws around the statements of the callback (the cases of Rust's
  # tests/streaming.rs, Go's streaming_test.go and TypeScript's
  # guard.test.ts), and open_app_connection.
  use ExUnit.Case, async: true

  alias Amqhora.{ID, WriteTx}
  alias Exqlite.Sqlite3

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-tx-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # a container with the app's setup SQL run through its own connection, and a file
  defp with_file(dir, setup, fun) do
    {:ok, c} = Amqhora.create(Path.join(dir, "#{System.unique_integer([:positive])}.amqhora"))
    {:ok, app} = Amqhora.open_app_connection(c)

    try do
      if setup != "", do: :ok = Sqlite3.execute(app, setup)
      {:ok, f} = Amqhora.create_file(c, @root, "a")
      fun.(c, app, f)
    after
      Sqlite3.close(app)
      Amqhora.close(c)
    end
  end

  defp one(app, sql, params \\ []) do
    {:ok, stmt} = Sqlite3.prepare(app, sql)

    try do
      :ok = Sqlite3.bind(stmt, params)

      case Sqlite3.step(app, stmt) do
        {:row, [v | _]} -> v
        :done -> nil
      end
    after
      Sqlite3.release(app, stmt)
    end
  end

  # Runs call in the callback of a streamed write; returns the write's
  # result ({:raised, e} if it raised) and the call's error, if any. With
  # ignore, the callback goes on as if the call had succeeded.
  defp run(c, f, call, ignore) do
    me = self()

    callback = fn tx ->
      try do
        case call.(tx) do
          {:error, e} ->
            send(me, {:failed, e})
            if ignore, do: :ok, else: {:error, e}

          _ ->
            :ok
        end
      rescue
        e ->
          send(me, {:failed, e})
          if ignore, do: :ok, else: reraise(e, __STACKTRACE__)
      end
    end

    result =
      try do
        Amqhora.write(c, f, {:stream, ["x"]}, media_type: "text/plain", transaction: callback)
      rescue
        e -> {:raised, e}
      end

    failed =
      receive do
        {:failed, e} -> e
      after
        0 -> nil
      end

    {result, failed}
  end

  defp refused?({{:raised, %ArgumentError{}}, %ArgumentError{}}), do: true
  defp refused?(_), do: false

  defp execute(sql, values \\ []), do: fn tx -> WriteTx.execute(tx, sql, values) end

  test "guards the statements of the callback", %{dir: dir} do
    with_file(
      dir,
      "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT UNIQUE); CREATE VIRTUAL TABLE x_f USING fts5(a);",
      fn
        c, app, f ->
          :ok = Amqhora.set_keep_copies(c, f, 0)
          {:ok, _} = Amqhora.Search.query(c, "a", 10)

          state = fn ->
            "#{one(app, "SELECT count(*) FROM x_t")} rows " <>
              "#{one(app, "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)")}, " <>
              "#{one(app, "SELECT count(*) FROM versions")} versions, #{one(app, "SELECT count(*) FROM nodes")} nodes"
          end

          for {sql, values} <- [
                {"INSERT INTO x_t(v) VALUES (?)", ["p"]},
                {"UPDATE x_t SET v=? WHERE v=?", ["q", "p"]},
                {"DELETE FROM x_t WHERE v=?", ["q"]},
                {"INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL LIMIT 1", []},
                {"SELECT count(*) FROM versions", []},
                {" \vSELECT count(*) FROM versions", []},
                {"WITH a(n) AS (SELECT 'w') INSERT INTO x_t(v) SELECT n FROM a", []},
                {"INSERT INTO x_t(v) VALUES ('r') RETURNING k", []},
                {"SELECT name FROM sqlite_schema", []},
                {"SELECT count(*) FROM main.nodes JOIN versions ON versions.node_id = nodes.id", []}
              ] do
            assert {{:ok, _}, nil} = run(c, f, execute(sql, values), false), sql
          end

          assert state.() == "3 rows ,w,r, 1 versions, 2 nodes"
          before = state.()

          for sql <- [
                "DELETE FROM nodes",
                "WITH a(n) AS (SELECT 1) DELETE FROM nodes",
                "UPDATE nodes SET name = 'b'",
                "DELETE FROM versions",
                "INSERT INTO container_properties VALUES ('k', 'v')",
                "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
                "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
                "SELECT * FROM cache_search_data",
                "DELETE FROM cache_search_docsize",
                "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'",
                "INSERT INTO x_f(x_f) VALUES ('rebuild')",
                "INSERT INTO x_f VALUES ('a')",
                "SELECT * FROM x_f",
                "SELECT * FROM pragma_table_info('nodes')",
                "SELECT * FROM json_each('[1]')",
                "PRAGMA user_version",
                "PRAGMA foreign_keys = OFF",
                "INSERT INTO x_t(v) VALUES ('a'); INSERT INTO x_t(v) VALUES ('b')",
                "ATTACH ':memory:' AS m",
                "DETACH m",
                "BEGIN",
                "COMMIT",
                "SAVEPOINT s",
                "CREATE TABLE x_new(a)",
                "CREATE TEMP TABLE x_new(a)",
                "DROP TABLE x_t",
                "ALTER TABLE x_t ADD COLUMN w",
                "CREATE INDEX x_t_v2 ON x_t(v)",
                "ANALYZE",
                "REINDEX",
                "EXPLAIN INSERT INTO x_t(v) VALUES ('e')",
                "EXPLAIN SELECT * FROM x_t",
                "explain query plan SELECT * FROM x_t",
                "VACUUM",
                "VACUUM INTO 'x.db'",
                " -- a comment\n/* another */ ;vacuum main",
                " \vVACUUM",
                "\t\v vacuum main",
                " \vEXPLAIN SELECT * FROM x_t",
                "\n\vEXPLAIN QUERY PLAN SELECT * FROM x_t",
                "SELECT * FROM temp.sqlite_schema",
                "SELECT * FROM sqlite_temp_master",
                "SELECT * FROM trash",
                "SELECT id FROM \"live_nodes\"",
                "SELECT * FROM main.Version_Tips",
                "SELECT * FROM x_missing"
              ],
              ignore <- [false, true] do
            assert refused?(run(c, f, execute(sql), ignore)), "#{sql} (ignored: #{ignore})"
            assert state.() == before, "#{sql} (ignored: #{ignore})"
          end

          {:ok, _} = Amqhora.write(c, f, "after", media_type: "text/plain")
      end
    )
  end

  test "runs exactly one statement", %{dir: dir} do
    with_file(dir, "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)", fn c, app, f ->
      :ok = Amqhora.set_keep_copies(c, f, :all)

      state = fn ->
        "#{one(app, "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)")}, " <>
          "#{one(app, "SELECT count(*) FROM versions")} versions"
      end

      for {sql, values} <- [
            {"INSERT INTO x_t(v) VALUES ('a');", []},
            {"INSERT INTO x_t(v) VALUES ('b') ; -- done\n /* really; */ \t\f\r\n", []},
            {"INSERT INTO x_t(v) VALUES (';')", []},
            {"INSERT INTO \"x_t\"(v) VALUES ('c') -- a comment; with a semicolon", []},
            {"INSERT INTO [x_t](v) VALUES ('d'); /* a comment to the end", []},
            {"INSERT INTO x_t(v) VALUES (?)", ["e"]},
            {"INSERT INTO x_t(v) VALUES (?2 || ?1)", ["g", "f"]},
            {"INSERT INTO x_t(v) VALUES (?1 || ?1)", ["h"]},
            {"INSERT INTO x_t(v) VALUES (?3 || CAST(x'3b3b' AS TEXT) || ?) ;", ["x", "y", "i", "z"]},
            {" \v\t\vINSERT INTO x_t(v) VALUES ('j')", []},
            {" -- comment\n\v INSERT INTO x_t(v) VALUES ('k')", []},
            # ?NNN with leading zeros is parameter NNN, as SQLite reads it
            {"INSERT INTO x_t(v) VALUES (?01)", ["l"]},
            {"INSERT INTO x_t(v) VALUES (?002 || ?1 || ?02)", ["m", "n"]},
            # a double-quoted string, as SQLite's default build reads it
            {~s|INSERT INTO x_t(v) VALUES ("o")|, []}
          ] do
        assert {{:ok, _}, nil} = run(c, f, execute(sql, values), false), inspect(sql)
      end

      assert state.() == "a,b,;,c,d,e,fg,hh,i;;z,j,k,l,nmn,o, 14 versions"
      before = state.()

      for {sql, values} <- [
            {";INSERT INTO x_t(v) VALUES ('semi')", []},
            {"  ; SELECT 1", []},
            {"/* first */ -- then\n;INSERT INTO x_t(v) VALUES ('semi')", []},
            {";", []},
            {" ; ;", []},
            {"", []},
            {" \n\t", []},
            {" -- nothing\n", []},
            {"/* only a comment */", []},
            {"INSERT INTO x_t(v) VALUES ('nul')\0", []},
            {"INSERT INTO x_t(v) VALUES ('nul');\0", []},
            {"INSERT INTO x_t(v) VALUES ('nul')\0; DELETE FROM x_t", []},
            {"INSERT INTO x_t(v) VALUES ('nul\0')", []},
            {"INSERT INTO x_t(v) VALUES ('one'); INSERT INTO x_t(v) VALUES ('two')", []},
            {"INSERT INTO x_t(v) VALUES ('one');;", []},
            {"INSERT INTO x_t(v) VALUES ('one'); ;", []},
            {"INSERT INTO x_t(v) VALUES ('one'); x", []},
            {"INSERT INTO x_t(v) VALUES ('one');\v", []},
            {"INSERT INTO x_t(v) VALUES ('one')\v;", []},
            {"INSERT INTO x_t(v) VALUES ('one'); \v", []},
            {"INSERT INTO x_t(v) VALUES ($a(;)); x", ["one"]},
            {"\vINSERT INTO x_t(v) VALUES ('one')", []},
            {"/* a */\vINSERT INTO x_t(v) VALUES ('one')", []},
            {" \v; INSERT INTO x_t(v) VALUES ('one')", []},
            {"INSERT INTO x_t(v) VALUES (?)", []},
            {"INSERT INTO x_t(v) VALUES (?)", ["one", "two"]},
            {"INSERT INTO x_t(v) VALUES ('one')", ["one"]},
            {"INSERT INTO x_t(v) VALUES (?2)", ["one"]},
            {"INSERT INTO x_t(v) VALUES (?1 || ?1)", ["one", "two"]},
            {"INSERT INTO x_t(v) VALUES (?3)", ["one"]}
          ],
          ignore <- [false, true] do
        assert refused?(run(c, f, execute(sql, values), ignore)), "#{inspect(sql)} (ignored: #{ignore})"
        assert state.() == before, "#{inspect(sql)} (ignored: #{ignore})"
      end

      # what follows the first statement is refused without being compiled
      for sql <- [
            "INSERT INTO x_t(v) VALUES ('one'); SELECT * FROM x_missing",
            "INSERT INTO x_t(v) VALUES ('one'); PRAGMA foreign_keys = OFF",
            "INSERT INTO x_t(v) VALUES ('one'); ("
          ] do
        {_, failed} = result = run(c, f, execute(sql), false)
        assert refused?(result), sql
        assert failed.message =~ "more than one statement"
      end

      assert one(app, "PRAGMA foreign_keys") == 1
      assert state.() == before
    end)
  end

  test "takes positional values only", %{dir: dir} do
    with_file(dir, "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)", fn c, app, f ->
      :ok = Amqhora.set_keep_copies(c, f, :all)

      state = fn ->
        "#{one(app, "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)")}, " <>
          "#{one(app, "SELECT count(*) FROM versions")} versions"
      end

      one_p = "INSERT INTO x_t(v) VALUES (?)"
      two_p = "INSERT INTO x_t(v) VALUES (?1 || ?2)"

      for {what, call} <- [
            {"text", execute(one_p, ["a"])},
            {"text and integer", execute(two_p, ["b", 1])},
            {"a float", execute(two_p, ["c", 2.5])},
            {"a BLOB", execute(two_p, ["d", {:blob, "e"}])},
            {"nil", execute(two_p, ["f", nil])},
            {"a boolean", execute(two_p, ["g", true])},
            {"the largest integer", execute(two_p, ["h", 0x7FFFFFFFFFFFFFFF])},
            {"no values", execute("INSERT INTO x_t(v) VALUES ('i')")},
            {"empty list", execute("INSERT INTO x_t(v) VALUES ('j')", [])}
          ] do
        assert {{:ok, _}, nil} = run(c, f, call, false), what
      end

      assert state.() == "a,b1,c2.5,de,g1,h9223372036854775807,i,j, 9 versions"
      before = state.()

      for {what, call} <- [
            {":a", execute("INSERT INTO x_t(v) VALUES (:a)", ["one"])},
            {"@a", execute("INSERT INTO x_t(v) VALUES (@a)", ["one"])},
            {"$a", execute("INSERT INTO x_t(v) VALUES ($a)", ["one"])},
            {"$1", execute("INSERT INTO x_t(v) VALUES ($1)", ["one"])},
            {"#a", execute("INSERT INTO x_t(v) VALUES (#a)", ["one"])},
            {"#1", execute("INSERT INTO x_t(v) VALUES (#1)", ["one"])},
            {"$a::b", execute("INSERT INTO x_t(v) VALUES ($a::b)", ["one"])},
            {"$a(x)", execute("INSERT INTO x_t(v) VALUES ($a(x))", ["one"])},
            {"$a(;)", execute("INSERT INTO x_t(v) VALUES ($a(;) || ';')", ["one"])},
            {"?1 and :a", execute("INSERT INTO x_t(v) VALUES (?1 || :a)", ["one", "two"])},
            {"by name", execute(one_p, %{"?1" => "one"})},
            {"too few", execute(two_p, ["one"])},
            {"too many", execute(one_p, ["one", "two"])},
            {"none for one", execute(one_p)},
            {"an atom", execute(one_p, [:one])},
            {"a tuple", execute(one_p, [{:text, "one"}])},
            {"an integer beyond 64 bits", execute(one_p, [0x8000000000000000])},
            {"an integer below 64 bits", execute(one_p, [-0x8000000000000001])},
            {"text that is not UTF-8", execute(one_p, ["a\xFFb"])},
            {"a statement that is not UTF-8", execute("INSERT INTO x_t(v) VALUES ('\xFF')")},
            {"a statement that is not text", execute(:sql)}
          ],
          ignore <- [false, true] do
        assert refused?(run(c, f, call, ignore)), "#{what} (ignored: #{ignore})"
        assert state.() == before, "#{what} (ignored: #{ignore})"
      end
    end)
  end

  test "counts only the rows a statement changed", %{dir: dir} do
    with_file(dir, "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)", fn c, _app, f ->
      me = self()

      {:ok, _} =
        Amqhora.write(c, f, "x",
          transaction: fn tx ->
            send(me, {:inserted, WriteTx.execute!(tx, "INSERT INTO x_t(v) VALUES ('a'), ('b')")})
            send(me, {:read, WriteTx.execute!(tx, "SELECT count(*) FROM x_t")})
            send(me, {:none, WriteTx.execute!(tx, "UPDATE x_t SET v = 'c' WHERE k = 99")})
          end
        )

      assert_received {:inserted, 2}
      assert_received {:read, 0}
      assert_received {:none, 0}
    end)
  end

  test "sqlite_sequence changes only as SQLite's bookkeeping of an app table", %{dir: dir} do
    with_file(dir, "CREATE TABLE x_a (k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)", fn c, app, f ->
      assert {{:ok, _}, nil} = run(c, f, execute("INSERT INTO x_a(v) VALUES ('a')"), false)
      assert {{:ok, _}, nil} = run(c, f, execute("SELECT seq FROM sqlite_sequence"), false)

      for sql <- ["UPDATE sqlite_sequence SET seq = 100", "DELETE FROM sqlite_sequence"], ignore <- [false, true] do
        assert refused?(run(c, f, execute(sql), ignore)), sql
      end

      assert one(app, "SELECT seq FROM sqlite_sequence WHERE name = 'x_a'") == 1
      assert one(app, "SELECT count(*) FROM x_a") == 1
    end)
  end

  test "must not call the container", %{dir: dir} do
    with_file(dir, "", fn c, _app, f ->
      me = self()

      for {name, call} <- [
            {"node", fn -> Amqhora.node(c, f) end},
            {"create_folder", fn -> Amqhora.create_folder(c, @root, "b") end},
            {"write", fn -> Amqhora.write(c, f, "y", media_type: "text/plain") end},
            {"close", fn -> Amqhora.close(c) end}
          ] do
        assert_raise ArgumentError, fn ->
          Amqhora.write(c, f, {:stream, ["x"]},
            media_type: "text/plain",
            transaction: fn _tx ->
              try do
                call.()
              rescue
                e -> send(me, {:inside, name, e})
              end

              :ok
            end
          )
        end

        assert_received {:inside, ^name, %ArgumentError{}}
      end

      assert {:ok, []} = Amqhora.versions(c, f)
      {:ok, _} = Amqhora.create_folder(c, @root, "b")
    end)
  end

  test "refuses everything after SQLite rolled back", %{dir: dir} do
    setup =
      "CREATE TABLE x_t (v TEXT UNIQUE); INSERT INTO x_t VALUES ('a'); CREATE TABLE x_r (v TEXT); " <>
        "CREATE TRIGGER x_r_rollback BEFORE INSERT ON x_r BEGIN SELECT RAISE(ROLLBACK, 'no'); END"

    with_file(dir, setup, fn c, app, f ->
      {:ok, %{keep_copies: keep}} = Amqhora.node(c, f)
      me = self()

      for rollback <- ["INSERT OR ROLLBACK INTO x_t VALUES ('a')", "INSERT INTO x_r VALUES ('a')"],
          go_on <- [false, true] do
        result =
          try do
            Amqhora.write(c, f, {:stream, ["x"]},
              media_type: "text/plain",
              transaction: fn tx ->
                send(me, {:first, WriteTx.execute(tx, rollback)})

                if go_on do
                  for call <- [
                        fn -> WriteTx.execute(tx, "INSERT INTO x_t VALUES ('after')") end,
                        fn -> WriteTx.set_keep_copies(tx, f, :all) end
                      ] do
                    send(
                      me,
                      {:later,
                       try do
                         call.()
                       rescue
                         e -> e
                       end}
                    )
                  end
                end

                :ok
              end
            )
          rescue
            e -> e
          end

        assert_received {:first, {:error, %Amqhora.SQLiteError{} = first}}

        if go_on do
          assert_received {:later, %ArgumentError{}}
          assert_received {:later, %ArgumentError{}}
        end

        # the error of the first statement that failed, not a later refusal
        assert {:error, ^first} = result

        assert one(app, "SELECT count(*) FROM versions") == 0
        assert one(app, "SELECT count(*) FROM x_t") == 1
        assert {:ok, %{keep_copies: ^keep}} = Amqhora.node(c, f)
      end

      {:ok, _} = Amqhora.write(c, f, "after", media_type: "text/plain")
    end)
  end

  # the four writes with a callback: write and create_file, each with content
  # in memory and streamed; returns the write's result, {:raised, e} if it raised
  defp writes(c, f) do
    for {name, write} <- [
          {"write", &Amqhora.write(c, f, "x", media_type: "text/plain", transaction: &1)},
          {"streamed write", &Amqhora.write(c, f, {:stream, ["x"]}, media_type: "text/plain", transaction: &1)},
          {"create_file", &Amqhora.create_file(c, @root, new_name(), content: "x", transaction: &1)},
          {"streamed create_file",
           &Amqhora.create_file(c, @root, new_name(), content: {:stream, ["x"]}, transaction: &1)}
        ] do
      {name,
       fn callback ->
         try do
           write.(callback)
         rescue
           e -> {:raised, e}
         end
       end}
    end
  end

  defp new_name, do: "new #{System.unique_integer([:positive])}"

  test "fails the whole write after any failed statement, even one the callback caught", %{dir: dir} do
    setup = "CREATE TABLE x_t (k TEXT PRIMARY KEY); INSERT INTO x_t VALUES ('taken'); CREATE TABLE x_u (v TEXT UNIQUE)"

    with_file(dir, setup, fn c, app, f ->
      me = self()
      {:ok, before} = Amqhora.Testing.dump(c)
      conflict = "INSERT INTO x_t VALUES ('taken')"

      # each: what the callback does after its x_u row; the first failure it reports
      callbacks = [
        # the error of execute/3 ignored, then :ok
        {"ignored", :sqlite,
         fn tx ->
           send(me, {:first, WriteTx.execute(tx, conflict)})
           :ok
         end},
        # execute!/3 rescued, then {:ok, _}
        {"rescued", :sqlite,
         fn tx ->
           try do
             WriteTx.execute!(tx, conflict)
           rescue
             e -> send(me, {:first, {:error, e}})
           end

           {:ok, :done}
         end},
        # a valid statement after the failed one is refused; the write fails
        # with the first error, not the refusal
        {"carried on", :sqlite,
         fn tx ->
           send(me, {:first, WriteTx.execute(tx, conflict)})

           send(
             me,
             {:later,
              try do
                WriteTx.execute(tx, "INSERT INTO x_t VALUES ('free')")
              rescue
                e -> e
              end}
           )

           send(
             me,
             {:later,
              try do
                WriteTx.set_keep_copies(tx, f, :all)
              rescue
                e -> e
              end}
           )

           :ok
         end},
        # the callback raises an error of its own after the failed statement
        {"raised", :sqlite,
         fn tx ->
           send(me, {:first, WriteTx.execute(tx, conflict)})
           raise "app"
         end},
        # a query of a missing table, rescued: refused as it compiles
        {"missing table", :refused,
         fn tx ->
           try do
             WriteTx.execute!(tx, "SELECT * FROM x_missing")
           rescue
             e -> send(me, {:first, {:error, e}})
           end

           :ok
         end},
        # set_keep_copies with a check that fails, ignored; a statement after
        # it is refused
        {"keep copies not found", :not_found,
         fn tx ->
           send(me, {:first, WriteTx.set_keep_copies(tx, ID.parse!("0190a0b0-0000-7000-8000-0000000000ff"), 1)})

           send(
             me,
             {:later,
              try do
                WriteTx.execute(tx, "INSERT INTO x_t VALUES ('free')")
              rescue
                e -> e
              end}
           )

           :ok
         end},
        # set_keep_copies with an invalid number of copies, rescued
        {"keep copies invalid", :refused,
         fn tx ->
           try do
             WriteTx.set_keep_copies(tx, f, -1)
           rescue
             e -> send(me, {:first, {:error, e}})
           end

           :ok
         end}
      ]

      for {write_name, write} <- writes(c, f), {name, kind, callback} <- callbacks do
        result =
          write.(fn tx ->
            1 = WriteTx.execute!(tx, "INSERT INTO x_u VALUES ('row')")
            callback.(tx)
          end)

        assert_received {:first, {:error, first}}, "#{write_name}, #{name}"

        case kind do
          :sqlite ->
            assert %Amqhora.SQLiteError{} = first
            assert first.message =~ "UNIQUE"
            assert {:error, ^first} = result, "#{write_name}, #{name}"

          :refused ->
            assert %ArgumentError{} = first
            assert {:raised, ^first} = result, "#{write_name}, #{name}"

          :not_found ->
            assert %Amqhora.Error{code: :not_found} = first
            assert {:error, ^first} = result, "#{write_name}, #{name}"
            assert_received {:later, %ArgumentError{}}
        end

        if name == "carried on" do
          assert_received {:later, %ArgumentError{}}
          assert_received {:later, %ArgumentError{}}
        end

        assert {:ok, ^before} = Amqhora.Testing.dump(c), "#{write_name}, #{name}"
        assert one(app, "SELECT count(*) FROM x_u") == 0
        assert one(app, "SELECT count(*) FROM x_t") == 1
      end

      # a conflict the app expects is written so that it does not fail
      for {write_name, write} <- writes(c, f) do
        assert {:ok, _} =
                 write.(fn tx ->
                   0 = WriteTx.execute!(tx, "INSERT INTO x_t VALUES ('taken') ON CONFLICT DO NOTHING")
                   1 = WriteTx.execute!(tx, "INSERT INTO x_u VALUES (?) ON CONFLICT (v) DO NOTHING", [write_name])
                 end),
               write_name

        assert one(app, "SELECT count(*) FROM x_u WHERE v = ?", [write_name]) == 1
      end
    end)
  end

  test "commits its rows and keep copies with the version, and nothing when it fails", %{dir: dir} do
    with_file(dir, "CREATE TABLE x_t (v)", fn c, app, f ->
      me = self()

      {:ok, v} =
        Amqhora.write(c, f, "one",
          media_type: "text/plain",
          transaction: fn tx ->
            send(me, {:tx, tx.file, tx.version})
            1 = WriteTx.execute!(tx, "INSERT INTO x_t VALUES (?)", [{:blob, tx.version}])
            :ok = WriteTx.set_keep_copies(tx, f, 5)
          end
        )

      assert_received {:tx, ^f, ^v}
      assert one(app, "SELECT v FROM x_t") == v
      assert {:ok, %{keep_copies: 5, head: ^v}} = Amqhora.node(c, f)

      # the checks of set_keep_copies
      {:ok, folder} = Amqhora.create_folder(c, @root, "folder")

      assert {:error, %Amqhora.Error{code: :not_a_file}} =
               Amqhora.write(c, f, "x", transaction: &WriteTx.set_keep_copies(&1, folder, 0))

      # an exception, and {:error, reason}, roll everything back
      assert_raise RuntimeError, "app", fn ->
        Amqhora.write(c, f, "two",
          transaction: fn tx ->
            WriteTx.execute!(tx, "INSERT INTO x_t VALUES ('two')")
            raise "app"
          end
        )
      end

      assert {:error, :app} =
               Amqhora.write(c, f, "two",
                 transaction: fn tx ->
                   WriteTx.execute!(tx, "INSERT INTO x_t VALUES ('two')")
                   {:error, :app}
                 end
               )

      assert one(app, "SELECT count(*) FROM x_t") == 1
      assert {:ok, "one"} = Amqhora.read(c, f)

      # a new file with its first version
      {:ok, id} =
        Amqhora.create_file(c, @root, "b",
          content: "b",
          transaction: fn tx ->
            WriteTx.execute!(tx, "INSERT INTO x_t VALUES (?)", [{:blob, tx.file}])
          end
        )

      assert one(app, "SELECT count(*) FROM x_t WHERE v = ?", [{:blob, id}]) == 1

      # a callback after the write is over, from another process, and not a function
      {:ok, _} = Amqhora.write(c, f, "three", transaction: &send(me, {:kept, &1}))
      assert_received {:kept, kept}
      assert_raise ArgumentError, fn -> WriteTx.execute(kept, "SELECT 1") end

      {:ok, _} =
        Amqhora.write(c, f, "four",
          transaction: fn tx ->
            inside = self()

            spawn(fn ->
              result =
                try do
                  WriteTx.execute(tx, "SELECT 1")
                rescue
                  e -> e
                end

              send(inside, {:other, result})
            end)

            receive do
              {:other, e} -> send(me, {:other, e})
            end
          end
        )

      assert_received {:other, %ArgumentError{}}
      assert_raise ArgumentError, fn -> Amqhora.write(c, f, "four", transaction: :not_a_function) end
      assert {:ok, "four"} = Amqhora.read(c, f)
      assert_raise ArgumentError, fn -> Amqhora.create_file(c, @root, "c", transaction: fn _ -> :ok end) end
      assert_raise ArgumentError, fn -> Amqhora.revert(c, f, v, transaction: fn _ -> :ok end) end
      # without a callback, a plain write
      {:ok, _} = Amqhora.write(c, f, "five", transaction: nil)
    end)
  end

  describe "open_app_connection" do
    test "shares the file, and is read-only for a read-only container", %{dir: dir} do
      path = Path.join(dir, "app.amqhora")
      {:ok, c} = Amqhora.create(path)
      {:ok, app} = Amqhora.open_app_connection(c)
      :ok = Sqlite3.execute(app, "CREATE TABLE x_app (node BLOB REFERENCES nodes(id) ON DELETE CASCADE)")
      {:ok, f} = Amqhora.create_file(c, @root, "a")
      :ok = Sqlite3.execute(app, "INSERT INTO x_app VALUES (x'#{ID.hex(f)}')")

      assert {:error, "FOREIGN KEY constraint failed"} =
               Sqlite3.execute(app, "INSERT INTO x_app VALUES (x'ffffffffffffffffffffffffffffffff')")

      assert one(app, "PRAGMA trusted_schema") == 0
      assert one(app, "PRAGMA foreign_keys") == 1
      Sqlite3.close(app)
      :ok = Amqhora.close(c)

      {:ok, r} = Amqhora.open(path, read_only: true)
      {:ok, ro} = Amqhora.open_app_connection(r)
      assert one(ro, "SELECT count(*) FROM x_app") == 1
      assert one(ro, "PRAGMA query_only") == 1
      assert {:error, _} = Sqlite3.execute(ro, "DELETE FROM x_app")
      Sqlite3.close(ro)
      assert_raise ArgumentError, fn -> Amqhora.open_app_connection(r, wal: true) end
      :ok = Amqhora.close(r)
    end

    test "needs a file and an open container" do
      {:ok, c} = Amqhora.create(":memory:")
      assert_raise ArgumentError, fn -> Amqhora.open_app_connection(c) end
      assert_raise ArgumentError, fn -> Amqhora.open_app_connection(c, journal: :wal) end
      :ok = Amqhora.close(c)
      assert {:error, %Amqhora.ClosedError{}} = Amqhora.open_app_connection(c)
    end

    test "fails with SQLite's error when the file cannot be opened or put in WAL mode", %{dir: dir} do
      assert Amqhora.AppConnection.busy_timeout() == 5000
      sub = Path.join(dir, "locked")
      File.mkdir_p!(sub)
      path = Path.join(sub, "a.amqhora")
      {:ok, c} = Amqhora.create(path)
      # the folder cannot take a -wal file, so the file stays in DELETE
      File.chmod!(sub, 0o555)

      try do
        assert {:error, %Amqhora.SQLiteError{message: message}} = Amqhora.open_app_connection(c, wal: true)
        assert message =~ "readonly"
      after
        File.chmod!(sub, 0o755)
      end

      # the file is gone
      File.rm!(path)
      assert {:error, %Amqhora.SQLiteError{}} = Amqhora.open_app_connection(c)
      :ok = Amqhora.close(c)
    end

    test "keeps WAL mode until the last connection closes", %{dir: dir} do
      path = Path.join(dir, "wal.amqhora")
      {:ok, c} = Amqhora.create(path)
      {:ok, app} = Amqhora.open_app_connection(c, wal: true)
      assert one(app, "PRAGMA journal_mode") == "wal"
      {:ok, _} = Amqhora.create_file(c, @root, "a", content: "x")
      :ok = Amqhora.close(c)
      assert one(app, "PRAGMA journal_mode") == "wal"
      Sqlite3.close(app)
      {:ok, c} = Amqhora.open(path)
      :ok = Amqhora.close(c)
      {:ok, check} = Sqlite3.open(path)
      assert one(check, "PRAGMA journal_mode") == "delete"
      Sqlite3.close(check)
      refute File.exists?(path <> "-wal")
    end
  end
end

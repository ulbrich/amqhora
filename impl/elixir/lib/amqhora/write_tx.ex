defmodule Amqhora.WriteTx do
  @moduledoc """
  The transaction of a new version, which the `:transaction` callback of
  `Amqhora.write/4` and `Amqhora.create_file/4` gets: SQL on the app's own
  tables that commits with the version, or not at all (SPECIFICATION 5,
  "Rows that belong to a new version").

  `file` is the ID of the file the version belongs to (for `create_file`,
  the new file), `version` the ID of the new version. `execute/3` and
  `set_keep_copies/3` are valid only while the callback runs, and only in
  the process it runs in (the container's). The callback must not call its
  container: such a call raises `ArgumentError`, and the write fails.

  The callback returns `{:error, reason}` to roll the write back (the write
  then returns `{:error, reason}`); any other value commits it. An exception
  it raises rolls the write back and is raised again in the caller.

  A call of the transaction that fails, a statement refused
  (`ArgumentError`) or failed in SQLite (`Amqhora.SQLiteError`), or
  `set_keep_copies/3` with any error (`Amqhora.Error` for a failed check
  included), fails the whole write, even if the callback rescues or ignores
  the error: every further call is refused without running, and the write rolls back and fails with the
  error of the first statement that failed, whatever the callback returns
  or raises. SQLite undoes only the failed statement, so a callback that
  carried on would otherwise commit the version with part of its rows. A
  statement whose failure the app expects is written so that it does not
  fail (`INSERT … ON CONFLICT DO NOTHING`).
  """

  alias Amqhora.{Content, DB, SQLiteError}
  alias Exqlite.Sqlite3

  @enforce_keys [:file, :version, :owner, :ref]
  defstruct [:file, :version, :owner, :ref]

  @type t :: %__MODULE__{file: Amqhora.ID.t(), version: Amqhora.ID.t(), owner: pid(), ref: reference()}

  @typedoc """
  A value a statement takes: nil, an integer of 64 bits, a float, a boolean
  (1 or 0), text (a binary of valid UTF-8) or `{:blob, binary}`.
  """
  @type value :: nil | integer() | float() | boolean() | String.t() | {:blob, binary()}

  @key :amqhora_write_tx

  # Everything SQLite's authorizer may be asked about other than reading,
  # writing rows and calling functions: refused while a statement of the
  # callback is compiled (exqlite's authorizer refuses by action only; the
  # tables are checked in the program, see check_program!/2).
  @denied [
    :create_index,
    :create_table,
    :create_temp_index,
    :create_temp_table,
    :create_temp_trigger,
    :create_temp_view,
    :create_trigger,
    :create_view,
    :drop_index,
    :drop_table,
    :drop_temp_index,
    :drop_temp_table,
    :drop_temp_trigger,
    :drop_temp_view,
    :drop_trigger,
    :drop_view,
    :pragma,
    :transaction,
    :attach,
    :detach,
    :alter_table,
    :reindex,
    :analyze,
    :create_vtable,
    :drop_vtable,
    :savepoint,
    :recursive
  ]

  # opcodes that open a b-tree: P2 its root page, P3 the database (0 main)
  @open_ops ["OpenRead", "OpenWrite", "ReopenIdx"]
  # opcodes of virtual tables and of what the authorizer refuses already
  # (a second line, in case a statement reaches them another way)
  @refused_ops ~w(VBegin VCreate VDestroy VOpen VCheck VInitIn VFilter VColumn VNext VRename VUpdate
                  Destroy CreateBtree ParseSchema SqlExec Vacuum IncrVacuum JournalMode Checkpoint
                  LoadAnalysis DropTable DropIndex DropTrigger Expire AutoCommit Savepoint SetCookie
                  IntegrityCk)
  # OPFLAG_P2ISREG: P2 of an open opcode is a register, not a root page
  @p2_is_reg 0x10

  @doc """
  Runs one SQL statement in the transaction and returns `{:ok, n}`, the
  number of rows it changed (0 for a query), or `{:error,
  %Amqhora.SQLiteError{}}` for an error of SQLite (a broken constraint).

  Every library draws the same line (rule R12). The statement may read the
  ordinary tables of the main database other than the search index
  (`cache_search` and its tables `cache_search_…`), and write only the
  app's own tables, `x_…` and `cache_…` other than those; SQLite writes
  `sqlite_sequence` for an AUTOINCREMENT column of such a table on its own.
  It must not use a view, a table of `temp`, a virtual table (FTS5, or a
  table-valued function such as `pragma_table_info`), a recursive common
  table expression, PRAGMA, ATTACH, DETACH, EXPLAIN, VACUUM, a change of
  the schema, a transaction or a savepoint. It must be exactly one
  statement: no NUL character, no empty statement first (`";INSERT …"`),
  nothing but white space and comments after its semicolon (SQLite's white
  space: a vertical tab is not), and nothing after it is compiled. White
  space before it is SQLite's: a run that starts with a space, `\\t`,
  `\\n`, `\\f` or `\\r` may go on with a vertical tab. Parameters are
  positional only (`?`, `?NNN`), and `values` gives exactly as many as the
  statement takes, each one SQLite can bind (`t:value/0`).

  Anything else raises `ArgumentError` before any of it runs. Either way,
  refused or failed in SQLite, the whole write fails with the error of the
  first statement that failed, even if the callback rescues or ignores it,
  and every further statement raises `ArgumentError` without running.
  """
  @spec execute(t(), String.t(), [value()]) :: {:ok, non_neg_integer()} | {:error, SQLiteError.t()}
  def execute(%__MODULE__{} = tx, sql, values \\ []) do
    state = current!(tx)
    st = state.st
    usable!(state, inspect(sql))
    text = statement!(sql, values)

    state =
      if state.schema == nil do
        put(%{state | schema: schema(st.conn)})
      else
        state
      end

    guarded(st.conn, fn ->
      check_program!(st.conn, text, state.schema)
      run(st, text, values)
    end)
  end

  @doc "`execute/3`, raising the error of SQLite."
  @spec execute!(t(), String.t(), [value()]) :: non_neg_integer()
  def execute!(tx, sql, values \\ []) do
    case execute(tx, sql, values) do
      {:ok, n} -> n
      {:error, e} -> raise e
    end
  end

  @doc """
  `Amqhora.set_keep_copies/3` with its checks, in this transaction and at
  the version's time: `:ok`, `{:error, %Amqhora.Error{}}` for a check that
  fails, or `{:error, %Amqhora.SQLiteError{}}`; an invalid number of copies
  raises `ArgumentError`. Like a statement of `execute/3`, any error of it
  fails the whole write with the first error of the callback, even if the
  callback ignores it, and after an earlier error it is refused.
  """
  @spec set_keep_copies(t(), Amqhora.ID.t(), non_neg_integer() | :all) :: :ok | {:error, Exception.t()}
  def set_keep_copies(%__MODULE__{} = tx, file, copies) do
    state = current!(tx)
    usable!(state, "set_keep_copies")

    try do
      Content.check_keep_copies!(copies)
    rescue
      e in ArgumentError ->
        fail(e)
        reraise e, __STACKTRACE__
    end

    try do
      Content.set_keep_copies!(state.st, file, copies, state.now)
    rescue
      e in [Amqhora.Error, SQLiteError] ->
        fail(e)
        {:error, e}
    end
  end

  # --- the callback ---

  @doc false
  # Runs the callback of a write after the version vid of file is made, in
  # its transaction. A failed statement of the callback (refused or failed
  # in SQLite), a call of the container from the callback, or a transaction
  # SQLite rolled back fails the write with the first such error, whatever
  # the callback returns or raises; otherwise {:error, reason} from the
  # callback throws {:amqhora_write_tx, reason}, which the write turns into
  # its result after the rollback, and an exception it raises is raised
  # again.
  def run!(_st, _now, _file, _vid, nil), do: :ok

  def run!(st, now, file, vid, fun) when is_function(fun, 1) do
    ref = make_ref()
    tx = %__MODULE__{file: file, version: vid, owner: self(), ref: ref}
    put(%{ref: ref, st: st, now: now, schema: nil, failed: nil})

    try do
      result =
        try do
          fun.(tx)
        catch
          kind, reason ->
            case Process.get(@key) do
              %{failed: nil} -> :erlang.raise(kind, reason, __STACKTRACE__)
              %{failed: failed} -> raise failed
            end
        end

      state = Process.get(@key)

      cond do
        state.failed != nil -> raise state.failed
        not in_transaction?(st) -> raise SQLiteError, message: "SQLite rolled back the transaction of the write"
        match?({:error, _}, result) -> throw({@key, elem(result, 1)})
        true -> :ok
      end
    after
      Process.delete(@key)
    end
  end

  def run!(_st, _now, _file, _vid, fun),
    do: raise(ArgumentError, "the transaction callback must be a function of one argument, not #{inspect(fun)}")

  @doc false
  # Runs fun, a write with a callback, and turns the throw of run!/5 into
  # {:callback_error, reason}.
  def catching(fun) do
    fun.()
  catch
    :throw, {@key, reason} -> {:callback_error, reason}
  end

  @doc false
  # A call of a container from its own process: from the callback of a
  # write it is refused (and fails the write); it would wait for itself.
  @spec called_from_own_process!() :: no_return()
  def called_from_own_process! do
    if Process.get(@key) != nil do
      refuse!("the callback of a write called its container, whose process it runs in")
    else
      raise ArgumentError, "a container was called from its own process"
    end
  end

  defp current!(%__MODULE__{owner: owner, ref: ref}) do
    case Process.get(@key) do
      %{ref: ^ref} = state when owner == self() -> state
      _ -> raise ArgumentError, "the transaction of the write is over"
    end
  end

  defp put(state) do
    Process.put(@key, state)
    state
  end

  # Refuses a statement of the callback: raises ArgumentError, which fails
  # the write unless an earlier statement failed it already.
  defp refuse!(message) do
    e = %ArgumentError{message: message}
    fail(e)
    raise e
  end

  # Records e as the error the write fails with, unless an earlier
  # statement or set_keep_copies of the callback failed: from then on every
  # call of the transaction is refused (usable!/2).
  defp fail(e) do
    case Process.get(@key) do
      %{failed: nil} = state -> put(%{state | failed: e})
      _ -> :ok
    end
  end

  # Refuses a statement after one of the callback failed, or after SQLite
  # rolled back the transaction (a statement would then commit on its own).
  defp usable!(state, what) do
    cond do
      state.failed != nil -> refuse!("#{what}: an earlier statement of the callback failed, and with it the write")
      not in_transaction?(state.st) -> refuse!("#{what}: SQLite rolled back the transaction of the write")
      true -> :ok
    end
  end

  defp in_transaction?(st), do: Sqlite3.transaction_status(st.conn) == {:ok, :transaction}

  # --- one statement, read as SQLite's tokenizer reads it ---

  # Checks what can be checked before anything is compiled; returns the
  # text of the statement up to and including its semicolon.
  defp statement!(sql, values) do
    if not is_binary(sql) or not String.valid?(sql), do: refuse!("the statement is not valid UTF-8 text")
    # SQLite would end the text at a NUL and run what comes before it
    if :binary.match(sql, <<0>>) != :nomatch, do: refuse!("#{inspect(sql)}: a NUL character")
    start = skip_leading_gaps(sql)
    # SQLite would skip an empty statement and run the next one
    if byte(sql, start) == ?;, do: refuse!("#{inspect(sql)}: an empty statement first")
    if start == byte_size(sql), do: refuse!("#{inspect(sql)}: no statement")
    # found by SQLite's rules for tokens, so that the rest is never compiled
    scan = scan_statement(sql, start)
    if skip_gaps(sql, scan.end) != byte_size(sql), do: refuse!("#{inspect(sql)}: more than one statement")
    # EXPLAIN lists a program instead of running it; VACUUM, which the
    # authorizer is not asked about, cannot run in a transaction
    word = first_word(sql, start)
    if word in ["explain", "vacuum"], do: refuse!("#{inspect(sql)}: EXPLAIN and VACUUM are not allowed")

    if scan.named != nil,
      do: refuse!("#{inspect(sql)}: the named parameter #{scan.named}; only ? and ?NNN are allowed")

    if not is_list(values), do: refuse!("#{inspect(sql)}: values by name; give them in order")

    if length(values) != scan.count,
      do: refuse!("#{inspect(sql)}: #{length(values)} values for #{scan.count} parameters")

    values
    |> Enum.with_index(1)
    |> Enum.each(fn {v, k} ->
      case unbindable(v) do
        nil -> :ok
        why -> refuse!("#{inspect(sql)}: value #{k} is #{why}")
      end
    end)

    binary_part(sql, 0, scan.end)
  end

  defp byte(sql, at) when at < byte_size(sql), do: :binary.at(sql, at)
  defp byte(_sql, _at), do: nil

  # white space between SQLite's tokens: not a vertical tab
  defguardp space?(c) when c in [?\s, ?\t, ?\n, ?\f, ?\r]

  # a byte of an identifier or keyword: ASCII letter or digit, _, $, or beyond ASCII
  defguardp id_char?(c)
            when is_integer(c) and
                   (c in ?0..?9 or c in ?A..?Z or c in ?a..?z or c == ?_ or c == ?$ or c >= 0x80)

  # the position after the white space and comments from at on; a block
  # comment without its end runs to the end
  defp skip_gaps(sql, at) do
    case {byte(sql, at), byte(sql, at + 1)} do
      {c, _} when space?(c) ->
        skip_gaps(sql, at + 1)

      {?-, ?-} ->
        case :binary.match(sql, "\n", scope: {at + 2, byte_size(sql) - at - 2}) do
          {nl, _} -> skip_gaps(sql, nl + 1)
          :nomatch -> byte_size(sql)
        end

      {?/, ?*} ->
        case :binary.match(sql, "*/", scope: {at + 2, byte_size(sql) - at - 2}) do
          {e, _} -> skip_gaps(sql, e + 2)
          :nomatch -> byte_size(sql)
        end

      _ ->
        at
    end
  end

  # the position after the white space and comments the text starts with: a
  # run of white space starts with a byte of space? and may go on with a
  # vertical tab too
  defp skip_leading_gaps(sql), do: skip_leading_gaps(sql, 0)

  defp skip_leading_gaps(sql, at) do
    at = skip_gaps(sql, at)

    if at > 0 and space?(:binary.at(sql, at - 1)) and byte(sql, at) == ?\v do
      skip_leading_gaps(sql, skip_vt_run(sql, at))
    else
      at
    end
  end

  defp skip_vt_run(sql, at) do
    case byte(sql, at) do
      c when space?(c) or c == ?\v -> skip_vt_run(sql, at + 1)
      _ -> at
    end
  end

  # The length of the variable at `at` ($, @, : or # and a name) as SQLite's
  # tokenizer reads it: the name may hold `::`, and end in a part in
  # parentheses that runs to the next `)` or white space.
  defp variable_length(sql, at), do: variable_length(sql, at, at + 1, 0)

  defp variable_length(sql, at, i, name) do
    case byte(sql, i) do
      c when id_char?(c) ->
        variable_length(sql, at, i + 1, name + 1)

      ?( when name > 0 ->
        j = skip_until_paren(sql, i + 1)
        if byte(sql, j) == ?), do: j + 1 - at, else: j - at

      ?: ->
        if byte(sql, i + 1) == ?:, do: variable_length(sql, at, i + 2, name), else: i - at

      _ ->
        i - at
    end
  end

  defp skip_until_paren(sql, i) do
    case byte(sql, i) do
      nil -> i
      c when space?(c) or c == ?\v or c == ?) -> i
      _ -> skip_until_paren(sql, i + 1)
    end
  end

  # Reads the statement that starts at `at` token by token where a `;` or a
  # variable may hide: strings, quoted names, comments and variables.
  # Returns where it ends (just after its `;`, or the end of the text), the
  # first named variable, the number of parameters SQLite gives it (the
  # largest index of `?` and `?NNN`) and its names (bare and quoted
  # identifiers, lower case), to find views among them. A `;` inside a
  # CREATE TRIGGER ends the statement here, which only refuses what the
  # authorizer refuses anyway.
  defp scan_statement(sql, at), do: scan(sql, at, %{end: byte_size(sql), named: nil, count: 0, names: []}, nil)

  defp scan(sql, at, acc, prev) do
    c = byte(sql, at)
    next = byte(sql, at + 1)

    cond do
      c == nil ->
        acc

      c == ?; ->
        %{acc | end: at + 1}

      (c == ?- and next == ?-) or (c == ?/ and next == ?*) ->
        scan(sql, skip_gaps(sql, at), acc, prev)

      c in [?', ?", ?`, ?[] ->
        # a doubled quote inside reads as two quoted parts in a row; an open
        # quote runs to the end
        close = if c == ?[, do: ?], else: c

        {stop, inner} =
          case :binary.match(sql, <<close>>, scope: {at + 1, byte_size(sql) - at - 1}) do
            {n, _} -> {n + 1, binary_part(sql, at + 1, n - at - 1)}
            :nomatch -> {byte_size(sql), binary_part(sql, at + 1, byte_size(sql) - at - 1)}
          end

        # a string after FROM or JOIN names a table, as SQLite reads it
        acc =
          if c != ?' or prev in ["from", "join"],
            do: %{acc | names: [lower(inner) | acc.names]},
            else: acc

        scan(sql, stop, acc, :quoted)

      c in [?$, ?@, ?:, ?#] ->
        n = variable_length(sql, at)
        acc = if acc.named == nil, do: %{acc | named: binary_part(sql, at, n)}, else: acc
        scan(sql, at + n, acc, :variable)

      c == ?? ->
        i = skip_digits(sql, at + 1)

        count =
          if i == at + 1,
            do: acc.count + 1,
            else: max(acc.count, String.to_integer(binary_part(sql, at + 1, i - at - 1)))

        scan(sql, i, %{acc | count: count}, :variable)

      id_char?(c) ->
        i = skip_word(sql, at)
        word = lower(binary_part(sql, at, i - at))
        scan(sql, i, %{acc | names: [word | acc.names]}, word)

      space?(c) ->
        scan(sql, at + 1, acc, prev)

      true ->
        scan(sql, at + 1, acc, <<c>>)
    end
  end

  defp skip_digits(sql, i) do
    case byte(sql, i) do
      c when c in ?0..?9 -> skip_digits(sql, i + 1)
      _ -> i
    end
  end

  defp skip_word(sql, i) do
    case byte(sql, i) do
      c when id_char?(c) -> skip_word(sql, i + 1)
      _ -> i
    end
  end

  # names compare as SQLite compares them: ASCII letters without case
  defp lower(name), do: for(<<c <- name>>, into: "", do: <<if(c in ?A..?Z, do: c + 32, else: c)>>)

  defp first_word(sql, at), do: lower(binary_part(sql, at, skip_word(sql, at) - at))

  # a value SQLite can bind, or why it cannot
  defp unbindable(v) when is_nil(v) or is_boolean(v) or is_float(v), do: nil

  defp unbindable(v) when is_integer(v),
    do: if(v in -0x8000000000000000..0x7FFFFFFFFFFFFFFF, do: nil, else: "an integer beyond 64 bits")

  defp unbindable(v) when is_binary(v), do: if(String.valid?(v), do: nil, else: "text that is not valid UTF-8")
  defp unbindable({:blob, b}) when is_binary(b), do: nil
  defp unbindable(v), do: "#{inspect(v)}, not a value SQLite can bind"

  # --- compiling and running under the guard ---

  # what the program check needs: root page => {type, name, table}, the
  # ordinary tables, the views by lower-case name, and the text of each
  # trigger by name
  defp schema(conn) do
    rows = DB.all!(conn, "SELECT type, name, tbl_name, rootpage, sql FROM main.sqlite_schema")
    temp = DB.all!(conn, "SELECT type, name, tbl_name, rootpage, sql FROM temp.sqlite_schema")

    %{
      roots:
        for(
          [type, name, table, root, _] <- rows,
          is_integer(root) and root > 0,
          into: %{},
          do: {root, {type, name, table}}
        ),
      tables:
        for(
          [type, name, _, root, sql] <- rows,
          type == "table" and is_integer(root) and root > 0 and not virtual?(sql),
          into: MapSet.new(),
          do: name
        ),
      views: for([type, name, _, _, _] <- rows ++ temp, type == "view", into: MapSet.new(), do: lower(name)),
      triggers:
        for([type, name, _, _, sql] <- temp ++ rows, type == "trigger" and is_binary(sql), into: %{}, do: {name, sql})
    }
  end

  defp virtual?(sql) when is_binary(sql),
    do: String.starts_with?(lower(String.slice(sql, 0, 20)), "create virtual table")

  defp virtual?(_), do: false

  # the guard is on while a statement of the callback is compiled and runs
  # (SQLite may compile it again)
  defp guarded(conn, fun) do
    :ok = Sqlite3.set_authorizer(conn, @denied)

    try do
      fun.()
    after
      :ok = Sqlite3.set_authorizer(conn, [])
    end
  end

  # Compiles the statement under the authorizer as EXPLAIN and checks the
  # tables of its program: a b-tree it opens for reading must be an
  # ordinary table of main (or one of its indexes) other than the search
  # index, or sqlite_schema; one it opens for writing or clears must be an
  # app table x_… or cache_… other than the search index, or, in the main
  # program, sqlite_sequence along with such a table (SQLite keeps the
  # AUTOINCREMENT keys of the statement and its triggers there; a trigger's
  # own write of sqlite_sequence is in its subprogram); no virtual table, no
  # view among the names of the statement or of a trigger it runs (named in
  # the Init of the trigger's subprogram): a view leaves no trace in the
  # program. The operands of OpenRead, OpenWrite, ReopenIdx and Clear have
  # meant the same since SQLite 3.8.
  defp check_program!(conn, text, schema) do
    no_view!(text, scan_statement(text, skip_leading_gaps(text)).names, schema)

    program =
      case Sqlite3.prepare(conn, "EXPLAIN " <> text) do
        {:ok, stmt} ->
          try do
            case Sqlite3.fetch_all(conn, stmt) do
              {:ok, rows} -> rows
              {:error, reason} -> refuse!("#{inspect(text)}: #{reason}")
            end
          after
            Sqlite3.release(conn, stmt)
          end

        {:error, reason} ->
          refuse!("#{inspect(text)}: #{reason}")
      end

    {_part, main_writes, sub_writes, triggers} =
      Enum.reduce(program, {-1, MapSet.new(), MapSet.new(), []}, fn [addr, op, p1, p2, p3, p4, p5 | _],
                                                                    {part, main_writes, sub_writes, triggers} ->
        # the subprograms of triggers follow the main program, each from address 0
        part = if addr == 0, do: part + 1, else: part
        writes = if part == 0, do: main_writes, else: sub_writes

        writes =
          cond do
            op in @refused_ops ->
              refuse!("#{inspect(text)}: a virtual table or a change SQLite does not allow here (#{op})")

            op in @open_ops ->
              if p3 != 0, do: refuse!("#{inspect(text)}: a table outside the main database")
              if Bitwise.band(p5 || 0, @p2_is_reg) != 0, do: refuse!("#{inspect(text)}: a table it cannot name")
              table = table_of!(text, schema, p2)
              if op != "OpenWrite", do: readable!(text, schema, table)
              if op == "OpenWrite", do: MapSet.put(writes, table), else: writes

            op == "Clear" ->
              if p2 != 0, do: refuse!("#{inspect(text)}: a table outside the main database")
              MapSet.put(writes, table_of!(text, schema, p1))

            true ->
              writes
          end

        triggers =
          if op == "Init" and is_binary(p4) and String.starts_with?(p4, "-- TRIGGER "),
            do: [binary_part(p4, 11, byte_size(p4) - 11) | triggers],
            else: triggers

        if part == 0, do: {part, writes, sub_writes, triggers}, else: {part, main_writes, writes, triggers}
      end)

    for trigger <- triggers, sql = Map.get(schema.triggers, trigger), do: no_view!(text, all_names(sql, 0, []), schema)

    app_writes = Enum.filter(main_writes, &writable?(schema, &1))

    Enum.each(main_writes, fn table ->
      cond do
        table in app_writes -> :ok
        table == "sqlite_sequence" and app_writes != [] -> :ok
        true -> refuse!("#{inspect(text)}: writes #{table}; only the app's tables x_… and cache_… may be written")
      end
    end)

    Enum.each(sub_writes, fn table ->
      if not writable?(schema, table),
        do: refuse!("#{inspect(text)}: a trigger writes #{table}; only the app's tables x_… and cache_… may be written")
    end)
  end

  defp no_view!(text, names, schema) do
    case Enum.find(names, &MapSet.member?(schema.views, &1)) do
      nil -> :ok
      view -> refuse!("#{inspect(text)}: the view #{view}")
    end
  end

  # the names of every statement of sql (a trigger's text holds several)
  defp all_names(sql, at, names) do
    scan = scan_statement(sql, at)
    names = scan.names ++ names
    if scan.end < byte_size(sql), do: all_names(sql, scan.end, names), else: names
  end

  defp table_of!(text, schema, root) do
    case root do
      1 -> "sqlite_schema"
      _ -> with {_type, _name, table} <- Map.get(schema.roots, root, :unknown), do: table
    end
    |> case do
      :unknown -> refuse!("#{inspect(text)}: a table that is not in the schema")
      table -> table
    end
  end

  defp search_table?(table), do: table == "cache_search" or String.starts_with?(table, "cache_search_")

  defp readable!(text, schema, table) do
    if table != "sqlite_schema" and (not MapSet.member?(schema.tables, table) or search_table?(table)),
      do: refuse!("#{inspect(text)}: reads #{table}, which the callback may not read")
  end

  defp writable?(schema, table) do
    MapSet.member?(schema.tables, table) and not search_table?(table) and
      (String.starts_with?(table, "x_") or String.starts_with?(table, "cache_"))
  end

  # binds, runs and counts the rows the statement changed; total_changes()
  # tells a statement that wrote nothing from one that did (changes() keeps
  # the count of an earlier one)
  defp run(st, text, values) do
    conn = st.conn

    stmt =
      case Sqlite3.prepare(conn, text) do
        {:ok, stmt} -> stmt
        {:error, reason} -> refuse!("#{inspect(text)}: #{reason}")
      end

    try do
      count = Sqlite3.bind_parameter_count(stmt)
      if count != length(values), do: refuse!("#{inspect(text)}: #{length(values)} values for #{count} parameters")
      bind!(stmt, values)
      before = total_changes(conn)

      case step_all(conn, stmt) do
        :ok ->
          if total_changes(conn) == before do
            {:ok, 0}
          else
            {:ok, n} = Sqlite3.changes(conn)
            {:ok, n}
          end

        {:error, reason} ->
          e = %SQLiteError{message: to_string(reason), statement: text}
          fail(e)
          {:error, e}
      end
    after
      Sqlite3.release(conn, stmt)
    end
  end

  defp total_changes(conn) do
    {:ok, stmt} = Sqlite3.prepare(conn, "SELECT total_changes()")

    try do
      {:row, [n]} = Sqlite3.step(conn, stmt)
      n
    after
      Sqlite3.release(conn, stmt)
    end
  end

  defp step_all(conn, stmt) do
    case Sqlite3.step(conn, stmt) do
      {:row, _} -> step_all(conn, stmt)
      :done -> :ok
      :busy -> {:error, "database is locked"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp bind!(stmt, values) do
    values
    |> Enum.with_index(1)
    |> Enum.each(fn {v, i} ->
      case v do
        nil -> Sqlite3.bind_null(stmt, i)
        true -> Sqlite3.bind_integer(stmt, i, 1)
        false -> Sqlite3.bind_integer(stmt, i, 0)
        n when is_integer(n) -> Sqlite3.bind_integer(stmt, i, n)
        f when is_float(f) -> Sqlite3.bind_float(stmt, i, f)
        b when is_binary(b) -> Sqlite3.bind_text(stmt, i, b)
        {:blob, b} -> Sqlite3.bind_blob(stmt, i, b)
      end
    end)
  end
end

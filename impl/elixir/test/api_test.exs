defmodule Amqhora.APITest do
  # The parts of the API beyond the operations of the format: ! functions,
  # read transactions, the state of a container, constants and options.
  use ExUnit.Case, async: true

  alias Amqhora.{Encryption, ID, Properties, Testing, Trash}

  @root ID.root()

  defp tmp_path(name) do
    path = Path.join(System.tmp_dir!(), "amqhora-api-#{System.unique_integer([:positive])}-#{name}")
    on_exit(fn -> for p <- [path, path <> "-wal", path <> "-shm"], do: File.rm(p) end)
    path
  end

  test "! functions return the value and raise the error" do
    c = Amqhora.create!(":memory:")
    f = Amqhora.create_file!(c, @root, "a.txt", content: "one")
    assert Amqhora.read!(c, f) == "one"
    assert %Amqhora.Node{name: "a.txt"} = Amqhora.node!(c, f)
    assert Amqhora.rename!(c, f, "b.txt") == :ok

    assert %Amqhora.Error{code: :name_taken} =
             assert_raise(Amqhora.Error, fn -> Amqhora.create_folder!(c, @root, "b.txt") end)

    assert Trash.delete!(c, f) == :ok
    assert Trash.restore!(c, f) == :ok
    assert Properties.set!(c, "title", "T") == :ok
    assert Properties.get!(c, "title") == "T"
    assert %Amqhora.Info{} = Amqhora.info!(c)
    assert is_binary(Encryption.add_password!(c, "pw"))
    assert_raise ArgumentError, fn -> Amqhora.write!(c, f, "x", nope: 1) end

    e =
      assert_raise Amqhora.CallbackError, fn -> Amqhora.write!(c, f, "two", transaction: fn _ -> {:error, :no} end) end

    assert e.reason == :no
    assert Amqhora.read!(c, f) == "one"
    assert [_] = Amqhora.versions!(c, f)
    assert Amqhora.stream!(c, f) |> Enum.join() == "one"
    assert %{"nodes" => [_, _]} = Testing.dump!(c)
    assert Amqhora.close!(c) == :ok
    assert_raise Amqhora.ClosedError, fn -> Amqhora.read!(c, f) end
  end

  test "the state of a container" do
    path = tmp_path("state.amqhora")
    c = Amqhora.create!(path)
    refute Amqhora.read_only?(c)
    refute Amqhora.closed?(c)
    :ok = Amqhora.close(c)
    assert Amqhora.closed?(c)
    c = Amqhora.open!(path, read_only: true)
    assert Amqhora.read_only?(c)
    :ok = Amqhora.close(c)
    assert Amqhora.read_only?(c)
    assert Amqhora.closed?(c)
    # a container closes with the process that opened it
    me = self()

    spawn(fn ->
      send(me, {:opened, Amqhora.open!(path)})
    end)

    assert_receive {:opened, d}
    assert Enum.any?(1..100, fn _ -> Amqhora.closed?(d) or (Process.sleep(5) && false) end)
  end

  test "constants" do
    assert Amqhora.application_id() == 0x414D5131
    assert Amqhora.schema_version() == 1
    assert Amqhora.format_version() == "1.0"
    assert is_binary(Amqhora.package_version())
    assert Amqhora.default_chunk_size() == 4 * 1024 * 1024
    assert Amqhora.max_chunk_size() == 64 * 1024 * 1024
    assert Amqhora.default_keep_copies() == 3
    assert {Encryption.default_argon2_memory_kib(), Encryption.default_argon2_passes()} == {65_536, 3}
    assert Encryption.key_size() == 32
    assert Encryption.max_password_bytes() == 1024
    assert Keyword.values(Properties.well_known_keys()) == ~w(title description purpose tags language source license)
    assert ID.root?(@root)
    refute ID.root?(ID.parse!("01000000000000000000000000000000"))
  end

  test "unknown options are refused" do
    c = Amqhora.create!(":memory:")
    f = Amqhora.create_file!(c, @root, "a", content: "x")
    v = Amqhora.node!(c, f).head
    assert_raise ArgumentError, fn -> Amqhora.create(":memory:", read_only: true) end
    assert_raise ArgumentError, fn -> Amqhora.open("x", chunk_size: 4) end
    assert_raise ArgumentError, fn -> Amqhora.create_folder(c, @root, "b", content: "x") end
    assert_raise ArgumentError, fn -> Amqhora.create_file(c, @root, "b", media: "text/plain") end
    assert_raise ArgumentError, fn -> Amqhora.write(c, f, "y", comments: "x") end
    assert_raise ArgumentError, fn -> Amqhora.revert(c, f, v, media: "x") end
    assert_raise ArgumentError, fn -> Amqhora.revert(c, f, v, media_type: "text/plain") end
    assert_raise ArgumentError, fn -> Amqhora.read_range(c, f, stop: 1) end
    assert_raise ArgumentError, fn -> Amqhora.stream(c, f, from: 1) end
    assert_raise ArgumentError, fn -> Amqhora.open_app_connection(c, read_only: true) end
    assert_raise ArgumentError, fn -> Amqhora.Maintenance.check(c, contents: true) end
    assert_raise ArgumentError, fn -> Amqhora.Maintenance.repair(c, contents: true) end
    assert_raise ArgumentError, fn -> Amqhora.Maintenance.clean_copy(c, "x", histories: true) end
    assert_raise ArgumentError, fn -> Amqhora.Exchange.import_from(c, "x", :zip, @root, seal: true) end
    assert [_] = Amqhora.versions!(c, f)
  end

  test "a version in the trash" do
    c = Amqhora.create!(":memory:")
    f = Amqhora.create_file!(c, @root, "a", content: "1")
    v1 = Amqhora.node!(c, f).head
    _ = Amqhora.write!(c, f, "2")
    refute Amqhora.Version.deleted?(Amqhora.version!(c, v1))
    :ok = Trash.delete_version!(c, f, v1)
    assert Amqhora.Version.deleted?(Amqhora.version!(c, v1))
  end

  test "a UUIDv7 source with the clock of a test" do
    ids = Testing.uuid_v7_source(fn -> 1_700_000_000_000 end)
    {:ok, c} = Testing.create(":memory:", ids: ids, clock: fn -> 1_700_000_000_000 end)
    a = Amqhora.create_folder!(c, @root, "a")
    b = Amqhora.create_folder!(c, @root, "b")
    assert <<1_700_000_000_000::48, 7::4, _::12, 2::2, _::62>> = a
    assert a < b
  end

  test "a read transaction sees one state" do
    path = tmp_path("read.amqhora")
    c = Amqhora.create!(path)
    f = Amqhora.create_file!(c, @root, "a", content: "one")
    {:ok, db} = Amqhora.open_app_connection(c, wal: true)

    {:ok, {before, inside, nested}} =
      Amqhora.read_transaction(c, fn ->
        before = Amqhora.read!(c, f)
        # another connection writes meanwhile
        :ok = Exqlite.Sqlite3.execute(db, "INSERT INTO container_properties (key, value) VALUES ('k', 'v')")
        inside = Properties.get!(c, "k")
        {:ok, nested} = Amqhora.read_transaction(c, fn -> Properties.get!(c, "k") end)
        {before, inside, nested}
      end)

    assert {before, inside, nested} == {"one", nil, nil}
    assert Properties.get!(c, "k") == "v"
    :ok = Exqlite.Sqlite3.close(db)
    :ok = Amqhora.close(c)
  end

  test "a read transaction refuses writes and lets other processes wait" do
    c = Amqhora.create!(":memory:")
    f = Amqhora.create_file!(c, @root, "a", content: "one")
    me = self()

    {:ok, :done} =
      Amqhora.read_transaction(c, fn ->
        assert_raise ArgumentError, fn -> Amqhora.write(c, f, "two") end
        assert_raise ArgumentError, fn -> Amqhora.write(c, f, {:stream, ["two"]}) end
        assert_raise ArgumentError, fn -> Amqhora.create_folder(c, @root, "b") end
        assert_raise ArgumentError, fn -> Amqhora.close(c) end
        # a call of another process waits until the transaction ends
        spawn(fn -> send(me, {:written, Amqhora.write(c, f, "three")}) end)
        refute_receive {:written, _}, 50
        assert Amqhora.stream!(c, f) |> Enum.join() == "one"
        :done
      end)

    assert_receive {:written, {:ok, _}}
    assert Amqhora.read!(c, f) == "three"
    # an error of the format in the function is the transaction's result
    assert {:error, %Amqhora.Error{code: :not_found}} =
             Amqhora.read_transaction(c, fn -> Amqhora.node!(c, ID.parse!("01000000000000000000000000000000")) end)

    assert_raise RuntimeError, fn -> Amqhora.read_transaction(c, fn -> raise "boom" end) end
    # the container still works
    assert Amqhora.read!(c, f) == "three"
    assert Amqhora.write!(c, f, "four")
  end

  # the ! functions are generated (Amqhora.Bang); compile modules that use
  # it, so that the generator's rules run under test
  test "! functions are generated for every public function of a result" do
    [{mod, _}] =
      Code.compile_string("""
      defmodule Amqhora.ApiTest.Generated do
        use Amqhora.Bang, except: [:constant]
        def ok(x), do: {:ok, x}
        def done, do: :ok
        def failed, do: {:error, %ArgumentError{message: "no"}}
        def reason, do: {:error, :why}
        def constant, do: 5
        def yes?, do: true
        def __hidden__, do: :ok
        defp private, do: :ok
        def calls_private, do: private()
      end
      """)

    assert mod.ok!(3) == 3
    assert mod.done!() == :ok
    assert_raise ArgumentError, "no", fn -> mod.failed!() end
    assert_raise Amqhora.CallbackError, ~r/returned \{:error, :why\}/, fn -> mod.reason!() end
    for f <- [:constant!, :"yes?!", :__hidden__!, :private!], do: refute(function_exported?(mod, f, 0))

    assert_raise CompileError, ~r/Amqhora.ApiTest.Twice.ok!\/1 is defined already/, fn ->
      Code.compile_string("""
      defmodule Amqhora.ApiTest.Twice do
        use Amqhora.Bang
        def ok(x), do: {:ok, x}
        def ok!(x), do: x
      end
      """)
    end
  end

  test "IDs parse from both forms and nothing else" do
    id = ID.parse!("0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b")
    assert ID.parse("0192A3B4C5D67E8F9A0B1C2D3E4F5A6B") == {:ok, id}
    assert ID.to_string(id) == "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b"

    for bad <- ["0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6x", "0192a3b4c5d6", "", "0192a3b4+c5d6+7e8f+9a0b+1c2d3e4f5a6b"] do
      assert ID.parse(bad) == :error
      assert_raise ArgumentError, ~r/not a UUID/, fn -> ID.parse!(bad) end
    end
  end

  test "errors name their code" do
    assert Exception.message(Amqhora.Error.new(:name_taken, "")) == "amqhora: NAME_TAKEN"
    assert Exception.message(%Amqhora.Error{code: :locked}) == "amqhora: LOCKED"

    assert Exception.message(Amqhora.Error.new(:locked, "the container is locked")) ==
             "amqhora: LOCKED: the container is locked"

    for code <- Amqhora.Error.codes(), do: assert(Amqhora.Error.from_string(Amqhora.Error.code_string(code)) == code)
    assert Amqhora.Error.from_string("NOPE") == nil

    assert_raise Amqhora.Error, "amqhora: LOCKED: no key", fn ->
      raise Amqhora.Error, code: :locked, message: "no key"
    end
  end

  test "limits and valid values" do
    alias Amqhora.Validation
    assert Validation.max_property_key_bytes() == 255
    assert Validation.max_property_value_bytes() == 65_536
    assert Validation.valid_name?("a") and not Validation.valid_name?(nil) and not Validation.valid_name?(5)
    # through Enum: the type checker knows that nil always passes
    assert Enum.all?([nil, "a"], &Validation.valid_text?(&1, 1))
    refute Validation.valid_text?("ab", 1) or Validation.valid_text?(<<0xFF>>, 9) or Validation.valid_text?(5, 9)
    refute Validation.valid_media_type?(nil)
  end

  test "node kinds" do
    c = Amqhora.create!(":memory:")
    d = Amqhora.create_folder!(c, ID.root(), "d")
    f = Amqhora.create_file!(c, d, "f")
    assert Amqhora.Node.folder?(Amqhora.node!(c, d)) and not Amqhora.Node.folder?(Amqhora.node!(c, f))
    assert Amqhora.Node.file?(Amqhora.node!(c, f)) and not Amqhora.Node.folder?(Amqhora.root!(c))
  end
end

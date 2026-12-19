defmodule Amqhora.EctoTest.Notes do
  use Ecto.Migration
  import Amqhora.Ecto.Migration

  def change do
    create table(:x_test_notes, primary_key: false) do
      add :id, :binary, primary_key: true
      add :node_id, references(:nodes, type: :binary, on_delete: :delete_all), null: false
      add :text, :text
      add :ref, :uuid
      add :at, :integer
      timestamps(type: :integer)
    end

    create index(:x_test_notes, [:node_id])
    create table(:x_test_counts), do: add(:n, :integer)
    register_table(:x_test_notes, "Notes on files: one row per note", owner: "Amqhora tests")
    register_table(:x_test_counts, "Counters of the tests")
    register_table(:x_ecto_schema_migrations, "Ecto's migrations of the tests")
  end
end

defmodule Amqhora.EctoTest.Note do
  use Amqhora.Ecto.Schema

  schema "x_test_notes" do
    belongs_to :node, Amqhora.Ecto.Node
    field :text, :string
    field :ref, Ecto.UUID
    field :at, Amqhora.Ecto.UnixMillis
    timestamps()
  end
end

defmodule Amqhora.EctoTest do
  # Ecto on a container's file: the overrides of Amqhora.Ecto.repo_config/2,
  # a migration that adds and registers app tables, and the schemas of the
  # core tables.
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Amqhora.EctoTest.{Note, Notes}
  alias Amqhora.TestRepo, as: Repo
  alias Amqhora.{ID, Maintenance}

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-ecto-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, path: Path.join(dir, "c.amqhora")}
  end

  defp start_repo(path, opts \\ []) do
    {:ok, pid} = Repo.start_link([name: nil, database: path, pool_size: 2, log: false] ++ opts)
    Repo.put_dynamic_repo(pid)
    pid
  end

  # exqlite closes a connection with sqlite3_close_v2: the file stays open
  # until the statements of the queries this process ran are garbage
  defp stop_repo(pid) do
    Supervisor.stop(pid)
    :erlang.garbage_collect()
  end

  defp migrate(pid), do: Ecto.Migrator.run(Repo, [{1, Notes}], :up, all: true, dynamic_repo: pid, log: false)

  defp value(sql, params \\ []), do: hd(hd(Repo.query!(sql, params).rows))

  test "a migration adds and registers tables, and the container still opens", %{path: path} do
    {:ok, c} = Amqhora.create(path)
    repo = start_repo(path)
    assert [1] = migrate(repo)

    # Ecto's table of migrations carries the prefix of R12
    tables = Repo.query!("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name").rows |> List.flatten()
    assert "x_ecto_schema_migrations" in tables and "x_test_notes" in tables
    refute "schema_migrations" in tables

    assert {:ok, []} = Maintenance.check(c)
    {:ok, extensions} = Amqhora.Extensions.all(c)

    assert Enum.map(extensions, & &1.name) ==
             ["x_ecto_schema_migrations", "x_test_counts", "x_test_notes"]

    # app rows that belong to a file: IDs are the library's 16-byte IDs
    {:ok, f} = Amqhora.create_file(c, @root, "a", content: "x")
    now = ~U[2026-12-18 10:00:00.123Z]
    note = Repo.insert!(%Note{node_id: f, text: "first", ref: Ecto.UUID.generate(), at: now})
    assert byte_size(note.id) == 16
    assert value("SELECT typeof(id) || typeof(node_id) || typeof(inserted_at) FROM x_test_notes") == "blobblobinteger"
    # ecto_sqlite3 binds Ecto.UUID (and :binary_id) as TEXT, also with uuid_type :binary
    assert value("SELECT typeof(ref) FROM x_test_notes") == "text"
    assert value("SELECT type FROM pragma_table_info('x_test_notes') WHERE name = 'ref'") == "BLOB"
    assert value("SELECT at FROM x_test_notes") == DateTime.to_unix(now, :millisecond)
    assert %Note{text: "first", at: ^now} = Repo.get!(Note, note.id)

    # a foreign key to nodes(id) holds: no note for a node that is not there
    assert_raise Ecto.ConstraintError, ~r/foreign_key/, fn ->
      Repo.insert!(%Note{node_id: <<0xFF::128>>, text: "none"})
    end

    # joined with the core tables
    query =
      from(n in Note,
        join: node in assoc(n, :node),
        join: v in Amqhora.Ecto.Version,
        on: v.id == node.head_version_id,
        select: {node.name, v.media_type, node.created_at, n.text}
      )

    assert [{"a", "application/octet-stream", %DateTime{}, "first"}] = Repo.all(query)
    assert %Amqhora.Ecto.Node{type: "root", name: "", parent_id: nil} = Repo.get!(Amqhora.Ecto.Node, @root)

    assert [%Amqhora.Ecto.ExtensionTable{owner: "Amqhora tests"}] =
             Repo.all(from(e in Amqhora.Ecto.ExtensionTable, where: e.name == "x_test_notes"))

    {:ok, %{created_at: created}} = Amqhora.node(c, f)
    assert DateTime.to_unix(Repo.get!(Amqhora.Ecto.Node, f).created_at, :millisecond) == created

    # the note goes with its file
    :ok = Amqhora.Trash.delete(c, f)
    :ok = Amqhora.Trash.purge(c, f)
    assert Repo.aggregate(Note, :count) == 0

    stop_repo(repo)
    :ok = Amqhora.close(c)
    {:ok, c} = Amqhora.open(path)
    # the purged file's content waits for the next collection of unused blobs
    assert {:ok, [%Amqhora.Problem{kind: :orphaned_blob}]} = Maintenance.check(c)
    :ok = Amqhora.close(c)

    # rolled back, the migration removes its tables and their entries
    repo = start_repo(path)
    assert [1] = Ecto.Migrator.run(Repo, [{1, Notes}], :down, all: true, dynamic_repo: repo, log: false)
    assert value("SELECT count(*) FROM extension_tables WHERE name LIKE 'x_test%'") == 0
    stop_repo(repo)
    {:ok, c} = Amqhora.open(path)
    :ok = Amqhora.close(c)
  end

  test "Ecto's defaults that would break a container are overridden", %{path: path} do
    {:ok, c} = Amqhora.create(path)
    :ok = Amqhora.close(c)
    repo = start_repo(path)
    assert value("PRAGMA journal_mode") == "delete"
    assert value("PRAGMA foreign_keys") == 1
    assert value("PRAGMA trusted_schema") == 0
    assert Repo.config()[:busy_timeout] == 5000
    # exqlite sets auto_vacuum on every connection; a VACUUM would make NONE permanent
    Repo.query!("VACUUM")
    assert value("PRAGMA auto_vacuum") == 2
    assert Application.fetch_env!(:ecto_sqlite3, :binary_id_type) == :binary
    assert Application.fetch_env!(:ecto_sqlite3, :uuid_type) == :binary
    assert Repo.config()[:migration_source] == "x_ecto_schema_migrations"
    stop_repo(repo)
    {:ok, c} = Amqhora.open(path)
    :ok = Amqhora.close(c)
    refute File.exists?(path <> "-wal")

    for {opts, message} <- [
          {[journal_mode: :wal], ~r/journal_mode/},
          {[foreign_keys: :off], ~r/foreign keys/},
          {[auto_vacuum: :none], ~r/auto_vacuum/},
          {[migration_source: "schema_migrations"], ~r/migration_source/},
          {[mode: [:readwrite, :create]], ~r/mode/},
          {[read_only: true, wal: true], ~r/read-only/},
          {[database: ":memory:"], ~r/memory/},
          {[database: nil], ~r/database/}
        ] do
      assert_raise ArgumentError, message, fn ->
        Amqhora.Ecto.repo_config(:supervisor, Keyword.merge([database: path], opts))
      end
    end

    assert Amqhora.Ecto.repo_config(:supervisor, database: path, migration_source: "x_app_migrations")[
             :migration_source
           ] == "x_app_migrations"
  end

  test "a read-only repo, and one in WAL mode", %{path: path} do
    {:ok, c} = Amqhora.create(path)
    {:ok, _} = Amqhora.create_folder(c, @root, "Docs")
    repo = start_repo(path, wal: true)
    assert value("PRAGMA journal_mode") == "wal"
    assert value("SELECT count(*) FROM nodes") == 2
    # the container's close leaves the file in WAL mode while the repo is there
    :ok = Amqhora.close(c)
    assert value("PRAGMA journal_mode") == "wal"
    stop_repo(repo)
    {:ok, c} = Amqhora.open(path)
    :ok = Amqhora.close(c)
    refute File.exists?(path <> "-wal")

    repo = start_repo(path, read_only: true)
    assert value("SELECT count(*) FROM nodes") == 2
    assert value("PRAGMA query_only") == 1
    assert_raise Exqlite.Error, fn -> Repo.query!("CREATE TABLE x_t (a)") end
    stop_repo(repo)
  end

  test "the types of IDs and times take only what a container stores" do
    alias Amqhora.Ecto.{ID, UnixMillis}
    assert Amqhora.Ecto.migration_source() == "x_ecto_schema_migrations"
    id = :binary.copy(<<1>>, 16)
    assert ID.cast(id) == {:ok, id}
    assert ID.cast(Amqhora.ID.to_string(id)) == {:ok, id}
    assert ID.cast("not an ID") == :error and ID.cast(5) == :error
    assert ID.dump(id) == {:ok, id} and ID.dump("short") == :error
    assert ID.load(id) == {:ok, id} and ID.load(nil) == :error

    berlin = DateTime.new!(~D[2026-12-19], ~T[13:00:00.123456], "Etc/UTC")
    assert UnixMillis.cast(berlin) == {:ok, DateTime.truncate(berlin, :millisecond)}
    assert UnixMillis.cast(1_000) == {:ok, ~U[1970-01-01 00:00:01.000Z]}
    assert UnixMillis.cast("1000") == :error
    assert UnixMillis.dump(~U[1970-01-01 00:00:01.000Z]) == {:ok, 1_000}
    assert UnixMillis.dump(1_000) == :error
    # beyond the year 9999
    assert UnixMillis.load(300_000_000_000_000) == :error
    assert UnixMillis.load("x") == :error
  end

  test "a table is registered only with a valid name, purpose and owner" do
    import Amqhora.Ecto.Migration
    assert_raise ArgumentError, ~r/is not x_/, fn -> register_table(:notes, "Notes") end
    assert_raise ArgumentError, ~r/a purpose/, fn -> register_table(:x_notes, "") end
    assert_raise ArgumentError, ~r/an owner/, fn -> register_table(:x_notes, "Notes", owner: "") end
  end

  test "the core tables read through their schemas", %{path: path} do
    {:ok, c} = Amqhora.create(path)
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    :ok = Amqhora.NodeProperties.set(c, f, "k", "v")
    :ok = Amqhora.Properties.set(c, "title", "T")
    :ok = Amqhora.close(c)
    repo = start_repo(path, read_only: true)
    assert [%{node_id: ^f, key: "k", value: "v"}] = Repo.all(Amqhora.Ecto.NodeProperty)
    assert %{value: "T"} = Repo.get(Amqhora.Ecto.ContainerProperty, "title")
    stop_repo(repo)
  end
end

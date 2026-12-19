if Code.ensure_loaded?(Ecto.Adapters.SQLite3) do
  defmodule Amqhora.Ecto do
    @moduledoc """
    Ecto on a container's file, with `ecto_sqlite3`: the app's own tables
    `x_…` through a repo, migrations and schemas, next to a container the
    library has open (SPECIFICATION 5, "Writing app tables through your own
    connection"). `ecto_sqlite3` runs on exqlite, as this library does, so
    both use one copy of SQLite in the process, which the format requires.

        defmodule MyApp.Repo do
          use Amqhora.Ecto.Repo, otp_app: :my_app
        end

        {:ok, c} = Amqhora.create("notes.amqhora")
        {:ok, _} = MyApp.Repo.start_link(database: "notes.amqhora")

    `Amqhora.Ecto.Repo` passes the repo's configuration through
    `repo_config/2`, which overrides what Ecto and `ecto_sqlite3` would
    otherwise do to a container:

      * `journal_mode: :delete`, not `ecto_sqlite3`'s `:wal`: a closed
        container is one file (R6). Option `wal: true` switches to WAL and
        reads on every new connection, so that the container's `close`
        does not switch the file back under the pool; stop the repo before
        the last `Amqhora.close/1` then.
      * `foreign_keys: :on` (R3), `auto_vacuum: :incremental` (exqlite sets
        `NONE` on every connection by default, which the next `VACUUM` would
        make permanent; R5) and `trusted_schema` off (R4), whatever
        `custom_pragmas` say; another value of `foreign_keys` or
        `auto_vacuum`, or any `journal_mode` or `mode`, is an
        `ArgumentError`. The busy timeout is 5 s unless
        `busy_timeout:` sets another.
      * `migration_source: "x_ecto_schema_migrations"`: Ecto's own table
        `schema_migrations` lacks the prefix of R12 and would make the next
        `Amqhora.open/2` fail. A name of your own must be one for an
        extension table (`Amqhora.Extensions.valid_name?/1`).
      * IDs as 16-byte BLOBs: `ecto_sqlite3` stores `:binary_id` and
        `Ecto.UUID` as text by default (application environment
        `:ecto_sqlite3`, `:binary_id_type` and `:uuid_type`), which never
        equals a container's IDs, so a foreign key to `nodes(id)` would fail.
        `repo_config/2` sets both to `:binary` when they are not set, and
        raises if they are set to anything else.
      * `load_extensions` starts with the library's own extension, which
        every connection of the library loads: `SQLITE_DBCONFIG_DEFENSIVE`
        and `sqlite3_limit` (R10), double-quoted string literals as in
        SQLite's default build.
      * The file must exist (`mode: :readwrite`, not `:create`: a container
        is made by `Amqhora.create/2`), and is not in memory. Option
        `read_only: true` opens it read-only, with `query_only` on.

    The schemas `Amqhora.Ecto.Node`, `Amqhora.Ecto.Version`,
    `Amqhora.Ecto.NodeProperty`, `Amqhora.Ecto.ContainerProperty` and
    `Amqhora.Ecto.ExtensionTable` read the core tables, for queries that
    join them to the app's; IDs are `Amqhora.Ecto.ID` (the library's 16-byte
    IDs) and times `Amqhora.Ecto.UnixMillis`. They are for reading: the
    library writes the core tables, and a write through Ecto skips its
    checks (only the schema's triggers and CHECK constraints guard them).
    `Amqhora.Ecto.Migration` registers the app's tables in
    `extension_tables` from a migration.
    """

    @migration_source "x_ecto_schema_migrations"
    @busy_timeout 5000

    @doc "The default name of the table of Ecto's migrations in a container."
    def migration_source, do: @migration_source

    @doc """
    The configuration of a repo on a container's file: `config` with the
    overrides listed in the module's documentation. `context` is the first
    argument of `c:Ecto.Repo.init/2`: in `:supervisor`, `:database` is
    required.
    """
    @spec repo_config(:supervisor | :runtime, keyword()) :: keyword()
    def repo_config(context, config) do
      binary_ids!()
      wal = Keyword.get(config, :wal, false)
      read_only = Keyword.get(config, :read_only, false)
      database = Keyword.get(config, :database)

      cond do
        context == :supervisor and not (is_binary(database) and database != "") ->
          raise ArgumentError, "a repo on a container needs the path of its file as :database"

        database in [":memory:", :memory] or (is_binary(database) and String.starts_with?(database, "file::memory:")) ->
          raise ArgumentError, "a container in memory has no file to connect to"

        wal and read_only ->
          raise ArgumentError, "a read-only container cannot put its file in WAL mode"

        true ->
          :ok
      end

      fixed!(config, :journal_mode, nil, "use wal: true for WAL; a closed container is in journal mode DELETE (R6)")
      fixed!(config, :foreign_keys, :on, "a container needs foreign keys on (R3)")
      fixed!(config, :auto_vacuum, :incremental, "a container's auto_vacuum is INCREMENTAL (R5)")
      fixed!(config, :mode, nil, "use read_only: true; a container must exist")

      source = Keyword.get(config, :migration_source, @migration_source)

      unless Amqhora.Extensions.valid_name?(source) do
        raise ArgumentError,
              "migration_source #{inspect(source)} is not a name for an extension table (x_… or cache_…, R12)"
      end

      busy_timeout = Keyword.get(config, :busy_timeout, @busy_timeout)

      # exqlite installs its busy handler after it sets the journal mode;
      # SQLite's own waits until then, so that the connections of a pool
      # switching to WAL at once wait for each other
      pragmas =
        [busy_timeout: busy_timeout] ++
          Keyword.get(config, :custom_pragmas, []) ++
          [trusted_schema: 0] ++ if(read_only, do: [query_only: 1], else: [])

      config
      |> Keyword.drop([:wal, :read_only])
      |> Keyword.merge(
        journal_mode: if(wal, do: :wal, else: :delete),
        foreign_keys: :on,
        # setting INCREMENTAL writes the header; a read-only connection cannot,
        # and changes nothing a VACUUM could make permanent
        auto_vacuum: if(read_only, do: :none, else: :incremental),
        mode: if(read_only, do: :readonly, else: :readwrite),
        migration_source: source,
        custom_pragmas: pragmas,
        load_extensions: Enum.uniq([Amqhora.DB.extension() | Keyword.get(config, :load_extensions, [])])
      )
      |> Keyword.put(:busy_timeout, busy_timeout)
      |> then(&if wal, do: Keyword.put(&1, :after_connect, {__MODULE__, :read_after_connect, []}), else: &1)
    end

    @doc false
    # with wal: a read opens the WAL and takes the lock that tells a closing
    # connection this one is there (R6)
    def read_after_connect(conn) do
      Exqlite.query!(conn, "SELECT count(*) FROM meta", [])
      :ok
    end

    defp fixed!(config, key, allowed, why) do
      case Keyword.fetch(config, key) do
        {:ok, value} when value != allowed -> raise ArgumentError, "#{key}: #{inspect(value)}: #{why}"
        _ -> :ok
      end
    end

    defp binary_ids! do
      for key <- [:binary_id_type, :uuid_type] do
        case Application.fetch_env(:ecto_sqlite3, key) do
          :error ->
            Application.put_env(:ecto_sqlite3, key, :binary)

          {:ok, :binary} ->
            :ok

          {:ok, other} ->
            raise ArgumentError,
                  "config :ecto_sqlite3, #{key}: #{inspect(other)}: a container's IDs are 16-byte BLOBs; " <>
                    "set it to :binary"
        end
      end

      :ok
    end
  end

  defmodule Amqhora.Ecto.Repo do
    @moduledoc """
    `use Amqhora.Ecto.Repo, otp_app: :my_app` defines an `Ecto.Repo` with
    the `Ecto.Adapters.SQLite3` adapter whose `init/2` passes the
    configuration through `Amqhora.Ecto.repo_config/2`. A repo that
    overrides `init/2` should call it too.
    """

    defmacro __using__(opts) do
      quote do
        use Ecto.Repo, unquote(Keyword.put(opts, :adapter, Ecto.Adapters.SQLite3))

        @impl Ecto.Repo
        def init(context, config), do: {:ok, Amqhora.Ecto.repo_config(context, config)}

        defoverridable init: 2
      end
    end
  end

  defmodule Amqhora.Ecto.ID do
    @moduledoc """
    An ID of a container as an Ecto type: a 16-byte binary in Elixir, as
    the library's IDs (`Amqhora.ID`), stored as a 16-byte BLOB. Casts also
    the text form (`"0193…-…"` or 32 hex digits).
    """
    use Ecto.Type

    @impl true
    def type, do: :binary

    @impl true
    def cast(<<_::128>> = id), do: {:ok, id}
    def cast(text) when is_binary(text), do: Amqhora.ID.parse(text)
    def cast(_), do: :error

    @impl true
    def dump(<<_::128>> = id), do: {:ok, id}
    def dump(_), do: :error

    @impl true
    def load(<<_::128>> = id), do: {:ok, id}
    def load(_), do: :error

    @impl true
    @doc "A new UUIDv7, for `autogenerate: true`."
    def autogenerate, do: Amqhora.ID.uuid_v7(System.os_time(:millisecond), nil)
  end

  defmodule Amqhora.Ecto.Schema do
    @moduledoc """
    `use Amqhora.Ecto.Schema` is `use Ecto.Schema` with IDs and times as a
    container keeps them: the primary key `id` an `Amqhora.Ecto.ID`
    (16-byte BLOB, a new UUIDv7 on insert), `belongs_to` keys
    `Amqhora.Ecto.ID`, and `timestamps/1` in `Amqhora.Ecto.UnixMillis`.

    Use it, rather than `:binary_id` or `Ecto.UUID`, for every key that is
    compared with a container's IDs: `ecto_sqlite3` binds the 16 bytes of
    those as TEXT, which never equals a BLOB, so a foreign key to
    `nodes(id)` would fail.
    """

    defmacro __using__(_opts) do
      quote do
        use Ecto.Schema
        @primary_key {:id, Amqhora.Ecto.ID, autogenerate: true}
        @foreign_key_type Amqhora.Ecto.ID
        @timestamps_opts [type: Amqhora.Ecto.UnixMillis]
      end
    end
  end

  defmodule Amqhora.Ecto.UnixMillis do
    @moduledoc """
    A time as a container stores it, an INTEGER of milliseconds since 1970
    (UTC), as an Ecto type: a `DateTime` in UTC with millisecond precision in
    Elixir. Casts a `DateTime` (shifted to UTC, truncated to milliseconds)
    or an integer. A time a `DateTime` cannot hold (beyond the year 9999)
    does not load. Also for `timestamps(type: Amqhora.Ecto.UnixMillis)`.
    """
    use Ecto.Type

    @impl true
    def type, do: :integer

    @impl true
    def cast(%DateTime{} = dt), do: {:ok, dt |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:millisecond)}
    def cast(ms) when is_integer(ms), do: load(ms)
    def cast(_), do: :error

    @impl true
    def dump(%DateTime{} = dt), do: {:ok, DateTime.to_unix(dt, :millisecond)}
    def dump(_), do: :error

    @impl true
    def load(ms) when is_integer(ms) do
      case DateTime.from_unix(ms, :millisecond) do
        {:ok, dt} -> {:ok, dt}
        {:error, _} -> :error
      end
    end

    def load(_), do: :error

    @doc false
    # for timestamps/1
    def from_unix!(value, unit), do: value |> DateTime.from_unix!(unit) |> DateTime.truncate(:millisecond)
  end

  defmodule Amqhora.Ecto.Node do
    @moduledoc """
    A row of `nodes`, for reading (SPECIFICATION 2.1). `name` is text, or
    the sealed bytes of a sealed name; `keep_copies` is nil for all.
    """
    use Ecto.Schema

    alias Amqhora.Ecto.{ID, UnixMillis}

    @primary_key {:id, ID, autogenerate: false}
    @foreign_key_type ID
    schema "nodes" do
      belongs_to(:parent, __MODULE__)
      field(:type, :string)
      field(:name, :string)
      field(:name_mac, :binary)
      field(:role, :string)
      belongs_to(:head_version, Amqhora.Ecto.Version)
      field(:keep_copies, :integer)
      field(:is_writable, :boolean)
      field(:is_deletable, :boolean)
      field(:change_count, :integer)
      field(:created_at, UnixMillis)
      field(:updated_at, UnixMillis)
      field(:changed_at, UnixMillis)
      field(:deleted_at, UnixMillis)
      has_many(:children, __MODULE__, foreign_key: :parent_id)
      has_many(:versions, Amqhora.Ecto.Version, foreign_key: :node_id)
      has_many(:properties, Amqhora.Ecto.NodeProperty, foreign_key: :node_id)
    end
  end

  defmodule Amqhora.Ecto.Version do
    @moduledoc """
    A row of `versions`, for reading (SPECIFICATION 2.3). `comment` and
    `created_by` are text, or sealed bytes.
    """
    use Ecto.Schema

    alias Amqhora.Ecto.{ID, UnixMillis}

    @primary_key {:id, ID, autogenerate: false}
    @foreign_key_type ID
    schema "versions" do
      belongs_to(:node, Amqhora.Ecto.Node)
      belongs_to(:parent, __MODULE__)
      field(:version, :string)
      field(:blob_hash, :binary)
      field(:media_type, :string)
      field(:comment, :string)
      field(:created_by, :string)
      field(:created_at, UnixMillis)
      field(:deleted_at, UnixMillis)
    end
  end

  defmodule Amqhora.Ecto.NodeProperty do
    @moduledoc "A row of `node_properties`, for reading (SPECIFICATION 2.8); `value` is text, or sealed bytes."
    use Ecto.Schema

    @primary_key false
    schema "node_properties" do
      belongs_to(:node, Amqhora.Ecto.Node, type: Amqhora.Ecto.ID, primary_key: true)
      field(:key, :string, primary_key: true)
      field(:value, :string)
    end
  end

  defmodule Amqhora.Ecto.ContainerProperty do
    @moduledoc "A row of `container_properties`, for reading (SPECIFICATION 2.8)."
    use Ecto.Schema

    @primary_key {:key, :string, autogenerate: false}
    schema "container_properties" do
      field(:value, :string)
    end
  end

  defmodule Amqhora.Ecto.ExtensionTable do
    @moduledoc """
    A row of `extension_tables`, the register of the app's tables, for
    reading (SPECIFICATION 2.14); `Amqhora.Ecto.Migration` and
    `Amqhora.Extensions` write it.
    """
    use Ecto.Schema

    @primary_key {:name, :string, autogenerate: false}
    schema "extension_tables" do
      field(:purpose, :string)
      field(:owner, :string)
      field(:changed_at, Amqhora.Ecto.UnixMillis)
    end
  end

  defmodule Amqhora.Ecto.Migration do
    @moduledoc """
    The register of extension tables (`extension_tables`, SPECIFICATION
    2.14) from an Ecto migration: what each app table is for, read by
    people, tools and LLMs.

        defmodule MyApp.Repo.Migrations.Notes do
          use Ecto.Migration
          import Amqhora.Ecto.Migration

          def change do
            create table(:x_myapp_notes) do
              add :node_id, references(:nodes, type: :binary, on_delete: :delete_all), null: false
              add :text, :text
            end

            register_table(:x_myapp_notes, "Notes on files: one row per note", owner: "MyApp")
            register_table(:x_ecto_schema_migrations, "Ecto's migrations of MyApp", owner: "MyApp")
          end
        end

    A foreign key to a core table refers to its primary key and deletes
    with it (`on_delete: :delete_all`, R12); `Amqhora.Maintenance.check/1`
    reports one that does not, and a table that is not registered.
    """

    import Ecto.Migration, only: [execute: 2, repo: 0]

    @doc """
    Registers `name` with its `purpose` (and `owner:`), or changes its
    entry; rolled back, it removes the entry. The checks of
    `Amqhora.Extensions.register/4` raise `ArgumentError` when the migration
    is defined.
    """
    def register_table(name, purpose, opts \\ []) do
      name = to_string(name)
      owner = Keyword.get(opts, :owner)

      unless Amqhora.Extensions.valid_name?(name),
        do: raise(ArgumentError, "#{inspect(name)} is not x_… or cache_… with a-z, 0-9 and _")

      unless Amqhora.Validation.valid_text?(purpose, 65_536) and purpose != "",
        do: raise(ArgumentError, "a purpose is 1 byte to 64 KiB of UTF-8")

      unless owner == nil or (Amqhora.Validation.valid_text?(owner, 1024) and owner != ""),
        do: raise(ArgumentError, "an owner is 1 byte to 1 KiB of UTF-8")

      execute(
        fn ->
          repo().query!(
            "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?1, ?2, ?3, ?4)",
            [name, purpose, owner, System.os_time(:millisecond)]
          )
        end,
        fn -> repo().query!("DELETE FROM extension_tables WHERE name = ?1", [name]) end
      )
    end
  end
end

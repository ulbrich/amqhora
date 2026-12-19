defmodule Amqhora do
  @moduledoc """
  Amqhora: a tree of folders and versioned files in one SQLite database.

  Every function takes an open `t:Amqhora.Container.t/0` and returns
  `{:ok, value}` (`:ok` for changes without a value) or
  `{:error, exception}`: an `Amqhora.Error` with one of the format's codes
  (`:name_taken`, …) when a rule of the format refused the operation, which
  then changed nothing; another exception (`Amqhora.SQLiteError`,
  `File.Error`, `Amqhora.ClosedError`) for anything else. IDs are 16-byte binaries
  (`Amqhora.ID`); names are UTF-8 binaries, compared as bytes.

  Groups of the API live in their own modules: `Amqhora.Trash`,
  `Amqhora.Properties`, `Amqhora.NodeProperties`, `Amqhora.Extensions`,
  `Amqhora.Encryption`, `Amqhora.Signatures`, `Amqhora.Previews`,
  `Amqhora.Search`, `Amqhora.Maintenance`. `Amqhora.Testing` holds what the tests need (fixed
  clock, IDs and random bytes, the canonical dump).
  """

  use Amqhora.Bang,
    except: [
      :application_id,
      :schema_version,
      :package_version,
      :default_keep_copies,
      :default_chunk_size,
      :max_chunk_size,
      :format_version,
      :create_with,
      :open_with,
      :ok
    ]

  alias Amqhora.{Container, Content, State, StreamWrite, Tree}

  @type container :: Container.t()
  @type id :: Amqhora.ID.t()
  @type result(t) :: {:ok, t} | {:error, Exception.t()}

  @doc "Previous versions kept per branch of a new file."
  def default_keep_copies, do: 3

  @doc "The chunk size of a new container unless `:chunk_size` says otherwise: 4 MiB."
  def default_chunk_size, do: State.default_chunk_size()

  @doc "The largest chunk size: 64 MiB."
  def max_chunk_size, do: State.max_chunk_size()

  @doc "The specification version this library implements (`meta.format_version`)."
  def format_version, do: State.format_version()

  @doc "SQLite's `application_id` of every container (`\"AMQ1\"`)."
  def application_id, do: State.application_id()

  @doc "The schema version of `schema/amqhora-1.sql` (SQLite's `user_version`)."
  def schema_version, do: State.schema_version()

  @doc "The version of this library."
  def package_version, do: State.package_version()

  # --- containers ---

  @create_options [:chunk_size, :created_by, :document_type, :full_sync]
  @version_options [:media_type, :comment, :author, :sealing, :transaction]
  @read_options [:version, :start, :end]
  @open_options [:read_only, :full_sync]

  @doc """
  Creates a new container at `path`, which must not exist (`":memory:"` for
  one in memory); if creating fails, nothing is left behind.

  Options: `:chunk_size` (bytes, 1 to 64 MiB; default 4 MiB),
  `:created_by` (text for `meta.created_by`), `:document_type` (a media
  type for `meta.document_type`), `:full_sync`.
  """
  @spec create(Path.t(), keyword()) :: result(container())
  def create(path, opts \\ []) do
    check_options!(opts, @create_options)
    Container.start(fn -> State.create!(path, opts) end)
  end

  @doc false
  # create and open with the options of Amqhora.Testing
  def create_with(path, opts), do: Container.start(fn -> State.create!(path, opts) end)
  @doc false
  def open_with(path, opts), do: Container.start(fn -> State.open!(path, opts) end)

  @doc """
  Opens an existing container. Fails with `:not_a_container` if the file is
  not one (also a directory, or a schema with unknown triggers or views),
  `:corrupt` if it is damaged, `:unsupported_version` if it needs a newer
  library (rules R8–R10).

  Options: `:read_only` (SQLite's read-only mode with `query_only` on:
  every write fails before it changes anything, and the file is never
  written), `:full_sync`.
  """
  @spec open(Path.t(), keyword()) :: result(container())
  def open(path, opts \\ []) do
    check_options!(opts, @open_options)
    Container.start(fn -> State.open!(path, opts) end)
  end

  @doc "Closes the container; closing it again does nothing."
  @spec close(container()) :: :ok | {:error, Exception.t()}
  def close(c), do: Container.close(c)

  @doc "Whether the container was opened read-only."
  @spec read_only?(container()) :: boolean()
  def read_only?(%Container{read_only: read_only}), do: read_only

  @doc "Whether the container is closed (also when the process that opened it ended)."
  @spec closed?(container()) :: boolean()
  def closed?(%Container{pid: pid}), do: not Process.alive?(pid)

  @doc """
  Runs `fun` (of no arguments) in one read transaction and returns
  `{:ok, result}`: every call of the container from `fun` sees the
  container as it was when the transaction started, and they all share it
  instead of taking one each. `fun` runs in the container's process, so
  other processes' calls wait until it returns; a write (or `close/1`)
  from it raises `ArgumentError`. A read transaction inside one joins it.
  """
  @spec read_transaction(container(), (-> term())) :: result(term())
  def read_transaction(c, fun) when is_function(fun, 0), do: Container.run(c, &State.read_transaction(&1, fun))

  @doc "What the format records about the container (`Amqhora.Info`)."
  @spec info(container()) :: result(Amqhora.Info.t())
  def info(c), do: Container.run(c, & &1.info)

  @doc """
  Opens the app's own SQLite connection (an `Exqlite.Sqlite3` handle, which
  the caller closes with `Exqlite.Sqlite3.close/1`) on the container's file,
  for its tables `x_…` (rule R12), with what every connection needs:
  foreign keys on (R3), `trusted_schema` off (R4) and a busy timeout of
  5 s. The library runs no SQL on the app's tables. A file operation and
  the app's SQL are two transactions; they cannot commit together (the
  `:transaction` option of `write/4` can).

  Option `wal: true` puts the file in WAL mode and reads at once, so that a
  `close/1` of the container does not switch the file back under this
  connection (R6); close the app's connections first, and the container's
  `close/1` switches the file back to `DELETE`. The connection of a
  read-only container is read-only too (SQLite's read-only mode and
  `query_only`), and `wal: true` is then an `ArgumentError`, as is a
  container in memory, which has no file. For Ecto, see `Amqhora.Ecto`.
  """
  @spec open_app_connection(container(), keyword()) :: result(Exqlite.Sqlite3.db())
  def open_app_connection(c, opts \\ []) do
    check_options!(opts, [:wal])
    Amqhora.AppConnection.open(c, opts)
  end

  defp check_options!(opts, allowed) do
    Enum.each(opts, fn {k, _} ->
      if k not in allowed, do: raise(ArgumentError, "unknown option #{inspect(k)}")
    end)
  end

  # --- reading the tree ---

  @doc "The node with this ID, also if it is in the trash."
  @spec node(container(), id()) :: result(Amqhora.Node.t())
  def node(c, id), do: Container.run(c, &Tree.node(&1, id))

  @doc "The root folder."
  def root(c), do: node(c, Amqhora.ID.root())

  @doc "A node's role (what it means to the app), or nil; `:corrupt` for one that is not UTF-8."
  @spec role(container(), id()) :: result(String.t() | nil)
  def role(c, id), do: Container.run(c, &Tree.role(&1, id))

  @doc "The nodes directly inside `parent` that are not soft-deleted, by name (bytes), then ID."
  @spec children(container(), id()) :: result([Amqhora.Node.t()])
  def children(c, parent), do: Container.run(c, &Tree.children(&1, parent, false))

  @doc "`children/2` including soft-deleted nodes."
  def all_children(c, parent), do: Container.run(c, &Tree.children(&1, parent, true))

  @doc ~S(The node at a "/"-separated path from the root, outside the trash; "" is the root.)
  @spec node_at(container(), String.t()) :: result(Amqhora.Node.t())
  def node_at(c, path), do: Container.run(c, &Tree.node_at(&1, path))

  @doc ~S(The "/"-separated path of a node from the root; "" for the root.)
  @spec path_of(container(), id()) :: result(String.t())
  def path_of(c, id), do: Container.run(c, &Tree.path_of(&1, id))

  # --- changing the tree ---

  @doc """
  Creates a folder in `parent` and returns its ID. Option `sealed_name:
  true` seals its name (the container must be unlocked).
  """
  @spec create_folder(container(), id(), String.t(), keyword()) :: result(id())
  def create_folder(c, parent, name, opts \\ []) do
    check_options!(opts, [:sealed_name])
    sealed = Keyword.get(opts, :sealed_name, false)
    Container.run(c, &Tree.create(&1, :folder, parent, name, sealed))
  end

  @doc """
  Creates a file in `parent` and returns its ID. Options: `sealed_name:
  true` seals its name; `content:` (a binary or a source as for `write/4`)
  writes its first version in the same transaction, with the options of
  `write/4` for that version.
  """
  @spec create_file(container(), id(), String.t(), keyword()) :: result(id())
  def create_file(c, parent, name, opts \\ []) do
    check_options!(opts, [:sealed_name, :content | @version_options])
    sealed = Keyword.get(opts, :sealed_name, false)

    case Keyword.fetch(opts, :content) do
      :error ->
        if Enum.any?([:media_type, :comment, :author, :sealing, :transaction], &Keyword.has_key?(opts, &1)),
          do: raise(ArgumentError, "version options for a file without content")

        Container.run(c, &Tree.create(&1, :file, parent, name, sealed))

      {:ok, content} ->
        case StreamWrite.source!(content) do
          {:memory, content} ->
            callback_result(
              Container.run(c, &Content.create_file_with_content(&1, parent, name, sealed, content, opts))
            )

          {:pieces, pieces} ->
            note = Content.note(opts)

            c
            |> StreamWrite.run(
              &Content.begin_create(&1, parent, name, sealed, note, &2),
              pieces,
              &Content.finish_create(&1, &2, opts)
            )
            |> callback_result()
        end
    end
  end

  # --- content and versions ---

  @doc """
  Stores `content` as a new version on top of the file's current one, which
  it becomes, and returns the new version's ID.

  Options: `:media_type` (default: the current version's, or
  `application/octet-stream`), `:comment` (at most 64 KiB), `:author` (at
  most 1 KiB; both empty means none), `:sealing` (`:like_current`, the
  default, `:sealed` or `:plain`; SPECIFICATION 2.11), `:transaction` (a
  function of one argument, an `Amqhora.WriteTx`, that runs SQL on the
  app's own tables in the transaction that makes the version, so that its
  rows commit with the version or not at all; it returns `{:error, reason}`
  to roll the write back, which then returns `{:error, reason}`).

  `content` is a binary, or a source read without holding the content in
  memory: `{:stream, enumerable}` (of binaries or iodata, of any size),
  `{:file, path}` or `{:io, device}`. The checks then run before the first
  piece is read and again when the version is made; in between the content
  is staged in a temporary table, in chunks of the container's chunk size,
  each by its own call of the container, so that other operations run
  meanwhile (sealed content is staged sealed with a throw-away key). An
  `Amqhora.Error`, `Amqhora.ContentChangedError` or `File.Error` of the
  source is returned as the write's error; any other exception of the
  source is raised again. Either way nothing is written.
  """
  @spec write(container(), id(), binary() | {:stream, Enumerable.t()}, keyword()) :: result(id())
  def write(c, file, content, opts \\ []) do
    check_options!(opts, @version_options)

    case StreamWrite.source!(content) do
      {:memory, content} ->
        callback_result(Container.run(c, &Content.write(&1, file, content, opts)))

      {:pieces, pieces} ->
        note = Content.note(opts)

        c
        |> StreamWrite.run(&Content.begin_write(&1, file, note, &2), pieces, &Content.finish_write(&1, &2, opts))
        |> callback_result()
    end
  end

  # {:error, reason} from the callback of a write
  defp callback_result({:ok, {:callback_error, reason}}), do: {:error, reason}
  defp callback_result(result), do: result

  @doc "The content of a file's current version (empty for a file without content)."
  @spec read(container(), id()) :: result(binary())
  def read(c, file), do: Container.run(c, &Content.read(&1, file, nil))

  @doc "The content of one version of a file."
  @spec read_version(container(), id(), id()) :: result(binary())
  def read_version(c, file, version), do: Container.run(c, &Content.read(&1, file, version))

  @doc """
  Bytes of a version's content (the current one unless `version:` names
  one), from `start:` (default 0) to `end:` (default the end).
  `ArgumentError` for a range outside the content.
  """
  @spec read_range(container(), id(), keyword()) :: result(binary())
  def read_range(c, file, opts \\ []) do
    check_options!(opts, @read_options)
    version = Keyword.get(opts, :version)
    start = Keyword.get(opts, :start, 0)
    stop = Keyword.get(opts, :end)
    Container.run(c, &Content.read_range(&1, file, version, start, stop))
  end

  @doc """
  The content of a file's current version (or of `version:`), from
  `start:` to `end:` like `read_range/3`, as a lazy stream of binaries read
  one chunk at a time, so that a large file never has to fit in memory.
  Other operations can run between chunks. Enumerating raises
  `Amqhora.Error` (CORRUPT if a whole read does not match the hash, LOCKED
  once the container is locked) or `Amqhora.ContentChangedError` if the
  content went meanwhile. `ArgumentError` for a range outside the content.
  """
  @spec stream(container(), id(), keyword()) :: result(Enumerable.t())
  def stream(c, file, opts \\ []) do
    check_options!(opts, @read_options)
    Amqhora.Streaming.open(c, file, opts)
  end

  @doc "One version by its ID."
  @spec version(container(), id()) :: result(Amqhora.Version.t())
  def version(c, id), do: Container.run(c, &Content.version(&1, id))

  @doc "Every version of a file, also those in the trash, oldest first."
  @spec versions(container(), id()) :: result([Amqhora.Version.t()])
  def versions(c, file), do: Container.run(c, &Content.versions_of(&1, file))

  @doc "Makes an older version the current one; the next write starts a branch from it."
  @spec set_head(container(), id(), id()) :: :ok | {:error, Exception.t()}
  def set_head(c, file, version), do: ok(Container.run(c, &Content.set_head(&1, file, version)))

  @doc """
  Copies an old version as a new current version and returns its ID.
  Options: `:comment`, `:author`, `:sealing` as for `write/4`.
  """
  @spec revert(container(), id(), id(), keyword()) :: result(id())
  def revert(c, file, version, opts \\ []) do
    check_options!(opts, @version_options)
    Container.run(c, &Content.revert(&1, file, version, opts))
  end

  @doc """
  How many previous versions per branch pruning keeps for a file (`:all`
  keeps every one); prunes at once.
  """
  @spec set_keep_copies(container(), id(), non_neg_integer() | :all) :: :ok | {:error, Exception.t()}
  def set_keep_copies(c, file, copies), do: ok(Container.run(c, &Content.set_keep_copies(&1, file, copies)))

  @doc "Renames a node. A soft-deleted node may take a name that is in use."
  @spec rename(container(), id(), String.t()) :: :ok | {:error, Exception.t()}
  def rename(c, id, name), do: ok(Container.run(c, &Tree.rename(&1, id, name)))

  @doc "Moves a node into the folder `into`, which must not be in the trash."
  @spec move(container(), id(), id()) :: :ok | {:error, Exception.t()}
  def move(c, id, into), do: ok(Container.run(c, &Tree.move(&1, id, into)))

  @doc "Moves a node into `into` under a new name, in one change (SPECIFICATION 2.1)."
  @spec move_as(container(), id(), id(), String.t()) :: :ok | {:error, Exception.t()}
  def move_as(c, id, into, name), do: ok(Container.run(c, &Tree.move_as(&1, id, into, name)))

  @doc "Protects a node against deletion, also through a folder above it, or lifts the protection."
  @spec set_deletable(container(), id(), boolean()) :: :ok | {:error, Exception.t()}
  def set_deletable(c, id, deletable), do: ok(Container.run(c, &Tree.set_deletable(&1, id, deletable)))

  @doc "Makes a file's content read-only or writable again; renaming and moving stay possible."
  @spec set_writable(container(), id(), boolean()) :: :ok | {:error, Exception.t()}
  def set_writable(c, id, writable), do: ok(Container.run(c, &Tree.set_writable(&1, id, writable)))

  @doc """
  Copies a node, and everything inside a folder outside the trash, into the
  folder `into`, under `name` (nil: its own name); returns the copy's ID.
  Each file's copy has one version, a copy of the current one.
  """
  @spec copy(container(), id(), id(), String.t() | nil) :: result(id())
  def copy(c, id, into, name \\ nil), do: Container.run(c, &Amqhora.Copy.copy(&1, id, into, name))

  @doc """
  Merges `other`, a copy of the same container, into `c` (SPECIFICATION
  section 6) and returns the conflicts the merge fixed, by kind and ID.
  `other` does not change. If `c` is locked and `other` is not, `c` takes
  `other`'s key.
  """
  @spec merge(container(), container()) :: result([Amqhora.Conflict.t()])
  def merge(c, other), do: Amqhora.Merge.merge(c, other)

  @doc false
  def ok({:ok, _}), do: :ok
  def ok(error), do: error
end

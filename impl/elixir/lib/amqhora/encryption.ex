defmodule Amqhora.Encryption do
  @moduledoc """
  Field encryption (SPECIFICATION 2.11): the passwords and keys that unlock
  a container, locking, sealing what is stored and replacing the data key.

  A random 256-bit data key seals names, content, comments, authors and
  previews; `encryption_keys` stores it only wrapped, once per password
  (Argon2id) or raw 256-bit key from the app. The first password or key
  creates the data key and leaves the container unlocked; opening a
  container leaves it locked. Whether a container is unlocked belongs to
  this connection only.

  Argon2id runs in the calling process, never while the container's
  process holds a transaction: the checks run first in a read transaction,
  then the key is derived, then the write transaction checks again.
  """

  use Amqhora.Bang, except: [:key_size, :max_password_bytes, :lock, :default_argon2_memory_kib, :default_argon2_passes]

  alias Amqhora.{Container, Reseal, State, Values, Wrappings}

  @doc "The size of the data key and of raw keys: 32 bytes."
  def key_size, do: 32

  @doc "The memory cost of new passwords' Argon2id in KiB: 64 MiB."
  def default_argon2_memory_kib, do: 64 * 1024

  @doc "The passes of new passwords' Argon2id: 3."
  def default_argon2_passes, do: 3

  @doc "The longest password, in bytes."
  def max_password_bytes, do: Wrappings.max_password_bytes()

  @doc """
  Adds a password (1 to 1,024 bytes, else `:invalid_key`) that unlocks the
  container and returns the ID of its wrapping. `label` (at most 1 KiB, nil
  for none) says what it is. Every password or key after the first needs
  the container unlocked (`:locked`).
  """
  @spec add_password(Container.t(), String.t(), String.t() | nil) :: Amqhora.result(Amqhora.ID.t())
  def add_password(c, password, label \\ nil) do
    Wrappings.add(c, if(Wrappings.valid_password?(password), do: password), nil, label)
  end

  @doc "`add_password/3` for a 32-byte key from the app, e.g. one kept in the system's keychain."
  @spec add_key(Container.t(), binary(), String.t() | nil) :: Amqhora.result(Amqhora.ID.t())
  def add_key(c, key, label \\ nil), do: Wrappings.add(c, nil, if(Wrappings.valid_raw?(key), do: key), label)

  @doc """
  Unlocks the container with a password: `:not_encrypted` if it has no
  password or key, `:wrong_key` if the password unlocks nothing, `:corrupt`
  if the parameters of a password's wrapping are damaged.
  """
  @spec unlock(Container.t(), String.t()) :: :ok | {:error, Exception.t()}
  def unlock(c, password) when is_binary(password), do: Wrappings.unlock(c, password, "argon2id")

  @doc "`unlock/2` with a key added by `add_key/3`."
  @spec unlock_with_key(Container.t(), binary()) :: :ok | {:error, Exception.t()}
  def unlock_with_key(c, key) when is_binary(key), do: Wrappings.unlock(c, key, "raw")

  @doc """
  Forgets the data key: sealed names, comments and authors read as empty,
  sealed content and previews fail with `:locked` until the next unlock.
  """
  @spec lock(Container.t()) :: :ok
  def lock(c) do
    Container.run(c, fn _ -> State.put_key(nil) end)
    :ok
  end

  @doc """
  Whether this connection holds the data key. It first forgets a key that
  another connection has replaced (`rekey`); false once closed.
  """
  @spec unlocked?(Container.t()) :: boolean()
  def unlocked?(c) do
    case Container.run(c, fn st ->
           try do
             State.drop_stale_key(st)
           rescue
             _ in Amqhora.SQLiteError -> :ok
           end

           State.key() != nil
         end) do
      {:ok, unlocked} -> unlocked
      {:error, _} -> false
    end
  end

  @doc """
  Removes one password or key; needs the container unlocked. The last one
  stays (`:last_key`): removing it would make everything sealed unreadable.
  """
  @spec remove_key(Container.t(), Amqhora.ID.t()) :: :ok | {:error, Exception.t()}
  def remove_key(c, id), do: Amqhora.ok(Container.run(c, &Wrappings.remove(&1, id)))

  @doc "The passwords and keys that unlock the container, by ID (`Amqhora.KeyInfo`)."
  @spec keys(Container.t()) :: Amqhora.result([Amqhora.KeyInfo.t()])
  def keys(c), do: Container.run(c, &Wrappings.list/1)

  @doc """
  Seals what is plain in a node and everything below it, the trash
  included: names (never the root's), the content, comments and authors of
  every version, and previews. Sealing the root seals the whole container.
  Needs the container unlocked; a signed plain version cannot be sealed
  (`:signed`). Plain content no version needs any more is deleted at once.
  """
  @spec seal(Container.t(), Amqhora.ID.t()) :: :ok | {:error, Exception.t()}
  def seal(c, node), do: Amqhora.ok(Container.run(c, &Reseal.seal(&1, node)))

  @doc """
  Replaces the data key with a new one, wrapped only with `password`, and
  seals everything sealed again, also the values of `seal_value/5` in the
  tables of any app: every other password and key is removed.
  Returns the ID of the new wrapping. Needs the container unlocked; a
  signed sealed version blocks it (`:signed`).
  """
  @spec rekey_with_password(Container.t(), String.t(), String.t() | nil) :: Amqhora.result(Amqhora.ID.t())
  def rekey_with_password(c, password, label \\ nil) do
    Reseal.rekey(c, if(Wrappings.valid_password?(password), do: password), nil, label)
  end

  @doc "`rekey_with_password/3` with a 32-byte key from the app."
  @spec rekey_with_key(Container.t(), binary(), String.t() | nil) :: Amqhora.result(Amqhora.ID.t())
  def rekey_with_key(c, key, label \\ nil), do: Reseal.rekey(c, nil, if(Wrappings.valid_raw?(key), do: key), label)

  @typedoc "One column of a row's primary key: a 64-bit integer, text or `{:blob, binary}`."
  @type key_part :: integer() | String.t() | {:blob, binary()}

  @doc """
  Seals `plain` for one place in the app's own table and returns what to
  store there, as a BLOB. Neither the password nor the data key leaves the
  library. The value opens only for the same `table`, `column` and `row`
  (the row's primary key, in the key's order), so nobody can move it to
  another row unnoticed; after changing a key or renaming a table or
  column, seal the value again.

  The table must exist, be `STRICT` and have a primary key of `INTEGER`,
  `TEXT` or `BLOB` columns; the column must be `BLOB` or `ANY` and outside
  the key (`ArgumentError`). Then a rekey, by any program, finds the value
  and seals it again. Store it as it is: a rekey does not find one inside
  other data, such as JSON.

  Seal and store inside one write transaction of the app's connection
  (`BEGIN IMMEDIATE`). Otherwise a rekey may come between the two, and
  nothing opens the value any more.

  `:invalid_table` for a name that is no extension table's, then
  `:not_encrypted` or `:locked`.
  """
  @spec seal_value(Container.t(), String.t(), String.t(), [key_part()], binary()) :: Amqhora.result(binary())
  def seal_value(c, table, column, row, plain), do: Values.seal(c, table, column, row, plain)

  @doc """
  Opens a value that `seal_value/5` sealed for this place: `:invalid_table`,
  `:not_encrypted`, `:locked`, and `:corrupt` if it is damaged, from another
  place or sealed with another data key.
  """
  @spec open_value(Container.t(), String.t(), String.t(), [key_part()], binary()) :: Amqhora.result(binary())
  def open_value(c, table, column, row, sealed), do: Values.open(c, table, column, row, sealed)
end

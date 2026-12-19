defmodule Amqhora.Wrappings do
  @moduledoc false
  # The ways of unlocking (SPECIFICATION 2.11): passwords and raw keys that
  # wrap the data key in encryption_keys. Checks in the order of
  # SPECIFICATION 3.3 (add_password, add_key, remove_key).
  #
  # Argon2id never runs in the container's process: a password's checks run
  # there in a read transaction and draw the data key and the salt; the
  # caller derives the key-encryption key; the write transaction checks
  # again. unlock reads the wrappings in the process, opens them in the
  # caller and installs the data key only if its wrapping is still stored
  # as it was (Go's Encryption.Unlock).

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{Container, Crypto, DB, KdfParams, Keys, State, Validation}

  @max_password_bytes 1024
  # how often unlock derives outside the process before it derives in it
  @unlock_tries 2

  def max_password_bytes, do: @max_password_bytes

  # --- adding a password or key ---

  # {:ok, wrapping ID} or {:error, e}; password and raw are nil unless valid
  def add(c, password, raw, label) do
    if password != nil do
      with {:ok, {wid, now, created, salt, cost}} <- Container.run(c, &prepare_password(&1, password, raw, label)) do
        kek = derive(password, salt, cost)
        params = KdfParams.encode(salt, elem(cost, 0), elem(cost, 1))
        Container.run(c, &add!(&1, wid, now, created, {:argon2id, params, kek}, raw, label))
      end
    else
      Container.run(c, fn st ->
        wid = State.next_id(st)
        now = State.now(st)
        add!(st, wid, now, nil, raw && {:raw, raw}, raw, label)
      end)
    end
  end

  # the first pass of a password: the checks, then the draws up to the salt
  defp prepare_password(st, password, raw, label) do
    refuse_in_read_transaction!()
    wid = State.next_id(st)
    now = State.now(st)

    created =
      State.read(st, fn ->
        if check_add!(st, wid, password, raw, label) == :new_key, do: new_data_key(st)
      end)

    salt = State.random(st, KdfParams.salt_size())
    {wid, now, created, salt, {st.argon_memory, st.argon_passes}}
  end

  @doc """
  The first pass of a write in two passes (a password's) starts here: in a
  read transaction it is refused before anything is drawn, as the write of
  the second pass would be.
  """
  def refuse_in_read_transaction! do
    if Process.get(:amqhora_reading), do: raise(ArgumentError, "a read transaction cannot write")
    :ok
  end

  defp add!(st, wid, now, created, kek, raw, label) do
    password = if match?({:argon2id, _, _}, kek), do: :given

    install =
      State.write(st, fn ->
        case check_add!(st, wid, password, raw, label) do
          :new_key ->
            # the first draw of the writes, unless the first pass drew it
            key = created || new_data_key(st)
            insert!(st, wid, key, kek, label, now)
            key

          :has_key ->
            insert!(st, wid, State.key(), kek, label, now)
            nil
        end
      end)

    if install, do: State.put_key(install)
    wid
  end

  # ID_TAKEN, HARD_DELETED, INVALID_KEY, INVALID_TEXT, LOCKED; :new_key for
  # the first password or key, which creates the data key
  defp check_add!(st, wid, password, raw, label) do
    State.check_new_id!(st, wid)
    check_secret!(password, raw, label)

    if State.key() == nil do
      ensure!(not encrypted?(st), :locked, "the container is locked")
      :new_key
    else
      :has_key
    end
  end

  def check_secret!(password, raw, label) do
    ensure!(password != nil or raw != nil, :invalid_key, "a password has 1 to 1024 bytes, a key 32")

    ensure!(
      Validation.valid_text?(label || "", Validation.max_created_by_bytes()),
      :invalid_text,
      "the label is longer than 1024 bytes or not valid UTF-8"
    )
  end

  def valid_password?(p), do: is_binary(p) and byte_size(p) in 1..@max_password_bytes
  def valid_raw?(k), do: is_binary(k) and byte_size(k) == Keys.data_key_size()

  def encrypted?(st), do: DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM encryption_keys)")

  @doc "A new data key from the random source: the key, then its key ID."
  def new_data_key(st) do
    key = State.random(st, Keys.data_key_size())
    key_id = State.random(st, 16)
    Keys.data_key(key_id, key)
  end

  def derive(password, salt, {memory_kib, passes}), do: Crypto.argon2id(password, salt, memory_kib, passes)

  # the row of a wrapping, its nonce drawn: {wid, key_id, kdf, params, wrapped}
  def wrap(st, wid, %Keys{} = key, kek) do
    {kdf, params, secret} =
      case kek do
        {:argon2id, params, k} -> {"argon2id", params, k}
        {:raw, k} -> {"raw", nil, k}
      end

    nonce = State.random(st, 24)
    wrapped = Keys.seal_with(secret, key.key_id, nonce, wrap_context(wid), key.key)
    {wid, key.key_id, kdf, params, wrapped}
  end

  def store!(st, {wid, key_id, kdf, params, wrapped}, label, now) do
    DB.run!(
      st.conn,
      "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      [{:blob, wid}, {:blob, key_id}, kdf, params, {:blob, wrapped}, if(label in [nil, ""], do: nil, else: label), now]
    )
  end

  defp insert!(st, wid, key, kek, label, now), do: store!(st, wrap(st, wid, key, kek), label, now)

  def wrap_context(wid), do: Keys.context("encryption_keys.wrapped_key", [wid])

  # --- unlocking ---

  # kdf is "argon2id" (a password) or "raw"
  def unlock(c, secret, kdf), do: unlock(c, secret, kdf, 0)

  defp unlock(c, secret, kdf, try) when try < @unlock_tries do
    with {:ok, all} <- Container.run(c, fn st -> State.read(st, fn -> stored!(st) end) end),
         {:ok, {found, from}} <- caught(fn -> open_wrappings(all, secret, kdf) end),
         {:ok, same} <- Container.run(c, &install(&1, found, from)) do
      if same, do: :ok, else: unlock(c, secret, kdf, try + 1)
    end
  end

  # the last try derives in the process, in a read transaction
  defp unlock(c, secret, kdf, _try) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        {found, _} = open_wrappings(stored!(st), secret, kdf)
        State.put_key(found)
      end)

      :ok
    end)
    |> Amqhora.ok()
  end

  defp caught(fun) do
    {:ok, fun.()}
  rescue
    e in Amqhora.Error -> {:error, e}
  end

  # every wrapping by ID: NOT_ENCRYPTED if there is none
  defp stored!(st) do
    all =
      for [id, key_id, kdf, params, wrapped, label] <-
            DB.all!(st.conn, "SELECT id, key_id, kdf, kdf_params, wrapped_key, label FROM encryption_keys ORDER BY id") do
        key_row!(id, key_id, kdf, params, label)
        [id, key_id, kdf, params, wrapped]
      end

    ensure!(all != [], :not_encrypted, "the container has no password or key")
    all
  end

  # installs the data key if the wrapping it came from is still stored as it was
  defp install(st, found, [id, key_id, _, _, wrapped]) do
    same =
      DB.flag!(
        st.conn,
        "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ? AND key_id = ? AND wrapped_key = ?)",
        [{:blob, id}, {:blob, key_id}, {:blob, wrapped}]
      )

    if same, do: State.put_key(found)
    same
  end

  # tries secret on the wrappings of its kdf, in order: {data key, wrapping}
  # of the first it opens; CORRUPT for damaged kdf_params (R10) or a data
  # key of the wrong size, WRONG_KEY if it opens none
  defp open_wrappings(all, secret, kdf) do
    Enum.find_value(all, fn [id, key_id, w_kdf, params, wrapped] = w ->
      if w_kdf == kdf and is_binary(key_id) and byte_size(key_id) == 16 do
        case kek(kdf, params, secret) do
          nil ->
            nil

          kek ->
            case Keys.open_with(kek, key_id, wrap_context(id), wrapped || "") do
              :error ->
                nil

              {:ok, key} ->
                ensure!(byte_size(key) == Keys.data_key_size(), :corrupt, "the data key has the wrong size")
                {Keys.data_key(key_id, key), w}
            end
        end
      end
    end) || fail!(:wrong_key, "the password or key unlocks nothing")
  end

  defp kek("argon2id", params, password) do
    case KdfParams.parse(params) do
      :error -> fail!(:corrupt, "invalid kdf_params")
      {:ok, salt, memory, passes} -> if valid_password?(password), do: derive(password, salt, {memory, passes})
    end
  end

  defp kek("raw", _params, raw), do: if(valid_raw?(raw), do: raw)

  # --- removing and listing ---

  # Order: SPECIFICATION 3.3, remove_key.
  def remove(st, id) do
    State.write(st, fn ->
      count = DB.value!(st.conn, "SELECT count(*) FROM encryption_keys")
      exists = DB.flag!(st.conn, "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", [{:blob, id}])
      ensure!(exists, :not_found, "no key #{Amqhora.ID.hex(id)}")
      ensure!(State.key() != nil, :locked, "the container is locked")
      ensure!(count > 1, :last_key, "the last password or key cannot be removed")
      DB.run!(st.conn, "DELETE FROM encryption_keys WHERE id = ?", [{:blob, id}])
      :ok
    end)
  end

  def list(st) do
    State.read(st, fn ->
      st.conn
      |> DB.all!("SELECT id, key_id, kdf, label, created_at, kdf_params FROM encryption_keys ORDER BY id")
      |> Enum.map(fn [id, key_id, kdf, label, created, params] ->
        key_row!(id, key_id, kdf, params, label)
        %Amqhora.KeyInfo{id: id, key_id: key_id, kdf: kdf, label: label || "", created_at: created}
      end)
    end)
  end

  # a stored wrapping: IDs of 16 bytes (G4), text that is UTF-8 (R10) and
  # the schema's CHECKs
  @doc false
  def key_row!(id, key_id, kdf, params, label) do
    State.stored_ids!([id, key_id])
    State.stored_text!([kdf, label])
    Amqhora.Domain.key!(key_id, kdf, params, label)
  end
end

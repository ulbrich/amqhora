defmodule Amqhora.Signature do
  @moduledoc """
  A signature of one version (`version` its ID) or of the whole container
  (`version` nil). `scheme` is `"ed25519"`; `"cms"` is reserved, and
  `Amqhora.Signatures.verify/2` reports `:unsupported_version` for it.
  `payload` holds the exact signed bytes (RFC 8785 JSON), `signer` a
  display name (empty if none). `created_at` is Unix milliseconds. Whether
  a key is trusted is the app's decision.
  """
  defstruct [:id, :version, :scheme, :public_key, :payload, :signature, :created_at, signer: ""]

  @type t :: %__MODULE__{}
end

defmodule Amqhora.SignedChangedError do
  @moduledoc """
  What a signing operation returns if what it signed changed while the key
  signed: sign again. It is not an `Amqhora.Error`.
  """
  defexception message: "amqhora: the container changed while signing; sign again"
end

defmodule Amqhora.Signatures do
  @moduledoc """
  Signing versions and the container, and verifying signatures
  (SPECIFICATION 2.10). Ed25519 only; verification follows the strict rule
  of libsodium.

  A key is a 32-byte Ed25519 private key, or `{public_key, sign}` where
  `sign` is a function from the payload to its 64-byte signature (a
  hardware key, a remote service). It runs in the calling process and never
  while the container holds a transaction: the checks run in a read
  transaction, the key signs, and the write transaction runs the same
  checks again before storing.
  """

  use Amqhora.Bang, except: [:jcs, :verify_ed25519, :version_payload]

  import Amqhora.State, only: [ensure!: 3, fail!: 2]

  alias Amqhora.{Container, Content, Crypto, DB, ID, Signature, State, Tree, Validation}

  @type key :: <<_::256>> | {binary(), (binary() -> binary())}

  @doc """
  Signs one version of a file and returns the signature's ID. `signer` is a
  display name (at most 1 KiB; nil or empty for none). A version in the
  trash cannot be signed (`:in_trash`); a signed version is never pruned.
  """
  @spec sign_version(Container.t(), ID.t(), ID.t(), key(), String.t() | nil) :: Amqhora.result(ID.t())
  def sign_version(c, file, version, key, signer \\ nil) do
    signer = signer || ""
    sign_twice(c, version, signer, key, fn st, _now -> check_sign_version!(st, file, version, signer) end)
  end

  @doc """
  Signs the whole container as it is now: every file outside the trash
  that has content, with its current version. Later changes do not make
  the signature wrong; `verify/2` reports them as `:changed`.
  """
  @spec sign_container(Container.t(), key(), String.t() | nil) :: Amqhora.result(ID.t())
  def sign_container(c, key, signer \\ nil) do
    signer = signer || ""

    sign_twice(c, nil, signer, key, fn st, now ->
      check_signer!(signer)
      container_payload(st, now)
    end)
  end

  @doc """
  Checks a signature and compares what it covers with the container as it
  is now: `:valid`; `:changed`, for a signature of the container whose files
  changed since; `:invalid`, for a wrong signature or a version that no
  longer matches it.
  """
  @spec verify(Container.t(), ID.t()) :: Amqhora.result(:valid | :changed | :invalid)
  def verify(c, id) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        g =
          case signatures(st, "WHERE id = ?", [{:blob, id}]) do
            [g] -> g
            [] -> fail!(:not_found, "no signature #{ID.hex(id)}")
          end

        v = if g.version, do: Content.version!(st, g.version)
        if v != nil and v.sealed and has_text?(st, v.id), do: State.require_key!(st)

        ensure!(
          g.scheme == "ed25519",
          :unsupported_version,
          "#{g.scheme} signatures need a newer version of this library"
        )

        if valid?(g.public_key, g.payload, g.signature) do
          payload_status(st, g, v)
        else
          :invalid
        end
      end)
    end)
  end

  @doc "Every signature, oldest first."
  @spec all(Container.t()) :: Amqhora.result([Signature.t()])
  def all(c), do: Container.run(c, fn st -> State.read(st, fn -> signatures(st, "ORDER BY created_at, id") end) end)

  @doc "The signatures of one version, oldest first."
  @spec of_version(Container.t(), ID.t()) :: Amqhora.result([Signature.t()])
  def of_version(c, version) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        Content.version!(st, version)
        signatures(st, "WHERE version_id = ? ORDER BY created_at, id", [{:blob, version}])
      end)
    end)
  end

  @doc """
  Verifies an Ed25519 signature with the strict rule of SPECIFICATION 2.10,
  as libsodium's `crypto_sign_verify_detached`.
  """
  @spec verify_ed25519(binary(), binary(), binary()) :: boolean()
  def verify_ed25519(public_key, message, signature), do: valid?(public_key, message, signature)

  # --- signing ---

  # the checks in a read transaction, which also draws the signature's ID
  # and the time; the key signs in the caller; the same checks again in the
  # write transaction before storing
  defp sign_twice(c, version, signer, key, checks) do
    {public, sign} = signer_of!(key)

    check = fn st, sid, now ->
      State.check_new_id!(st, sid)
      checks.(st, now)
    end

    with {:ok, {sid, now, payload}} <-
           Container.run(c, fn st ->
             State.read(st, fn ->
               sid = State.next_id(st)
               now = State.now(st)
               {sid, now, check.(st, sid, now)}
             end)
           end) do
      signature = sign.(payload)

      unless is_binary(signature) and valid?(public, payload, signature) do
        raise ArgumentError, "the signer's signature does not verify with its public key"
      end

      result =
        Container.run(c, fn st ->
          State.write(st, fn ->
            if check.(st, sid, now) == payload do
              add!(st, sid, version, public, signature, signer, payload, now)
              sid
            else
              :changed
            end
          end)
        end)

      case result do
        {:ok, :changed} -> {:error, %Amqhora.SignedChangedError{}}
        other -> other
      end
    end
  end

  defp signer_of!(<<_::256>> = private), do: {Crypto.ed25519_public(private), &Crypto.ed25519_sign(private, &1)}
  defp signer_of!({<<_::256>> = public, sign}) when is_function(sign, 1), do: {public, sign}
  defp signer_of!(_), do: raise(ArgumentError, "the signing key is not an Ed25519 key")

  # Order: SPECIFICATION 3.3, sign_version.
  defp check_sign_version!(st, file, version, signer) do
    check_signer!(signer)
    n = Content.file!(st, file)
    v = Content.version_of!(st, n, version)
    ensure!(v.deleted_at == nil, :in_trash, "version #{ID.hex(version)} is in the trash")
    if v.sealed and has_text?(st, v.id), do: State.require_key!(st)
    version_payload(v)
  end

  defp check_signer!(signer) do
    ensure!(
      Validation.valid_text?(signer, Validation.max_created_by_bytes()),
      :invalid_text,
      "the signer's name is longer than 1024 bytes or not valid UTF-8"
    )
  end

  defp has_text?(st, version) do
    DB.flag!(st.conn, "SELECT comment IS NOT NULL OR created_by IS NOT NULL FROM versions WHERE id = ?", [
      {:blob, version}
    ])
  end

  defp add!(st, sid, version, public, signature, signer, payload, now) do
    DB.run!(
      st.conn,
      "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) " <>
        "VALUES (?, ?, ?, 'ed25519', ?, ?, ?, ?, ?)",
      [
        {:blob, sid},
        if(version, do: "version", else: "container"),
        Tree.blob_or_nil(version),
        if(signer == "", do: nil, else: signer),
        {:blob, public},
        {:blob, payload},
        {:blob, signature},
        now
      ]
    )
  end

  # --- reading and verifying ---

  defp signatures(st, where, params \\ []) do
    st.conn
    |> DB.all!(
      "SELECT id, version_id, scheme, signer, public_key, payload, signature, created_at, scope FROM signatures " <>
        where,
      params
    )
    |> Enum.map(fn [id, version, scheme, signer, public, payload, signature, created, scope] ->
      State.stored_ids!([id, version])
      State.stored_text!([scheme, signer])
      Amqhora.Domain.signature!(scope, version, scheme, signer, public, signature)

      %Signature{
        id: id,
        version: version,
        scheme: scheme,
        signer: signer || "",
        public_key: public,
        payload: payload,
        signature: signature,
        created_at: created
      }
    end)
  end

  defp valid?(public, payload, signature) when is_binary(public) and is_binary(payload) and is_binary(signature),
    do: Crypto.ed25519_verify(public, payload, signature)

  defp valid?(_public, _payload, _signature), do: false

  defp payload_status(st, %Signature{version: nil} = g, _v) do
    if container_payload(st, g.created_at) == g.payload, do: :valid, else: :changed
  end

  defp payload_status(_st, g, v), do: if(version_payload(v) == g.payload, do: :valid, else: :invalid)

  # what a signature of v covers: of a sealed version's comment and author
  # only their MACs with the content key (LOCKED without it)
  @doc false
  def version_payload(v) do
    fields = %{
      "scope" => "version",
      "node_id" => ID.to_string(v.file),
      "version_id" => ID.to_string(v.id),
      "blob_hash" => v.hash,
      "size" => v.size,
      "media_type" => v.media_type,
      "created_at" => v.created_at
    }

    [{"comment", v.comment}, {"created_by", v.created_by}]
    |> Enum.reduce(fields, fn
      {_, ""}, acc ->
        acc

      {key, text}, acc ->
        if v.sealed do
          k = State.key() || fail!(:locked, "the container is locked")
          Map.put(acc, key <> "_mac", Base.encode16(Crypto.hmac(k.content, text), case: :lower))
        else
          Map.put(acc, key, text)
        end
    end)
    |> jcs()
  end

  # what a signature of the container at the time now covers: every file
  # outside the trash that has content, by node ID
  defp container_payload(st, now) do
    files =
      for [node, head, hash] <-
            DB.all!(
              st.conn,
              "SELECT n.id, n.head_version_id, v.blob_hash FROM nodes n " <>
                "JOIN versions v ON v.id = n.head_version_id WHERE n.type = 'file' ORDER BY n.id"
            ),
          not Tree.inside_trash?(st, node) do
        %{
          "node_id" => ID.to_string(node),
          "version_id" => ID.to_string(head),
          "blob_hash" => Base.encode16(hash, case: :lower)
        }
      end

    jcs(%{
      "scope" => "container",
      "container_id" => ID.to_string(st.info.container_id),
      "signed_at" => now,
      "files" => files
    })
  end

  # --- RFC 8785 canonical JSON of strings, integers, lists and maps with ASCII keys ---

  @doc false
  def jcs(value), do: value |> jcs_iodata() |> IO.iodata_to_binary()

  defp jcs_iodata(s) when is_binary(s), do: [?", escape(s, []), ?"]
  defp jcs_iodata(n) when is_integer(n), do: Integer.to_string(n)
  defp jcs_iodata(list) when is_list(list), do: [?[, list |> Enum.map(&jcs_iodata/1) |> Enum.intersperse(?,), ?]]

  defp jcs_iodata(map) when is_map(map) do
    members = map |> Enum.sort() |> Enum.map(fn {k, v} -> [jcs_iodata(k), ?:, jcs_iodata(v)] end)
    [?{, Enum.intersperse(members, ?,), ?}]
  end

  defp escape(<<>>, acc), do: Enum.reverse(acc)
  defp escape(<<?", rest::binary>>, acc), do: escape(rest, ["\\\"" | acc])
  defp escape(<<?\\, rest::binary>>, acc), do: escape(rest, ["\\\\" | acc])
  defp escape(<<?\b, rest::binary>>, acc), do: escape(rest, ["\\b" | acc])
  defp escape(<<?\t, rest::binary>>, acc), do: escape(rest, ["\\t" | acc])
  defp escape(<<?\n, rest::binary>>, acc), do: escape(rest, ["\\n" | acc])
  defp escape(<<?\f, rest::binary>>, acc), do: escape(rest, ["\\f" | acc])
  defp escape(<<?\r, rest::binary>>, acc), do: escape(rest, ["\\r" | acc])

  defp escape(<<c, rest::binary>>, acc) when c < 0x20,
    do: escape(rest, ["\\u00" <> Base.encode16(<<c>>, case: :lower) | acc])

  defp escape(<<c, rest::binary>>, acc), do: escape(rest, [c | acc])
end

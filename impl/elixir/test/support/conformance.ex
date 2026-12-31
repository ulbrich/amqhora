defmodule Amqhora.Conformance do
  @moduledoc false
  # Runs the cases of conformance/*.json (conformance/README.md): a
  # container with scripted clock, IDs and random bytes, every step with its
  # expected code, a failed step that must change nothing, the final dump
  # and every version read back.

  alias Amqhora.{Crypto, ID, Testing}

  @dir Path.expand("../../../../conformance", __DIR__)

  def dir, do: @dir

  def load(file) do
    doc = @dir |> Path.join(file) |> File.read!() |> JSON.decode!()

    if Map.get(doc, "format") not in ["amqhora-conformance/1", "amqhora-crypto/1"],
      do: raise("unknown format in #{file}")

    doc
  end

  # --- scripted sources ---

  defmodule Sources do
    @moduledoc false
    # The clock, ID source and random source of a case, in an Agent: the
    # container's process calls them.
    use Agent

    def start(created_at) do
      {:ok, pid} =
        Agent.start(fn ->
          %{ms: created_at, ids: [], root_when_empty: false, queue: [], step: 0, block: 0, stream: <<>>}
        end)

      pid
    end

    def options(pid) do
      [
        clock: fn -> Agent.get(pid, & &1.ms) end,
        ids: fn -> Agent.get_and_update(pid, &next_id/1) end,
        random: fn n -> Agent.get_and_update(pid, &random(&1, n)) end,
        argon2: {8, 1}
      ]
    end

    def set_clock(pid, ms), do: Agent.update(pid, &%{&1 | ms: ms})

    def queue_ids(pid, ids, root_when_empty \\ false),
      do: Agent.update(pid, &%{&1 | ids: ids, root_when_empty: root_when_empty})

    def queue_random(pid, chunks), do: Agent.update(pid, &%{&1 | queue: chunks})
    def start_step(pid, n), do: Agent.update(pid, &%{&1 | step: n, block: 0, stream: <<>>})
    def reset(pid), do: Agent.update(pid, &%{&1 | ids: [], root_when_empty: false, queue: []})
    def stop(pid), do: Agent.stop(pid)

    defp next_id(%{ids: [id | rest]} = s), do: {id, %{s | ids: rest}}
    defp next_id(%{ids: [], root_when_empty: true} = s), do: {ID.root(), s}
    defp next_id(s), do: {{:error, :no_id_queued}, s}

    defp random(%{queue: [chunk | rest]} = s, n) do
      if byte_size(chunk) != n, do: raise("the test queued #{byte_size(chunk)} random bytes, #{n} were asked for")
      {chunk, %{s | queue: rest}}
    end

    defp random(%{queue: []} = s, n), do: take(s, n, [])

    defp take(s, 0, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), s}

    defp take(%{stream: <<>>} = s, n, acc) do
      block = :crypto.hash(:sha256, <<s.step::64, s.block::64>>)
      take(%{s | stream: block, block: s.block + 1}, n, acc)
    end

    defp take(%{stream: stream} = s, n, acc) do
      m = min(n, byte_size(stream))
      <<part::binary-size(^m), rest::binary>> = stream
      take(%{s | stream: rest}, n - m, [part | acc])
    end
  end

  # --- running a case of the files with steps ---

  # :ok or {:error, reason}
  def run_case(c, raw_path \\ nil) do
    sources = Sources.start(c["created_at"])
    dir = tmp_dir()

    try do
      path = if Enum.any?(c["steps"], &(&1["op"] == "sql")), do: Path.join(dir, "case.amqhora"), else: ":memory:"
      Process.put(:amqhora_case_path, path)
      Process.put(:amqhora_case_dir, dir)
      Process.put(:amqhora_archives, 0)
      Process.put(:amqhora_last_export, nil)
      Sources.queue_ids(sources, [ID.parse!("ffffffffffffffffffffffffffffffff")])

      {:ok, container} =
        Testing.create(path, [chunk_size: c["chunk_size"]] ++ Sources.options(sources))

      try do
        run_steps(container, sources, c["steps"], 1)
        check_final(container, c["final"])
        check_reads(container, c["reads"] || [])

        if raw_path do
          {:ok, raw} = Testing.raw_dump(container)
          File.mkdir_p!(Path.dirname(raw_path))
          File.write!(raw_path, c["name"] <> "\n" <> raw)
        end

        :ok
      after
        Amqhora.close(container)
      end
    rescue
      e -> {:error, "raised " <> Exception.format(:error, e, __STACKTRACE__)}
    catch
      {:fail, reason} -> {:error, reason}
    after
      Sources.stop(sources)
      File.rm_rf(dir)
    end
  end

  # --- merge.json ---

  # :ok or {:error, reason}: both directions, each from scratch
  def run_merge_case(c, raw_a \\ nil, raw_b \\ nil) do
    with :ok <- run_merge_direction(c, true, raw_a), do: run_merge_direction(c, false, raw_b)
  end

  defp run_merge_direction(c, a_first, raw_path) do
    dir = tmp_dir()
    sides = :ets.new(:sides, [:set, :public])

    try do
      Process.put(:amqhora_case_dir, dir)
      Process.put(:amqhora_archives, 0)
      Process.put(:amqhora_last_export, nil)
      a = new_merge_side(c, "ffffffffffffffffffffffffffffffff", sides)
      n = merge_steps(a, c["base"], 0)

      b =
        if c["other_container"],
          do: new_merge_side(c, "fffffffffffffffffffffffffffffffe", sides),
          else: copy_side(a, Path.join(dir, "b.amqhora"), sides)

      between = c["between"] || []

      copies =
        if Enum.any?(between, &(&1["copy"] == "c" or &1["from"] == "c")),
          do: %{"a" => a, "b" => b, "c" => copy_side(a, Path.join(dir, "c.amqhora"), sides)},
          else: %{"a" => a, "b" => b}

      n =
        between
        |> Enum.with_index(1)
        |> Enum.reduce(n, fn {s, i}, n ->
          into = copies[s["copy"]]

          if s["op"] != "merge" do
            merge_steps(into, [s], n)
          else
            Sources.start_step(into.sources, n + 1)
            label = "between, step #{i} (#{s["copy"]}: merge)"
            merge_and_check(into, copies[s["from"]], label, s["expect"], s["merged"], s["conflicts"])
            n + 1
          end
        end)

      n = merge_steps(a, c["a"], n)
      n = merge_steps(b, c["b"], n)

      {into, from, direction, want} =
        if a_first, do: {a, b, "A merges B", c["conflicts"]}, else: {b, a, "B merges A", c["conflicts_b"]}

      Sources.start_step(into.sources, n + 1)
      merge_and_check(into, from, direction, c["expect"], c["merged"], want)

      if a_first and c["expect"] == "ok" do
        case Amqhora.merge(into.c, from.c) do
          {:ok, []} -> :ok
          other -> throw({:fail, "merging again gives #{inspect(other)}"})
        end

        if dump!(into.c) != c["merged"], do: throw({:fail, "merging again changes the state"})
        itself = copy_side(into, Path.join(dir, "itself.amqhora"), sides)

        case Amqhora.merge(into.c, itself.c) do
          {:ok, []} -> :ok
          other -> throw({:fail, "merging with itself gives #{inspect(other)}"})
        end

        if dump!(into.c) != c["merged"], do: throw({:fail, "merging with itself changes the state"})
      end

      if raw_path do
        {:ok, raw} = Testing.raw_dump(into.c)
        File.mkdir_p!(Path.dirname(raw_path))
        File.write!(raw_path, c["name"] <> "\n" <> raw)
      end

      :ok
    rescue
      e -> {:error, "raised " <> Exception.format(:error, e, __STACKTRACE__)}
    catch
      {:fail, reason} -> {:error, "#{if a_first, do: "A", else: "B"} first: " <> reason}
    after
      for {_, side} <- :ets.tab2list(sides) do
        Amqhora.close(side.c)
        Sources.stop(side.sources)
      end

      :ets.delete(sides)
      File.rm_rf(dir)
    end
  end

  defp new_merge_side(c, container_id, sides) do
    sources = Sources.start(c["created_at"])
    Sources.queue_ids(sources, [ID.parse!(container_id)])
    {:ok, container} = Testing.create(":memory:", [chunk_size: c["chunk_size"]] ++ Sources.options(sources))
    Sources.reset(sources)
    side = %{c: container, sources: sources}
    :ets.insert(sides, {make_ref(), side})
    side
  end

  # a copy of the side's file, opened anew: locked
  defp copy_side(side, path, sides) do
    :ok = Testing.vacuum_into(side.c, path)
    sources = Sources.start(Agent.get(side.sources, & &1.ms))
    {:ok, container} = Testing.open(path, Sources.options(sources))
    copy = %{c: container, sources: sources}
    :ets.insert(sides, {make_ref(), copy})
    copy
  end

  defp merge_steps(side, steps, n) do
    run_steps(side.c, side.sources, steps, n + 1)
    n + length(steps)
  end

  defp merge_and_check(into, from, label, expect, merged, conflicts) do
    before = dump!(into.c)
    from_before = dump!(from.c)
    result = Amqhora.merge(into.c, from.c)
    got = code(result)
    if got != expect, do: throw({:fail, "#{label}: got #{got}, want #{expect}"})

    if got == "ok" do
      dump = dump!(into.c)
      if dump != merged, do: throw({:fail, "#{label}: merged state differs: " <> describe_difference(dump, merged)})
      {:ok, list} = result
      list = Enum.map(list, &%{"kind" => Atom.to_string(&1.kind), "id" => ID.hex(&1.id)})
      if list != conflicts, do: throw({:fail, "#{label}: conflicts #{inspect(list)}, want #{inspect(conflicts)}"})
    else
      if dump!(into.c) != before, do: throw({:fail, "#{label}: a failed merge changed the state"})
    end

    if dump!(from.c) != from_before, do: throw({:fail, "#{label}: the other copy changed"})
  end

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "amqhora-elixir-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    dir
  end

  def run_steps(container, sources, steps, first) do
    steps
    |> Enum.with_index(first)
    |> Enum.each(fn {step, i} ->
      if step["now"], do: Sources.set_clock(sources, step["now"])
      Sources.start_step(sources, i)
      expect = step["expect"]
      before = if expect != "ok", do: dump!(container)
      got = run_step(container, sources, step)
      Sources.reset(sources)

      if got != expect do
        throw({:fail, "step #{i} (#{step["op"]} #{step["id"]}): got #{got}, want #{expect}"})
      end

      if expect != "ok" and dump!(container) != before do
        throw({:fail, "step #{i} (#{step["op"]}) failed but changed the state"})
      end
    end)
  end

  @doc "Runs every read of a case on its final state (conformance/README.md, \"Reads\")."
  def check_reads(container, reads) do
    ids = fn list -> Enum.map(list, &ID.hex(&1.id)) end

    for r <- reads do
      id = fn -> ID.parse!(r["id"]) end

      {got, key} =
        case r["read"] do
          "children" -> {Amqhora.children(container, id.()), "ids"}
          "is_in_trash" -> {Amqhora.Trash.contains?(container, id.()), "value"}
          "path_of" -> {Amqhora.path_of(container, id.()), "path"}
          "node_at" -> {Amqhora.node_at(container, r["path"]), "id"}
          "versions" -> {Amqhora.versions(container, id.()), "ids"}
          "get_preview" -> {Amqhora.Previews.get(container, id.(), r["min_px"]), "max_px"}
          "signatures" -> {Amqhora.Signatures.all(container), "ids"}
          "open_value" -> {open_value(container, r), "plain"}
        end

      value =
        case {r["read"], got} do
          {_, {:error, _}} -> nil
          {"node_at", {:ok, node}} -> ID.hex(node.id)
          {"get_preview", {:ok, nil}} -> nil
          {"get_preview", {:ok, preview}} -> preview.max_px
          {_, {:ok, list}} when is_list(list) -> ids.(list)
          {_, {:ok, v}} -> v
        end

      what = "#{r["read"]} #{r["id"]}#{r["path"]}"
      if code(got) != r["expect"], do: throw({:fail, "#{what}: got #{code(got)}, want #{r["expect"]}"})

      if r["expect"] == "ok" and value != r[key],
        do: throw({:fail, "#{what}: got #{inspect(value)}, want #{inspect(r[key])}"})
    end

    :ok
  end

  def check_final(container, final) do
    dump = dump!(container)

    if dump != final do
      throw({:fail, "final state differs: " <> describe_difference(dump, final)})
    end

    # the signature bytes are not in the dump: every Ed25519 signature must verify
    for %{"scheme" => scheme} = g <- dump["signatures"] do
      case Amqhora.Signatures.verify(container, ID.parse!(g["id"])) do
        {:error, %Amqhora.Error{code: :locked}} -> :ok
        {:error, %Amqhora.Error{code: :unsupported_version}} when scheme != "ed25519" -> :ok
        {:ok, status} when status != :invalid -> :ok
        other -> throw({:fail, "signature #{g["id"]} gives #{inspect(other)}"})
      end
    end

    for v <- dump["versions"], not v["sealed"] or dump["unlocked"] do
      file = ID.parse!(v["node"])
      id = ID.parse!(v["id"])

      case Amqhora.read_version(container, file, id) do
        {:ok, content} ->
          if not v["sealed"] and Base.encode16(:crypto.hash(:sha256, content), case: :lower) != v["blob"] do
            throw({:fail, "version #{v["id"]} reads back other content"})
          end

        {:error, e} ->
          throw({:fail, "version #{v["id"]} does not read back: #{Exception.message(e)}"})
      end
    end

    :ok
  end

  defp describe_difference(got, want) do
    Enum.find_value(Map.keys(want), "keys differ", fn k ->
      if got[k] != want[k] do
        g = List.wrap(got[k])
        w = List.wrap(want[k])
        first = Enum.zip(g, w) |> Enum.find(fn {a, b} -> a != b end)

        "#{k}: " <>
          case first do
            {a, b} -> "got #{inspect(a)}, want #{inspect(b)}"
            nil -> "got #{length(g)} entries, want #{length(w)}"
          end
      end
    end)
  end

  def dump!(container) do
    case Testing.dump(container) do
      {:ok, d} -> d
      {:error, e} -> throw({:fail, "dump fails: " <> Exception.message(e)})
    end
  end

  # --- open.json ---

  def run_open_case(c) do
    sources = Sources.start(c["created_at"])
    dir = tmp_dir()
    path = Path.join(dir, "case.amqhora")

    try do
      Sources.queue_ids(sources, [ID.parse!("ffffffffffffffffffffffffffffffff")])
      {:ok, container} = Testing.create(path, [chunk_size: c["chunk_size"]] ++ Sources.options(sources))

      try do
        run_steps(container, sources, c["setup"], 1)
      after
        Amqhora.close(container)
      end

      damage(path, c["damage"])

      case Testing.open(path, Sources.options(sources)) do
        {:ok, container} ->
          if c["expect"] != "ok", do: throw({:fail, "open: got ok, want #{c["expect"]}"})

          try do
            check_opened(container, sources, c)
          after
            Amqhora.close(container)
          end

        {:error, e} ->
          got = if is_struct(e, Amqhora.Error), do: Amqhora.Error.code_string(e), else: Exception.message(e)
          if got != c["expect"], do: throw({:fail, "open: got #{got}, want #{c["expect"]}"})
          :ok
      end
    rescue
      e -> {:error, "raised " <> Exception.format(:error, e, __STACKTRACE__)}
    catch
      {:fail, reason} -> {:error, reason}
    after
      Sources.stop(sources)
      File.rm_rf(dir)
    end
  end

  defp check_opened(container, sources, c) do
    {:ok, problems} = Amqhora.Maintenance.check(container, content: true)
    kinds = problems |> Enum.map(&Atom.to_string(&1.kind)) |> Enum.sort()

    if kinds != c["check"] do
      throw({:fail, "check reports #{inspect(Enum.map(problems, &{&1.kind, &1.detail}))}, want #{inspect(c["check"])}"})
    end

    run_steps(container, sources, c["after"] || [], length(c["setup"]) + 1)

    case c["dump"] do
      nil ->
        check_final(container, c["final"])

      code ->
        case Testing.dump(container) do
          {:error, %Amqhora.Error{} = e} ->
            if Amqhora.Error.code_string(e) != code, do: throw({:fail, "dump: got #{Amqhora.Error.code_string(e)}"})
            :ok

          other ->
            throw({:fail, "dump: got #{inspect(other) |> String.slice(0, 200)}, want #{code}"})
        end
    end
  end

  # the damage of an open.json case: SQL on one plain connection with the
  # driver's defaults, then whole files and truncation
  defp damage(path, items) do
    {sql, rest} = Enum.split_with(items, &Map.has_key?(&1, "sql"))

    if sql != [] do
      {:ok, conn} = Exqlite.Sqlite3.open(path)

      try do
        for %{"sql" => statement} <- sql do
          case Exqlite.Sqlite3.execute(conn, statement) do
            :ok -> :ok
            {:error, reason} -> throw({:fail, "damage #{statement}: #{reason}"})
          end
        end
      after
        Exqlite.Sqlite3.close(conn)
      end
    end

    for item <- rest do
      case item do
        %{"file" => hex} ->
          File.write!(path, Base.decode16!(hex, case: :mixed))

        %{"truncate" => n} ->
          {:ok, f} = :file.open(String.to_charlist(path), [:read, :write, :binary])
          {:ok, _} = :file.position(f, n)
          :ok = :file.truncate(f)
          :ok = :file.close(f)
      end
    end
  end

  # --- crypto.json ---

  # :ok or {:error, reason} for one vector of crypto.json
  def run_crypto_case(section, v) do
    h = &Base.decode16!(&1, case: :mixed)

    ok =
      case section do
        "ed25519" ->
          private = h.(v["private_key"])

          Crypto.ed25519_public(private) == h.(v["public_key"]) and
            Crypto.ed25519_sign(private, h.(v["message"])) == h.(v["signature"]) and
            Crypto.ed25519_verify(h.(v["public_key"]), h.(v["message"]), h.(v["signature"]))

        "ed25519_verify" ->
          Crypto.ed25519_verify(h.(v["public_key"]), h.(v["message"]), h.(v["signature"])) == v["valid"]

        "hmac_sha256" ->
          Crypto.hmac(h.(v["key"]), h.(v["message"])) == h.(v["mac"])

        "hkdf_sha256" ->
          Crypto.hkdf(h.(v["ikm"]), h.(v["salt"]), h.(v["info"]), v["length"]) == h.(v["okm"])

        "xchacha20poly1305" ->
          key = h.(v["key"])
          nonce = h.(v["nonce"])
          sealed = Crypto.xchacha_seal(key, nonce, h.(v["plaintext"]), h.(v["aad"]))

          sealed == h.(v["ciphertext"]) and
            Crypto.xchacha_open(key, nonce, sealed, h.(v["aad"])) == {:ok, h.(v["plaintext"])}

        "argon2id" ->
          v["lanes"] == 1 and
            Crypto.argon2id(v["password"], h.(v["salt"]), v["memory_kib"], v["passes"]) == h.(v["output"])

        "amqhora" ->
          amqhora_vectors(v, h)
      end

    if ok, do: :ok, else: {:error, "#{section}: the result differs"}
  end

  defp amqhora_vectors(v, h) do
    data_key = h.(v["data_key"])
    key_id = h.(v["key_id"])
    key = Amqhora.Keys.data_key(key_id, data_key)
    name = v["sealed_name"]
    wrapped = v["wrapped_key"]
    kek = Crypto.argon2id(wrapped["password"], h.(wrapped["salt"]), wrapped["memory_kib"], wrapped["passes"])
    name_context = Amqhora.Keys.context("nodes.name", [h.(name["node"])])
    wrap_context = Amqhora.Keys.context("encryption_keys.wrapped_key", [h.(wrapped["id"])])

    key.seal == h.(v["seal_key"]) and key.name == h.(v["name_key"]) and key.content == h.(v["content_key"]) and
      Crypto.hmac(key.name, v["name"]) == h.(v["name_mac"]) and
      Crypto.hmac(key.content, v["content"]) == h.(v["content_mac"]) and
      name_context == h.(name["context"]) and wrap_context == h.(wrapped["context"]) and
      Amqhora.Keys.seal_with(key.seal, key_id, h.(name["nonce"]), name_context, v["name"]) == h.(name["sealed"]) and
      Amqhora.Keys.open_with(key.seal, key_id, name_context, h.(name["sealed"])) == {:ok, v["name"]} and
      kek == h.(wrapped["kek"]) and
      Amqhora.Keys.seal_with(kek, key_id, h.(wrapped["nonce"]), wrap_context, data_key) == h.(wrapped["wrapped"])
  end

  # --- steps ---

  defp id(hex), do: ID.parse!(hex)

  def run_step(c, sources, s) do
    code(do_step(c, sources, s))
  end

  defp code(:ok), do: "ok"
  defp code({:ok, _}), do: "ok"
  defp code({:error, %Amqhora.Error{} = e}), do: Amqhora.Error.code_string(e)
  defp code({:error, %Amqhora.DamagedArchiveError{}}), do: "DAMAGED_ARCHIVE"
  defp code({:error, %Amqhora.UnportableNameError{}}), do: "UNPORTABLE_NAME"
  defp code({:error, %Amqhora.TooLargeForZipError{}}), do: "TOO_LARGE_FOR_ZIP"
  defp code({:error, {:argument, _}}), do: "INVALID_RANGE"
  defp code({:error, e}) when is_exception(e), do: "unexpected error: " <> Exception.message(e)
  defp code({:result, text}), do: text
  defp code(other), do: "unexpected result: #{inspect(other)}"

  defp do_step(c, sources, %{"op" => op} = s) do
    case op do
      "create_folder" ->
        Sources.queue_ids(sources, [id(s["id"])])
        Amqhora.create_folder(c, id(s["parent"]), s["name"], sealed_name: s["sealed"] == true)

      "create_file" ->
        Sources.queue_ids(sources, [id(s["id"])])
        Amqhora.create_file(c, id(s["parent"]), s["name"], sealed_name: s["sealed"] == true)

      "rename" ->
        Amqhora.rename(c, id(s["id"]), s["name"])

      "move" ->
        Amqhora.move(c, id(s["id"]), id(s["parent"]))

      "move_as" ->
        Amqhora.move_as(c, id(s["id"]), id(s["parent"]), s["name"])

      "soft_delete" ->
        Amqhora.Trash.delete(c, id(s["id"]))

      "restore" ->
        if s["name"] == nil,
          do: Amqhora.Trash.restore(c, id(s["id"])),
          else: Amqhora.Trash.restore_as(c, id(s["id"]), s["name"])

      "purge" ->
        Amqhora.Trash.purge(c, id(s["id"]))

      "set_deletable" ->
        Amqhora.set_deletable(c, id(s["id"]), s["value"])

      "set_writable" ->
        Amqhora.set_writable(c, id(s["id"]), s["value"])

      "set_property" ->
        Amqhora.Properties.set(c, s["key"], s["value"])

      "remove_property" ->
        Amqhora.Properties.remove(c, s["key"])

      "write" ->
        Sources.queue_ids(sources, [id(s["new_version_id"])])
        Amqhora.write(c, id(s["id"]), content(s), version_options(s) ++ [media_type: s["media_type"]])

      "create_file_with_content" ->
        Sources.queue_ids(sources, [id(s["id"]), id(s["new_version_id"])])

        Amqhora.create_file(
          c,
          id(s["parent"]),
          s["name"],
          [sealed_name: s["sealed_name"] == true, content: content(s), media_type: s["media_type"]] ++
            version_options(s)
        )

      "read_range" ->
        read_range(c, s)

      "set_head" ->
        Amqhora.set_head(c, id(s["id"]), id(s["version_id"]))

      "revert" ->
        Sources.queue_ids(sources, [id(s["new_version_id"])])
        Amqhora.revert(c, id(s["id"]), id(s["version_id"]), version_options(s))

      "soft_delete_version" ->
        Amqhora.Trash.delete_version(c, id(s["id"]), id(s["version_id"]))

      "restore_version" ->
        Amqhora.Trash.restore_version(c, id(s["id"]), id(s["version_id"]))

      "set_keep_copies" ->
        Amqhora.set_keep_copies(c, id(s["id"]), if(s["value"] == nil, do: :all, else: s["value"]))

      "empty_trash" ->
        Amqhora.Trash.empty(c)

      "gc_blobs" ->
        Amqhora.Maintenance.collect_garbage(c)

      "copy" ->
        Sources.queue_ids(sources, Enum.map(s["new_ids"], &id/1), true)
        Amqhora.copy(c, id(s["id"]), id(s["parent"]), s["name"])

      "set_node_property" ->
        Amqhora.NodeProperties.set(c, id(s["id"]), s["key"], s["value"])

      "remove_node_property" ->
        Amqhora.NodeProperties.remove(c, id(s["id"]), s["key"])

      "register_extension" ->
        Amqhora.Extensions.register(c, s["name"], s["purpose"], s["owner"])

      "remove_extension" ->
        Amqhora.Extensions.remove(c, s["name"])

      "set_preview" ->
        Amqhora.Previews.set(c, id(s["id"]), hex(s["image"]), s["max_px"])

      "use_as_container_preview" ->
        Amqhora.Previews.use_as_container(c, id(s["id"]))

      "remove_previews" ->
        Amqhora.Previews.remove(c, id(s["id"]))

      "sign_version" ->
        Sources.queue_ids(sources, [id(s["new_signature_id"])])
        Amqhora.Signatures.sign_version(c, id(s["id"]), id(s["version_id"]), test_key(s), s["signer"])

      "sign_container" ->
        Sources.queue_ids(sources, [id(s["new_signature_id"])])
        Amqhora.Signatures.sign_container(c, test_key(s), s["signer"])

      "verify" ->
        case Amqhora.Signatures.verify(c, id(s["id"])) do
          {:ok, status} ->
            if Atom.to_string(status) == s["result"],
              do: :ok,
              else: {:result, "verify gives #{status}, want #{s["result"]}"}

          error ->
            error
        end

      "sql" ->
        sql_step(s["sql"])

      "seal_value" ->
        with {:ok, sealed} <- Amqhora.Encryption.seal_value(c, s["table"], s["column"], row(s), s["plain"]) do
          value_sql(s["sql"], sealed)
          :ok
        end

      "open_value" ->
        with {:ok, plain} <- open_value(c, s) do
          if plain == s["plain"], do: :ok, else: {:result, "opened #{inspect(plain)}"}
        end

      "search" ->
        search(c, s)

      "add_password" ->
        Sources.queue_ids(sources, [id(s["id"])])
        queue_key(sources, s)
        Amqhora.Encryption.add_password(c, s["password"], s["label"])

      "add_key" ->
        Sources.queue_ids(sources, [id(s["id"])])
        queue_key(sources, s)
        Amqhora.Encryption.add_key(c, hex(s["raw_key"]), s["label"])

      "unlock" ->
        if s["password"] != nil,
          do: Amqhora.Encryption.unlock(c, s["password"]),
          else: Amqhora.Encryption.unlock_with_key(c, hex(s["raw_key"]))

      "lock" ->
        Amqhora.Encryption.lock(c)

      "remove_key" ->
        Amqhora.Encryption.remove_key(c, id(s["id"]))

      "seal" ->
        Amqhora.Encryption.seal(c, id(s["id"]))

      "rekey" ->
        Sources.queue_ids(sources, [id(s["id"])])
        queue_key(sources, s)

        if s["password"] != nil,
          do: Amqhora.Encryption.rekey_with_password(c, s["password"], s["label"]),
          else: Amqhora.Encryption.rekey_with_key(c, hex(s["raw_key"]), s["label"])

      "import" ->
        Sources.queue_ids(sources, Enum.map(s["new_ids"], &id/1), true)
        import_step(c, s)

      "export" ->
        export_step(c, s)

      other ->
        {:result, "unsupported op #{other}"}
    end
  end

  # --- exchange.json ---

  defp next_archive(format) do
    n = Process.get(:amqhora_archives) + 1
    Process.put(:amqhora_archives, n)
    Path.join(Process.get(:amqhora_case_dir), "archive-#{n}.#{format}")
  end

  # writes the step's archive to a file (or takes the last export) and imports it
  defp import_step(c, s) do
    format = s["format"]

    path =
      cond do
        s["archive"] == nil ->
          Process.get(:amqhora_last_export)

        format == "folder" ->
          path = next_archive("folder")
          make_folder(path, s["archive"])
          path

        format == "zip" ->
          path = next_archive("zip")
          File.write!(path, hex(s["archive"]))
          path

        format == "sqlar" ->
          path = next_archive("sqlar")
          {:ok, conn} = Exqlite.Sqlite3.open(path)

          try do
            for q <- s["archive"], do: :ok = Exqlite.Sqlite3.execute(conn, q)
          after
            Exqlite.Sqlite3.close(conn)
          end

          path
      end

    sealing =
      case s["sealing"] do
        nil -> :like_current
        "like_current" -> :like_current
        "sealed" -> :sealed
        "plain" -> :plain
      end

    opts = [
      sealed: s["sealed"] == true,
      update_existing: s["update_existing"] == true,
      sealing: sealing,
      comment: s["comment"],
      author: s["created_by"]
    ]

    opts = if s["media_type"], do: opts ++ [media_type_of: fn _ -> s["media_type"] end], else: opts

    case Amqhora.Exchange.import_from(c, path, String.to_existing_atom(format), id(s["into"]), opts) do
      {:ok, files} -> if files == s["files"], do: :ok, else: {:result, "imported #{files} files, want #{s["files"]}"}
      error -> error
    end
  end

  # the folder an import step describes: its entries in order
  defp make_folder(path, entries) do
    File.mkdir!(path)

    for e <- entries do
      at = Path.join(path, e["path"])

      cond do
        e["folder"] -> File.mkdir!(at)
        e["link"] != nil -> File.ln_s!(e["link"], at)
        true -> File.write!(at, e["content"])
      end
    end
  end

  # exports, compares the entries of the archive with the step's, and checks
  # that a failed export leaves nothing behind
  defp export_step(c, s) do
    format = s["format"]
    path = next_archive(format)

    case Amqhora.Exchange.export_to(c, path, String.to_existing_atom(format), id(s["from"])) do
      {:ok, files} ->
        Process.put(:amqhora_last_export, path)

        cond do
          files != s["files"] ->
            {:result, "exported #{files} files, want #{s["files"]}"}

          s["entries"] == nil ->
            :ok

          true ->
            got = if format == "zip", do: zip_entries(File.read!(path)), else: sqlar_entries(path)
            compare_entries(got, s["entries"])
        end

      error ->
        if match?({:ok, _}, File.lstat(path)), do: throw({:fail, "a failed export left #{path} behind"})
        error
    end
  end

  defp compare_entries(got, want) when length(got) != length(want),
    do: {:result, "#{length(got)} entries, want #{length(want)}: #{inspect(got)}"}

  defp compare_entries(got, want) do
    Enum.zip(got, want)
    |> Enum.with_index(1)
    |> Enum.find_value(:ok, fn {{g, w}, i} ->
      Enum.find_value(w, fn {k, v} ->
        if v != nil and to_string(g[k]) != to_string(v),
          do: {:result, "entry #{i} (#{g["name"]}): #{k} is #{inspect(g[k])}, want #{inspect(v)}"}
      end)
    end)
  end

  # the records of a ZIP file's central directory (no comment, no ZIP64); a
  # name that is not plain ASCII must have the UTF-8 flag
  defp zip_entries(zip) do
    end_at = byte_size(zip) - 22

    <<_::binary-size(^end_at), 0x06054B50::little-32, _::binary-size(6), count::little-16, _::32, at::little-32, _::16>> =
      zip

    zip_records(zip, at, count, [])
  end

  defp zip_records(_zip, _at, 0, acc), do: Enum.reverse(acc)

  defp zip_records(zip, at, n, acc) do
    <<_::binary-size(^at), 0x02014B50::little-32, _::32, flags::little-16, _method::16, time::little-16,
      date::little-16, crc::little-32, _compressed::32, size::little-32, name_length::little-16,
      extra_length::little-16, comment_length::little-16, _::binary-size(12), name::binary-size(name_length),
      extra::binary-size(extra_length), _::binary>> = zip

    if Enum.any?(:binary.bin_to_list(name), &(&1 >= 0x80)) and Bitwise.band(flags, 0x800) == 0,
      do: throw({:fail, "#{inspect(name)} lacks the UTF-8 flag"})

    entry = %{
      "name" => name,
      "folder" => String.ends_with?(name, "/"),
      "size" => size,
      "crc32" => crc,
      "dos_date" => date,
      "dos_time" => time,
      "unix_time" => unix_time(extra)
    }

    zip_records(zip, at + 46 + name_length + extra_length + comment_length, n - 1, [entry | acc])
  end

  defp unix_time(<<0x5455::little-16, size::little-16, rest::binary>>) when size >= 5 do
    <<_flags, t::little-32, _::binary>> = rest
    t
  end

  defp unix_time(<<_::16, size::little-16, rest::binary>>) do
    skip = min(size, byte_size(rest))
    unix_time(binary_part(rest, skip, byte_size(rest) - skip))
  end

  defp unix_time(_), do: nil

  defp sqlar_entries(path) do
    {:ok, conn} = Exqlite.Sqlite3.open(path, mode: [:readonly])

    try do
      {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "SELECT name, mode, mtime, sz FROM sqlar ORDER BY name")
      {:ok, rows} = Exqlite.Sqlite3.fetch_all(conn, stmt)
      Exqlite.Sqlite3.release(conn, stmt)

      for [name, mode, mtime, size] <- rows do
        %{"name" => name, "folder" => Bitwise.band(mode, 0xF000) == 0x4000, "size" => size, "mtime" => mtime}
      end
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp hex(text), do: Base.decode16!(text, case: :mixed)

  # compares the set of hits, sorted by node ID
  defp search(c, s) do
    case Amqhora.Search.query(c, s["query"], s["limit"]) do
      {:ok, hits} ->
        got =
          hits
          |> Enum.map(fn h ->
            %{"id" => ID.hex(h.node), "version_id" => h.version && ID.hex(h.version), "path" => h.path}
          end)
          |> Enum.sort_by(& &1["id"])

        want = Enum.sort_by(s["hits"] || [], & &1["id"])
        if got == want, do: :ok, else: {:result, "hits #{inspect(got)}, not #{inspect(want)}"}

      error ->
        error
    end
  end

  # the step's Ed25519 key; its public key must be the one the step names
  defp test_key(s) do
    private = hex(s["private_key"])
    if Amqhora.Crypto.ed25519_public(private) != hex(s["public_key"]), do: raise("the test key does not match")
    private
  end

  # the row of a seal_value or open_value: the primary key, in its order
  defp row(s) do
    Enum.map(s["row"], fn
      %{"integer" => i} -> String.to_integer(i)
      %{"text" => t} -> t
      %{"blob" => b} -> {:blob, hex(b)}
    end)
  end

  # opens, for the step's place, the value the step's query gives
  defp open_value(c, s) do
    Amqhora.Encryption.open_value(c, s["table"], s["column"], row(s), value_sql(s["sql"], nil))
  end

  # runs a statement that stores the sealed value, or one that reads it, on
  # a connection of its own; returns the first column
  defp value_sql(statement, sealed) do
    {:ok, conn} = Exqlite.Sqlite3.open(Process.get(:amqhora_case_path))

    try do
      {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, statement)
      if sealed, do: Exqlite.Sqlite3.bind_blob(stmt, 1, sealed)

      result = Exqlite.Sqlite3.step(conn, stmt)
      # a statement kept open would keep its lock on the file
      Exqlite.Sqlite3.release(conn, stmt)

      case result do
        {:row, [value]} -> value
        :done -> nil
      end
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  # SQL that another program runs on the container's file between two steps
  defp sql_step(statement) do
    {:ok, conn} = Exqlite.Sqlite3.open(Process.get(:amqhora_case_path))

    try do
      case Exqlite.Sqlite3.execute(conn, statement) do
        :ok -> :ok
        {:error, reason} -> raise "sql step #{statement}: #{reason}"
      end
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  # the data key and its key_id the random source returns first
  defp queue_key(sources, %{"data_key" => key, "key_id" => key_id}) when key != nil,
    do: Sources.queue_random(sources, [hex(key), hex(key_id)])

  defp queue_key(_sources, _s), do: :ok

  defp content(%{"pieces" => pieces}) when is_list(pieces), do: {:stream, pieces}
  defp content(s), do: s["content"]

  defp version_options(s) do
    sealing =
      case s["sealing"] do
        nil -> :like_current
        "like_current" -> :like_current
        "sealed" -> :sealed
        "plain" -> :plain
      end

    [comment: s["comment"], author: s["created_by"], sealing: sealing]
  end

  defp read_range(c, s) do
    opts = [start: s["start"], end: s["end"]]
    opts = if s["version_id"], do: [version: id(s["version_id"])] ++ opts, else: opts

    result =
      try do
        Amqhora.read_range(c, id(s["id"]), opts)
      rescue
        e in ArgumentError -> {:error, {:argument, e}}
      end

    case result do
      {:ok, bytes} ->
        if Base.encode16(bytes, case: :lower) == s["bytes"],
          do: :ok,
          else: {:result, "read #{Base.encode16(bytes, case: :lower)}, not #{s["bytes"]}"}

      other ->
        other
    end
  end
end

defmodule Amqhora.FaultsTest do
  # Every statement of an operation failing in turn (Go's
  # faults_internal_test.go, TypeScript's robustness.test.ts): the
  # operation fails, nothing changes, no transaction stays open, and the
  # same operation succeeds afterwards. Amqhora.DB lets a statement fail by
  # a function under :amqhora_fault in the container's process.
  # Runs on its own, after the other modules: its tests do thousands of
  # SQLite calls each, and exqlite runs every call on a dirty scheduler, so
  # beside the other modules on a busy machine they starved past ExUnit's
  # 60 seconds.
  use ExUnit.Case, async: false

  alias Amqhora.{Container, Encryption, Extensions, ID, Maintenance, NodeProperties, Previews}
  alias Amqhora.{Properties, Signatures, Testing, Trash}

  @root ID.root()
  @png <<0x89, "PNG\r\n", 0x1A, "\n", "image">>
  @seed :binary.copy(<<7>>, 32)

  defp fixture do
    {:ok, c} = Testing.create(":memory:", chunk_size: 4, argon2: {8, 1})
    {:ok, _} = Encryption.add_password(c, "pw", "main")
    docs = Amqhora.create_folder!(c, @root, "Docs")
    a = Amqhora.create_file!(c, docs, "a.txt")
    v1 = Amqhora.write!(c, a, "first version", media_type: "text/plain")
    v2 = Amqhora.write!(c, a, "second version, longer", comment: "c", author: "me")
    b = Amqhora.create_file!(c, @root, "b.txt", content: "bee")

    sealed =
      Amqhora.create_file!(c, docs, "secret.txt", sealed_name: true, content: "sealed content", sealing: :sealed)

    gone = Amqhora.create_file!(c, @root, "gone.txt", content: "gone")
    :ok = Trash.delete!(c, gone)
    :ok = NodeProperties.set!(c, b, "color", "blue")
    :ok = Properties.set!(c, "title", "faults")
    :ok = Container.run!(c, &Amqhora.DB.exec!(&1.conn, "CREATE TABLE x_t (v TEXT)"))
    %{c: c, docs: docs, a: a, b: b, sealed: sealed, gone: gone, v1: v1, v2: v2}
  end

  defp pieces(text),
    do:
      for(<<p::binary-size(3) <- text>>, do: p) ++
        [binary_part(text, div(byte_size(text), 3) * 3, rem(byte_size(text), 3))]

  # quoted: a list of {name, function} whose functions each test unquotes
  ops =
    quote do
      [
        {"create_folder", &Amqhora.create_folder(&1.c, &1.docs, "new")},
        {"create_folder with a sealed name", &Amqhora.create_folder(&1.c, &1.docs, "new", sealed_name: true)},
        {"create_file", &Amqhora.create_file(&1.c, &1.docs, "new")},
        {"create_file with content", &Amqhora.create_file(&1.c, &1.docs, "new", content: "new content")},
        {"create_file streamed", &Amqhora.create_file(&1.c, &1.docs, "new", content: {:stream, ["new ", "content"]})},
        {"write with a transaction",
         fn f ->
           Amqhora.write(f.c, f.a, "third version",
             transaction: fn tx ->
               {:ok, 1} = Amqhora.WriteTx.execute(tx, "INSERT INTO x_t VALUES (?)", ["x"])
               :ok = Amqhora.WriteTx.set_keep_copies(tx, f.a, 1)
             end
           )
         end},
        {"write streamed, sealed", &Amqhora.write(&1.c, &1.sealed, {:stream, ["new ", "sealed content"]})},
        {"write streamed, sealing", &Amqhora.write(&1.c, &1.a, {:stream, pieces("sealed now")}, sealing: :sealed)},
        {"set_head", &Amqhora.set_head(&1.c, &1.a, &1.v1)},
        {"revert", &Amqhora.revert(&1.c, &1.a, &1.v1, comment: "back")},
        {"revert, sealing", &Amqhora.revert(&1.c, &1.a, &1.v1, sealing: :sealed)},
        {"rename", &Amqhora.rename(&1.c, &1.b, "c.txt")},
        {"rename a sealed name", &Amqhora.rename(&1.c, &1.sealed, "still secret.txt")},
        {"move", &Amqhora.move(&1.c, &1.b, &1.docs)},
        {"move_as", &Amqhora.move_as(&1.c, &1.b, &1.docs, "c.txt")},
        {"copy", &Amqhora.copy(&1.c, &1.docs, @root, "Docs copy")},
        {"set_writable", &Amqhora.set_writable(&1.c, &1.b, false)},
        {"set_deletable", &Amqhora.set_deletable(&1.c, &1.b, false)},
        {"set_keep_copies", &Amqhora.set_keep_copies(&1.c, &1.a, 0)},
        {"trash delete", &Trash.delete(&1.c, &1.docs)},
        {"trash restore_as", &Trash.restore_as(&1.c, &1.gone, "back.txt")},
        {"trash delete_version", &Trash.delete_version(&1.c, &1.a, &1.v1)},
        {"trash purge", &Trash.purge(&1.c, &1.gone)},
        {"trash empty", &Trash.empty(&1.c)},
        {"collect_garbage", &Maintenance.collect_garbage(&1.c)},
        {"repair", &Maintenance.repair(&1.c, content: true)},
        {"properties set", &Properties.set(&1.c, "title", "other")},
        {"properties remove", &Properties.remove(&1.c, "title")},
        {"node properties set", &NodeProperties.set(&1.c, &1.b, "color", "red")},
        {"node properties remove", &NodeProperties.remove(&1.c, &1.b, "color")},
        {"extensions register", &Extensions.register(&1.c, "x_t", "a table")},
        {"previews set", &Previews.set(&1.c, &1.sealed, @png, 64)},
        {"sign_version", &Signatures.sign_version(&1.c, &1.a, &1.v2, @seed, "me")},
        {"add_password", &Encryption.add_password(&1.c, "second")},
        {"seal", &Encryption.seal(&1.c, @root)},
        {"rekey", &Encryption.rekey_with_password(&1.c, "new")},
        {"search", &Amqhora.Search.query(&1.c, "version", 10)},
        {"node_at", &Amqhora.node_at(&1.c, "Docs/secret.txt")},
        {"path_of", &Amqhora.path_of(&1.c, &1.sealed)},
        {"all_children", &Amqhora.all_children(&1.c, @root)},
        {"versions", &Amqhora.versions(&1.c, &1.a)},
        {"read_version", &Amqhora.read_version(&1.c, &1.a, &1.v1)},
        {"read sealed", &Amqhora.read(&1.c, &1.sealed)},
        {"stream", fn f -> with {:ok, s} <- Amqhora.stream(f.c, f.a), do: {:ok, Enum.join(s)} end},
        {"trash contains?", &Trash.contains?(&1.c, &1.a)},
        {"role", &Amqhora.role(&1.c, &1.a)},
        {"read_transaction",
         fn f -> Amqhora.read_transaction(f.c, fn -> {Amqhora.node!(f.c, f.a), Amqhora.read!(f.c, f.b)} end) end},
        {"the canonical dump", &Testing.dump(&1.c)},
        {"import from a ZIP file", &Amqhora.Exchange.import_from(&1.c, archive(), :zip, &1.docs, sealed: true)},
        {"import updating what exists",
         &Amqhora.Exchange.import_from(&1.c, archive(), :zip, @root, update_existing: true)},
        {"merge", &Amqhora.merge(&1.c, edited_copy(&1))}
      ]
    end

  defp tmp_path(name) do
    path = Path.join(System.tmp_dir!(), "amqhora-faults-#{System.unique_integer([:positive])}-#{name}")
    on_exit(fn -> File.rm(path) end)
    path
  end

  # a ZIP file with b.txt, a folder and a file in it, made by another container
  defp archive do
    path = tmp_path("a.zip")
    {:ok, o} = Amqhora.create(":memory:")
    d = Amqhora.create_folder!(o, @root, "In")
    Amqhora.create_file!(o, d, "x.txt", content: "x content")
    Amqhora.create_file!(o, @root, "b.txt", content: "new bee")
    Amqhora.Exchange.export_to!(o, path, :zip)
    Amqhora.close(o)
    path
  end

  # a copy of the fixture's container, edited apart from it
  defp edited_copy(f) do
    path = tmp_path("copy.amqhora")
    :ok = Testing.vacuum_into(f.c, path)
    {:ok, o} = Testing.open(path, argon2: {8, 1})
    :ok = Encryption.unlock(o, "pw")
    Amqhora.write!(o, f.a, "edited in the copy")
    Amqhora.rename!(o, f.b, "renamed.txt")
    Amqhora.create_folder!(o, f.docs, "new")
    :ok = Trash.restore!(o, f.gone)
    o
  end

  # makes statement at (counted from 1) fail; the failed statement goes to failed
  defp fail_at(c, at) do
    me = self()
    counter = :counters.new(1, [])

    Container.run!(c, fn _ ->
      Process.put(:amqhora_fault, fn sql ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) == at do
          send(me, {:failed, sql})
          true
        else
          false
        end
      end)
    end)
  end

  defp no_faults(c), do: Container.run!(c, fn _ -> Process.delete(:amqhora_fault) end)

  defp failed?({:error, _}), do: true
  defp failed?(_), do: false

  defp outcome(op, f) do
    op.(f)
  rescue
    e -> {:error, e}
  end

  for {name, op} <- ops do
    test "every failing statement of #{name} changes nothing, and it succeeds afterwards" do
      run(unquote(op), 1, 0)
    end
  end

  defp run(op, at, tolerated) do
    f = fixture()
    {:ok, before} = Testing.raw_dump(f.c)
    fail_at(f.c, at)
    result = outcome(op, f)
    no_faults(f.c)

    receive do
      {:failed, sql} ->
        if failed?(result) do
          assert {:ok, :idle} == Container.run!(f.c, &Exqlite.Sqlite3.transaction_status(&1.conn)),
                 "statement #{at} (#{sql}): a transaction is still open"

          assert {:ok, before} == Testing.raw_dump(f.c),
                 "statement #{at} failed (#{sql}): #{inspect(result)}, and the container changed"

          again = outcome(op, f)
          refute failed?(again), "after statement #{at} (#{sql}) failed, the operation fails again: #{inspect(again)}"
          Amqhora.close(f.c)
          run(op, at + 1, tolerated)
        else
          # a statement whose failure does not matter
          Amqhora.close(f.c)
          run(op, at + 1, tolerated + 1)
        end
    after
      0 ->
        refute failed?(result), inspect(result)
        assert at > 1
        assert tolerated < at - 1, "no failing statement made the operation fail"
        Amqhora.close(f.c)
    end
  end
end

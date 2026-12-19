defmodule Amqhora.StreamWriteTest do
  # Writing content from a stream, a file or an IO device without holding
  # it in memory (ported from the Go library's streaming_test.go): the
  # checks run before the first piece is read and again when the version
  # is made; the content is staged in between.
  use ExUnit.Case, async: true

  alias Amqhora.{Container, Encryption, ID, Testing}

  @root ID.root()
  @text "The quick brown fox jumps over the lazy dog, twice: the quick brown fox."

  defp container(opts \\ []) do
    {:ok, c} = Testing.create(":memory:", Keyword.merge([chunk_size: 4, argon2: {8, 1}], opts))
    c
  end

  # pieces of every size, also empty ones and single bytes
  defp pieces(text) when byte_size(text) < 10, do: [text]

  defp pieces(text) do
    <<a::binary-1, b::binary-9, rest::binary>> = text
    [a, b, ""] ++ for(<<byte <- rest>>, do: <<byte>>)
  end

  # an enumerable that fails the test once it is read
  defp unreadable do
    Stream.resource(fn -> flunk("the source was read") end, fn _ -> {:halt, nil} end, fn _ -> :ok end)
  end

  # the text, running change after the first piece is read
  defp meddler(text, change) do
    Stream.transform(pieces(text), false, fn piece, done ->
      if not done, do: change.()
      {[piece], true}
    end)
  end

  defp staged_rows(c) do
    Container.run!(c, fn st ->
      case Amqhora.DB.one!(st.conn, "SELECT count(*) FROM temp.sqlite_schema WHERE name = 'amqhora_stage'") do
        [0] -> 0
        [1] -> Amqhora.DB.value!(st.conn, "SELECT count(*) FROM temp.amqhora_stage")
      end
    end)
  end

  defp blobs(c), do: length(elem(Testing.dump(c), 1)["blobs"])

  defp hash(c, vid), do: elem(Amqhora.version(c, vid), 1).hash

  test "a streamed write stores what a write from memory stores" do
    c = container()
    {:ok, a} = Amqhora.create_file(c, @root, "a")
    {:ok, b} = Amqhora.create_file(c, @root, "b")
    {:ok, va} = Amqhora.write(c, a, @text, media_type: "text/plain", comment: "c")
    {:ok, vb} = Amqhora.write(c, b, {:stream, pieces(@text)}, media_type: "text/plain", comment: "c")
    assert hash(c, va) == hash(c, vb)
    assert Amqhora.read(c, b) == {:ok, @text}
    assert blobs(c) == 1
    # new content in its own blob, chunked as a write from memory chunks it
    {:ok, other} = Amqhora.write(c, a, {:stream, ["streamed content"]})
    assert Amqhora.read_version(c, a, other) == {:ok, "streamed content"}
    assert {:ok, [_, _, _, _]} = Amqhora.stream(c, a) |> then(fn {:ok, s} -> {:ok, Enum.to_list(s)} end)
    {:ok, e} = Amqhora.create_file(c, @root, "e")
    {:ok, empty} = Amqhora.write(c, e, {:stream, []}, media_type: "text/plain")
    assert {:ok, %{size: 0}} = Amqhora.version(c, empty)
    # iodata pieces
    {:ok, io} = Amqhora.write(c, e, {:stream, [["ab", ?c], "d"]})
    assert Amqhora.read_version(c, e, io) == {:ok, "abcd"}
    assert staged_rows(c) == 0
  end

  test "an error of the source fails the write, which writes nothing" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    source = Stream.concat(["abcdefgh"], Stream.map([1], fn _ -> raise "broken" end))
    assert_raise RuntimeError, "broken", fn -> Amqhora.write(c, f, {:stream, source}) end
    assert {:ok, []} = Amqhora.versions(c, f)
    assert staged_rows(c) == 0
    assert_raise ArgumentError, fn -> Amqhora.write(c, f, {:stream, [:nope]}) end
    assert_raise ArgumentError, fn -> Amqhora.write(c, f, :nope) end
    assert {:ok, []} = Amqhora.versions(c, f)
  end

  test "an error of this library from the source is returned as it is" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    {:error, not_found} = Amqhora.node(c, ID.parse!("01000000000000000000000000000000"))

    for e <- [not_found, %Amqhora.ContentChangedError{}] do
      source = Stream.concat(["abcdefgh"], Stream.map([1], fn _ -> raise e end))
      assert Amqhora.write(c, f, {:stream, source}) == {:error, e}
      assert Amqhora.create_file(c, @root, "b", content: {:stream, source}) == {:error, e}
    end

    # a stream of this library whose content went
    {:ok, g} = Amqhora.create_file(c, @root, "c", content: @text)
    {:ok, s} = Amqhora.stream(c, g)
    {:ok, _} = Encryption.add_password(c, "pw")
    :ok = Encryption.seal(c, g)
    assert {:error, %Amqhora.ContentChangedError{}} = Amqhora.write(c, f, {:stream, s})
    assert {:ok, []} = Amqhora.versions(c, f)
    assert {:ok, [_, _]} = Amqhora.children(c, @root)
  end

  test "the checks run before the source is read" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    :ok = Amqhora.set_writable(c, f, false)
    assert {:error, %{code: :not_writable}} = Amqhora.write(c, f, {:stream, unreadable()})
    assert {:error, %{code: :invalid_media_type}} = Amqhora.write(c, f, {:stream, unreadable()}, media_type: "nope")
    assert {:error, %{code: :not_writable}} = Amqhora.write(c, f, {:stream, unreadable()}, sealing: :sealed)
    {:ok, g} = Amqhora.create_file(c, @root, "g")
    assert {:error, %{code: :not_encrypted}} = Amqhora.write(c, g, {:stream, unreadable()}, sealing: :sealed)

    assert {:error, %{code: :not_found}} =
             Amqhora.write(c, ID.parse!("01000000000000000000000000000000"), {:file, "/nonexistent"})

    assert staged_rows(c) == 0
  end

  test "the checks run again when the version is made" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    source = meddler(@text, fn -> :ok = Amqhora.set_writable(c, f, false) end)
    assert {:error, %{code: :not_writable}} = Amqhora.write(c, f, {:stream, source})
    assert {:ok, []} = Amqhora.versions(c, f)
    assert blobs(c) == 0
    assert staged_rows(c) == 0
  end

  test "sealed content streams both ways, and a lock while staging fails the write" do
    c = container()
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    {:ok, _} = Amqhora.write(c, f, {:stream, pieces(@text)}, sealing: :sealed)
    assert {:ok, %{sealed: true}} = Amqhora.node(c, f) |> then(fn {:ok, n} -> Amqhora.version(c, n.head) end)
    assert Amqhora.read_range(c, f, start: 2, end: 6) == {:ok, binary_part(@text, 2, 4)}
    assert Amqhora.read(c, f) == {:ok, @text}
    # staged sealed with a throw-away key: no plain chunk in the temporary table
    :ok = Encryption.lock(c)
    assert {:error, %{code: :locked}} = Amqhora.write(c, f, {:stream, unreadable()}, sealing: :sealed)
    assert {:error, %{code: :locked}} = Amqhora.write(c, f, {:stream, unreadable()})
    :ok = Encryption.unlock(c, "pw")
    source = meddler(@text, fn -> :ok = Encryption.lock(c) end)
    assert {:error, %{code: :locked}} = Amqhora.write(c, f, {:stream, source}, sealing: :sealed)
    # locked and unlocked again with the same key: the write goes through
    :ok = Encryption.unlock(c, "pw")

    source =
      meddler(@text, fn ->
        :ok = Encryption.lock(c)
        :ok = Encryption.unlock(c, "pw")
      end)

    {:ok, v} = Amqhora.write(c, f, {:stream, source}, sealing: :sealed)
    assert Amqhora.read_version(c, f, v) == {:ok, @text}
    assert staged_rows(c) == 0
  end

  test "staged sealed chunks are not the plain content" do
    c = container()
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    me = self()

    source =
      Stream.transform(["abcd", "efgh"], 0, fn piece, n ->
        if n == 1 do
          rows = Container.run!(c, &Amqhora.DB.all!(&1.conn, "SELECT data FROM temp.amqhora_stage"))
          send(me, {:staged, rows})
        end

        {[piece], n + 1}
      end)

    {:ok, _} = Amqhora.write(c, f, {:stream, source}, sealing: :sealed)
    assert_received {:staged, [[data]]}
    assert byte_size(data) == 4 + 16
    refute data =~ "abcd"
  end

  test "a data key that changed while staging is LOCKED, before VERSION_TOO_LONG" do
    path = Path.join(System.tmp_dir!(), "amqhora-stream-#{System.unique_integer([:positive])}.amqhora")
    on_exit(fn -> File.rm(path) end)
    {:ok, c} = Testing.create(path, chunk_size: 4, argon2: {8, 1})
    {:ok, _} = Encryption.add_password(c, "pw")
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    {:ok, v} = Amqhora.write(c, f, "x", sealing: :sealed)
    {:ok, db} = Amqhora.open_app_connection(c)

    source =
      meddler("y", fn ->
        {:ok, _} = Encryption.rekey_with_password(c, "pw2")
        {:ok, stmt} = Exqlite.Sqlite3.prepare(db, "UPDATE versions SET version = ? WHERE id = ?")
        :ok = Exqlite.Sqlite3.bind(stmt, [String.duplicate("1.", 127) <> "9", {:blob, v}])
        :done = Exqlite.Sqlite3.step(db, stmt)
        :ok = Exqlite.Sqlite3.release(db, stmt)
      end)

    assert {:error, %{code: :locked}} = Amqhora.write(c, f, {:stream, source}, sealing: :sealed)
    assert {:error, %{code: :version_too_long}} = Amqhora.write(c, f, {:stream, ["y"]}, sealing: :sealed)
    :ok = Exqlite.Sqlite3.close(db)
    :ok = Amqhora.close(c)
  end

  defp counting_random do
    counter = :counters.new(1, [])

    random = fn n ->
      :counters.add(counter, 1, n)
      :binary.copy(<<7>>, n)
    end

    {random, fn -> :counters.get(counter, 1) end}
  end

  test "a streamed write draws the random bytes a write from memory draws" do
    drawn =
      for content <- [@text, {:stream, pieces(@text)}] do
        {random, count} = counting_random()
        ids = :counters.new(1, [])

        next_id = fn ->
          :counters.add(ids, 1, 1)
          <<1::64, :counters.get(ids, 1)::64>>
        end

        c = container(random: random, clock: fn -> 1_700_000_000_000 end, ids: next_id)
        {:ok, _} = Encryption.add_password(c, "pw")
        {:ok, f} = Amqhora.create_file(c, @root, "a")
        before = count.()
        {:ok, _} = Amqhora.write(c, f, content, sealing: :sealed)
        assert Amqhora.read(c, f) == {:ok, @text}
        {:ok, g} = Amqhora.create_file(c, @root, "s", content: content, sealed_name: true, sealing: :sealed)
        assert Amqhora.read(c, g) == {:ok, @text}
        {count.() - before, elem(Testing.dump(c), 1)}
      end

    assert [{n, dump}, {n, dump}] = drawn
    assert n > 0
  end

  test "a streamed create_file stores what create_file from memory stores" do
    c = container()
    {:ok, a} = Amqhora.create_file(c, @root, "a", content: @text, media_type: "text/plain")

    {:ok, b} =
      Amqhora.create_file(c, @root, "b", content: {:stream, pieces(@text)}, media_type: "text/plain", comment: "c")

    {:ok, nb} = Amqhora.node(c, b)
    {:ok, na} = Amqhora.node(c, a)
    assert {:ok, %{version: "1", comment: "c"}} = Amqhora.version(c, nb.head)
    assert hash(c, na.head) == hash(c, nb.head)
    assert Amqhora.read(c, b) == {:ok, @text}
    assert blobs(c) == 1
    # the checks of create_file run before the first piece is read
    assert {:error, %{code: :name_taken}} = Amqhora.create_file(c, @root, "a", content: {:stream, unreadable()})

    assert {:error, %{code: :invalid_name}} =
             Amqhora.create_file(c, @root, "", content: {:stream, unreadable()}, media_type: "nope")

    assert {:error, %{code: :invalid_media_type}} =
             Amqhora.create_file(c, @root, "c", content: {:stream, unreadable()}, media_type: "nope")

    assert {:error, %{code: :not_encrypted}} =
             Amqhora.create_file(c, @root, "c", content: {:stream, unreadable()}, sealing: :sealed)

    assert {:ok, [_, _]} = Amqhora.children(c, @root)
  end

  test "a streamed create_file whose source fails leaves no file" do
    c = container()
    source = Stream.concat([@text], Stream.map([1], fn _ -> raise "broken" end))
    assert_raise RuntimeError, fn -> Amqhora.create_file(c, @root, "a", content: {:stream, source}) end
    {:ok, dump} = Testing.dump(c)
    assert {length(dump["nodes"]), length(dump["blobs"])} == {1, 0}
    # the name is still free
    {:ok, _} = Amqhora.create_file(c, @root, "a", content: {:stream, pieces(@text)})
  end

  test "a streamed create_file checks again when the file is made" do
    c = container()
    source = meddler(@text, fn -> {:ok, _} = Amqhora.create_file(c, @root, "a") end)
    assert {:error, %{code: :name_taken}} = Amqhora.create_file(c, @root, "a", content: {:stream, source})
    assert blobs(c) == 0
    assert staged_rows(c) == 0
  end

  test "content from a file and from an IO device" do
    path = Path.join(System.tmp_dir!(), "amqhora-source-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, @text)
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a", content: {:file, path}, media_type: "text/plain")
    assert Amqhora.read(c, f) == {:ok, @text}
    {:ok, io} = StringIO.open("from a device")
    {:ok, _} = Amqhora.write(c, f, {:io, io})
    assert Amqhora.read(c, f) == {:ok, "from a device"}
    {:ok, dev} = File.open(path, [:read, :binary])
    {:ok, _} = Amqhora.write(c, f, {:io, dev})
    File.close(dev)
    assert Amqhora.read(c, f) == {:ok, @text}
    # a file that cannot be read: after the checks, with File.Error
    assert {:error, %File.Error{}} = Amqhora.write(c, f, {:file, path <> ".missing"})
    assert {:error, %{code: :not_a_file}} = Amqhora.write(c, @root, {:file, path <> ".missing"})
    assert {:ok, [_, _, _]} = Amqhora.versions(c, f)
  end

  test "a streamed write with a transaction callback" do
    c = container()
    :ok = Container.run!(c, &Amqhora.DB.exec!(&1.conn, "CREATE TABLE x_log (v BLOB)"))
    :ok = Amqhora.Extensions.register(c, "x_log", "log")
    {:ok, f} = Amqhora.create_file(c, @root, "a")

    {:ok, v} =
      Amqhora.write(c, f, {:stream, pieces(@text)},
        transaction: fn tx ->
          {:ok, 1} = Amqhora.WriteTx.execute(tx, "INSERT INTO x_log VALUES (?)", [{:blob, tx.version}])
        end
      )

    assert Container.run!(c, &Amqhora.DB.all!(&1.conn, "SELECT v FROM x_log")) == [[v]]
    assert {:error, :no} = Amqhora.write(c, f, {:stream, ["x"]}, transaction: fn _ -> {:error, :no} end)
    assert {:ok, [_]} = Amqhora.versions(c, f)
    assert staged_rows(c) == 0
  end

  test "a read-only container refuses a streamed write before its checks" do
    path = Path.join(System.tmp_dir!(), "amqhora-ro-#{System.unique_integer([:positive])}.amqhora")
    on_exit(fn -> File.rm(path) end)
    {:ok, c} = Amqhora.create(path)
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    :ok = Amqhora.close(c)
    {:ok, c} = Amqhora.open(path, read_only: true)
    assert {:error, %Amqhora.SQLiteError{}} = Amqhora.write(c, f, {:stream, unreadable()})
    assert {:error, %Amqhora.SQLiteError{}} = Amqhora.write(c, f, {:stream, unreadable()}, media_type: "nope")
    assert {:error, %Amqhora.SQLiteError{}} = Amqhora.create_file(c, @root, "", content: {:stream, unreadable()})
    :ok = Amqhora.close(c)
  end

  test "the staged chunks of a writer that dies are dropped" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        source =
          Stream.transform(["abcd", "efgh", "ijkl"], 0, fn piece, n ->
            if n == 2 do
              send(me, :staging)
              Process.sleep(:infinity)
            end

            {[piece], n + 1}
          end)

        Amqhora.write(c, f, {:stream, source})
      end)

    assert_receive :staging
    assert staged_rows(c) == 2
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    # the container's process learns of it by its own monitor
    assert Enum.any?(1..50, fn _ -> staged_rows(c) == 0 or (Process.sleep(10) && false) end)
  end

  test "a container closed while staging" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a")
    source = meddler(@text, fn -> :ok = Amqhora.close(c) end)
    assert {:error, %Amqhora.ClosedError{}} = Amqhora.write(c, f, {:stream, source})
  end
end

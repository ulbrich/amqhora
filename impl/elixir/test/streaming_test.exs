defmodule Amqhora.StreamingTest do
  # Reading content chunk by chunk (ported from the Go library's tests of
  # OpenReader).
  use ExUnit.Case, async: true

  alias Amqhora.{Encryption, ID, Maintenance}

  @root ID.root()

  defp container do
    {:ok, c} = Amqhora.create(":memory:", chunk_size: 1024)
    c
  end

  defp read_all(stream), do: stream |> Enum.to_list() |> IO.iodata_to_binary()

  test "streams whole content and ranges" do
    c = container()
    content = :crypto.strong_rand_bytes(5000)
    {:ok, f} = Amqhora.create_file(c, @root, "a.bin", content: content)
    {:ok, s} = Amqhora.stream(c, f)
    assert length(Enum.to_list(s)) == 5
    assert read_all(s) == content

    for {start, stop} <- [{0, 0}, {0, 1}, {1023, 1025}, {100, 5000}, {5000, 5000}, {2048, 3072}] do
      {:ok, s} = Amqhora.stream(c, f, start: start, end: stop)
      assert read_all(s) == binary_part(content, start, stop - start)
    end

    {:ok, s} = Amqhora.stream(c, f, start: 4000)
    assert read_all(s) == binary_part(content, 4000, 1000)
    assert_raise ArgumentError, fn -> Amqhora.stream(c, f, start: 5001) end
    assert_raise ArgumentError, fn -> Amqhora.stream(c, f, start: 10, end: 9) end
  end

  test "a file without content streams nothing" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "empty")
    assert {:ok, s} = Amqhora.stream(c, f)
    assert Enum.to_list(s) == []
    assert_raise ArgumentError, fn -> Amqhora.stream(c, f, start: 1) end
  end

  test "an older version, and errors of the file" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a.txt", content: "one")
    {:ok, [v1]} = Amqhora.versions(c, f) |> then(fn {:ok, vs} -> {:ok, Enum.map(vs, & &1.id)} end)
    {:ok, _} = Amqhora.write(c, f, "two")
    {:ok, s} = Amqhora.stream(c, f, version: v1)
    assert read_all(s) == "one"
    assert {:error, %Amqhora.Error{code: :not_found}} = Amqhora.stream(c, ID.parse!("0102030405060708090a0b0c0d0e0f10"))
  end

  test "sealed content streams while unlocked and stops once locked" do
    c = container()
    {:ok, _} = Encryption.add_password(c, "secret")
    content = :crypto.strong_rand_bytes(3000)
    {:ok, f} = Amqhora.create_file(c, @root, "a.bin", content: content, sealing: :sealed)
    {:ok, s} = Amqhora.stream(c, f)
    assert read_all(s) == content
    # a stream can be enumerated again
    assert read_all(s) == content
    [first | _] = Enum.take(s, 1)
    assert byte_size(first) == 1024
    :ok = Encryption.lock(c)
    assert_raise Amqhora.Error, fn -> Enum.to_list(s) end
    assert {:error, %Amqhora.Error{code: :locked}} = Amqhora.stream(c, f)
  end

  test "content that goes while it is read" do
    c = container()
    {:ok, f} = Amqhora.create_file(c, @root, "a.bin", content: :crypto.strong_rand_bytes(3000))
    {:ok, s} = Amqhora.stream(c, f)
    {:ok, _} = Amqhora.write(c, f, "new")
    :ok = Amqhora.set_keep_copies(c, f, 0)
    :ok = Maintenance.collect_garbage(c)
    assert_raise Amqhora.ContentChangedError, fn -> Enum.to_list(s) end
  end
end

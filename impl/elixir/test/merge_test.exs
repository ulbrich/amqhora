defmodule Amqhora.MergeTest do
  # What merge.json cannot reach: the two container processes, merges in
  # both directions at once, closed copies, and a locked copy taking the
  # other's key.
  use ExUnit.Case, async: true

  alias Amqhora.{Conflict, Encryption, ID, Testing}

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-merge-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp copy_of(c, path) do
    :ok = Testing.vacuum_into(c, path)
    {:ok, copy} = Amqhora.open(path)
    copy
  end

  defp names(c) do
    {:ok, children} = Amqhora.children(c, @root)
    children |> Enum.map(& &1.name) |> Enum.sort()
  end

  test "merges both ways, whichever process comes first", %{dir: dir} do
    {:ok, a} = Amqhora.create(Path.join(dir, "a.amqhora"))
    b = copy_of(a, Path.join(dir, "b.amqhora"))
    {:ok, _} = Amqhora.create_folder(a, @root, "from a")
    {:ok, _} = Amqhora.create_folder(b, @root, "from b")
    assert {:ok, []} = Amqhora.merge(a, b)
    assert {:ok, []} = Amqhora.merge(b, a)
    assert names(a) == ["from a", "from b"]
    assert names(b) == ["from a", "from b"]
  end

  test "merges in opposite directions at the same time do not deadlock", %{dir: dir} do
    {:ok, a} = Amqhora.create(Path.join(dir, "a.amqhora"))
    b = copy_of(a, Path.join(dir, "b.amqhora"))
    {:ok, _} = Amqhora.create_folder(a, @root, "x")
    {:ok, _} = Amqhora.create_folder(b, @root, "x")

    results =
      for _ <- 1..20 do
        [Task.async(fn -> Amqhora.merge(a, b) end), Task.async(fn -> Amqhora.merge(b, a) end)]
      end
      |> List.flatten()
      |> Task.await_many(30_000)

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert names(a) == names(b)
    assert length(names(a)) == 2
  end

  test "a clash of names is a conflict", %{dir: dir} do
    {:ok, a} = Amqhora.create(Path.join(dir, "a.amqhora"))
    b = copy_of(a, Path.join(dir, "b.amqhora"))
    {:ok, _} = Amqhora.create_folder(a, @root, "notes")
    {:ok, id} = Amqhora.create_folder(b, @root, "notes")
    {:ok, conflicts} = Amqhora.merge(a, b)
    assert [%Conflict{kind: :renamed}] = conflicts
    assert names(a) == ["notes", "notes (2)"]
    assert {:ok, %{name: _}} = Amqhora.node(a, id)
  end

  test "merging a container with itself or a closed one", %{dir: dir} do
    {:ok, a} = Amqhora.create(Path.join(dir, "a.amqhora"))
    assert {:ok, []} = Amqhora.merge(a, a)
    b = copy_of(a, Path.join(dir, "b.amqhora"))
    :ok = Amqhora.close(b)
    assert {:error, %Amqhora.ClosedError{}} = Amqhora.merge(a, b)
    assert {:error, %Amqhora.ClosedError{}} = Amqhora.merge(b, a)
    assert {:ok, _} = Amqhora.create_folder(a, @root, "still works")
  end

  test "another container is OTHER_CONTAINER" do
    {:ok, a} = Amqhora.create(":memory:")
    {:ok, b} = Amqhora.create(":memory:")
    assert {:error, %Amqhora.Error{code: :other_container}} = Amqhora.merge(a, b)
  end

  test "a locked copy takes the key of the other", %{dir: dir} do
    {:ok, a} = Amqhora.create(Path.join(dir, "a.amqhora"))
    {:ok, _} = Encryption.add_password(a, "secret")
    {:ok, _} = Amqhora.create_file(a, @root, "plain.txt", content: "hello")
    b = copy_of(a, Path.join(dir, "b.amqhora"))
    {:ok, _} = Amqhora.create_folder(a, @root, "new")
    refute Encryption.unlocked?(b)
    assert {:ok, []} = Amqhora.merge(b, a)
    assert Encryption.unlocked?(b)
    assert names(b) == ["new", "plain.txt"]
  end
end

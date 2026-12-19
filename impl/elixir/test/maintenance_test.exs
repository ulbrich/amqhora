defmodule Amqhora.MaintenanceTest do
  # Repair and compact (ported from the Go library's maintenance tests).
  use ExUnit.Case, async: true

  alias Amqhora.{ID, Maintenance, Problem}

  @root ID.root()

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-maintenance-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{path: Path.join(dir, "c.amqhora")}
  end

  # runs SQL on a plain connection, as another program would
  defp sql!(path, statements) do
    {:ok, conn} = Exqlite.Sqlite3.open(path)

    try do
      for s <- List.wrap(statements), do: :ok = Exqlite.Sqlite3.execute(conn, s)
    after
      Exqlite.Sqlite3.close(conn)
    end
  end

  defp kinds({:ok, problems}), do: Enum.map(problems, & &1.kind)

  test "orphans are found and repaired", %{path: path} do
    {:ok, c} = Amqhora.create(path)

    sql!(path, [
      "INSERT INTO blobs (hash, size) VALUES (x'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 0)",
      "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)"
    ])

    {:ok, [foreign, orphan]} = Maintenance.check(c)
    assert %Problem{kind: :foreign_key} = foreign
    assert orphan.detail == "blob e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    assert {:ok, []} = Maintenance.repair(c)
    assert {:ok, []} = Maintenance.check(c)
  end

  test "damaged content stays after a repair", %{path: path} do
    {:ok, c} = Amqhora.create(path)
    {:ok, _} = Amqhora.create_file(c, @root, "a.txt", content: "hello world")
    sql!(path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB), size = 4 WHERE seq = 0")
    assert kinds(Maintenance.repair(c, content: true)) == [:damaged_content]
    # content: false is the default
    assert kinds(Maintenance.repair(c)) == []
  end

  test "missing optimisation indexes are created again", %{path: path} do
    {:ok, c} = Amqhora.create(path)
    {:ok, f} = Amqhora.create_file(c, @root, "a.txt", content: "hello")
    :ok = Amqhora.close(c)
    sql!(path, ["DROP INDEX nodes_parent", "DROP INDEX nodes_head"])
    {:ok, c} = Amqhora.open(path)
    assert kinds(Maintenance.check(c)) == [:missing_index, :missing_index]
    {:ok, _} = Amqhora.write(c, f, "again")
    assert {:ok, []} = Maintenance.repair(c)
    :ok = Amqhora.close(c)
    {:ok, c} = Amqhora.open(path)
    assert {:ok, []} = Maintenance.check(c)
    Amqhora.close(c)
  end

  test "compact gives space back", %{path: path} do
    {:ok, c} = Amqhora.create(path)
    {:ok, f} = Amqhora.create_file(c, @root, "big.bin", content: :crypto.strong_rand_bytes(200_000))
    :ok = Amqhora.Trash.purge(c, f)
    :ok = Maintenance.collect_garbage(c)
    {:ok, n} = Maintenance.compact(c)
    assert n > 100_000
    assert {:ok, 0} = Maintenance.compact(c)
    assert {:ok, []} = Maintenance.check(c)
  end
end

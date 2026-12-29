defmodule Amqhora.WriteGuardConformanceTest do
  # The runner of conformance/write_guard.json: each statement in the callback
  # of a write, which either runs and commits with the new version or is
  # refused, and then changes nothing, also when the callback ignores the
  # error (conformance/README.md, "write_guard.json").
  use ExUnit.Case, async: true

  alias Amqhora.WriteTx
  alias Exqlite.Sqlite3

  @file_path Path.expand("../../../conformance/write_guard.json", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "amqhora-guard-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # the write's outcome: :ok, or the exception it raised or the error it returned
  defp attempt(c, f, sql, values, ignore) do
    callback = fn tx ->
      try do
        case WriteTx.execute(tx, sql, values) do
          {:error, e} -> if ignore, do: :ok, else: {:error, e}
          _ -> :ok
        end
      rescue
        e -> if ignore, do: :ok, else: reraise(e, __STACKTRACE__)
      end
    end

    try do
      case Amqhora.write(c, f, {:stream, ["x"]}, media_type: "text/plain", transaction: callback) do
        {:ok, _} -> :ok
        other -> other
      end
    rescue
      e -> e
    end
  end

  defp one(app, sql) do
    {:ok, stmt} = Sqlite3.prepare(app, sql)

    try do
      case Sqlite3.step(app, stmt) do
        {:row, [v | _]} -> v
        :done -> nil
      end
    after
      Sqlite3.release(app, stmt)
    end
  end

  test "write_guard.json runs or refuses each statement of the callback", %{dir: dir} do
    doc = @file_path |> File.read!() |> JSON.decode!()
    assert doc["format"] == "amqhora-conformance/1"
    {:ok, c} = Amqhora.create(Path.join(dir, "guard.amqhora"))
    {:ok, app} = Amqhora.open_app_connection(c)

    problems =
      try do
        for s <- doc["setup"], do: :ok = Sqlite3.execute(app, s)
        {:ok, f} = Amqhora.create_file(c, Amqhora.ID.root(), "a")
        :ok = Amqhora.set_keep_copies(c, f, :all)
        {:ok, _} = Amqhora.Search.query(c, "a", 10)

        case_problems =
          Enum.flat_map(doc["cases"], fn tc ->
            what = "#{tc["name"]}: #{inspect(tc["sql"])}"

            if tc["expect"] == "ok" do
              case attempt(c, f, tc["sql"], tc["values"], false) do
                :ok -> []
                other -> ["#{what}: #{inspect(other)}"]
              end
            else
              {:ok, before} = Amqhora.Testing.dump(c)

              Enum.flat_map([false, true], fn ignore ->
                got = attempt(c, f, tc["sql"], tc["values"], ignore)
                {:ok, after_} = Amqhora.Testing.dump(c)

                if(match?(%ArgumentError{}, got), do: [], else: ["#{what} (ignored: #{ignore}): #{inspect(got)}"]) ++
                  if after_ == before, do: [], else: ["#{what} (ignored: #{ignore}) changed the container"]
              end)
            end
          end)

        final_problems =
          Enum.flat_map(doc["final"], fn q ->
            got = one(app, q["sql"])
            if got == q["value"], do: [], else: ["#{q["sql"]}: #{inspect(got)}, want #{q["value"]}"]
          end)

        case_problems ++ final_problems
      after
        Sqlite3.close(app)
        Amqhora.close(c)
      end

    assert problems == [], Enum.join(problems, "\n")
  end
end

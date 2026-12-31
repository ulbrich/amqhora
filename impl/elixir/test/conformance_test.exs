defmodule Amqhora.ConformanceTest do
  # Every case of every file of conformance/ (conformance/README.md); each
  # file must pass in full. AMQHORA_RAW_DUMP_DIR writes the raw dumps that
  # scripts/conformance-cross.sh compares.
  use ExUnit.Case, async: true

  # One test is a whole file of cases (merge.json alone takes 25 seconds),
  # so ExUnit's 60 seconds per test is too tight on a busy machine.
  @moduletag timeout: 300_000

  alias Amqhora.Conformance

  @moduletag timeout: :infinity

  # files whose cases have steps and a final dump
  @step_files ~w(tree.json content.json history.json previews.json signatures.json encryption.json copy.json
                 metadata.json exchange.json values.json)

  for file <- @step_files ++ ["open.json", "crypto.json", "merge.json"] do
    test file do
      run_file(unquote(file))
    end
  end

  defp run_file(file) do
    doc = Conformance.load(file)
    cases = case_list(doc)
    total = length(cases)

    failures =
      cases
      |> Enum.with_index(1)
      |> Task.async_stream(fn {{name, c}, i} -> {name, run_case(file, c, raw_path(file, i))} end,
        timeout: :infinity,
        ordered: true,
        max_concurrency: System.schedulers_online()
      )
      |> Enum.flat_map(fn
        {:ok, {_name, :ok}} -> []
        {:ok, {name, {:error, reason}}} -> [{name, reason}]
      end)

    passed = total - length(failures)
    slice = Path.rootname(file)

    IO.puts("conformance #{slice}: #{passed}/#{total}")
    if failures != [], do: flunk("#{slice}: #{passed}/#{total} pass\n" <> describe_failures(failures, 10))
  end

  defp run_case("open.json", c, _raw_path), do: Conformance.run_open_case(c)

  defp run_case("merge.json", c, raw_path),
    do: Conformance.run_merge_case(c, raw_path && raw_path <> "-a.txt", raw_path && raw_path <> "-b.txt")

  defp run_case("crypto.json", {section, v}, _raw_path), do: Conformance.run_crypto_case(section, v)
  defp run_case(_file, c, raw_path), do: Conformance.run_case(c, raw_path)

  # where case i writes its raw dump, if AMQHORA_RAW_DUMP_DIR is set
  # (scripts/conformance-cross.sh); open.json has none
  defp raw_path(file, i) do
    dir = System.get_env("AMQHORA_RAW_DUMP_DIR")
    slice = Path.rootname(file)

    number = String.pad_leading(Integer.to_string(i), 3, "0")

    cond do
      dir in [nil, ""] -> nil
      file in @step_files -> Path.join(dir, "#{slice}-#{number}.txt")
      # merge.json: the suffix says which copy was merged into
      file == "merge.json" -> Path.join(dir, "merge-#{number}")
      true -> nil
    end
  end

  defp case_list(%{"cases" => cases}), do: Enum.map(cases, &{&1["name"], &1})

  defp case_list(doc) do
    # crypto.json: one case per vector, and one for the section amqhora
    for {key, vectors} <- doc,
        is_list(vectors) or key == "amqhora",
        {v, i} <- Enum.with_index(List.wrap(vectors)),
        do: {"#{key} #{i}", {key, v}}
  end

  defp describe_failures(failures, n) do
    failures
    |> Enum.take(n)
    |> Enum.map_join("\n", fn {name, reason} -> "  #{name}: #{String.slice(reason, 0, 600)}" end)
  end
end

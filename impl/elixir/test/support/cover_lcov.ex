defmodule Amqhora.CoverLcov do
  @moduledoc false
  # The tool of `mix test --cover` (mix.exs, `test_coverage`): Mix's own
  # cover, and, when AMQHORA_LCOV names a file, an LCOV report of the lines
  # of every module, which `make coverage` (scripts/coverage.sh) reads.

  # :cover is in OTP's tools, which Mix loads only for --cover
  @compile {:no_warn_undefined, :cover}

  def start(compile_path, opts) do
    finish = Mix.Tasks.Test.Coverage.start(compile_path, opts)

    fn ->
      if path = System.get_env("AMQHORA_LCOV"), do: write(path, compile_path)
      finish.()
    end
  end

  defp write(path, compile_path) do
    {:result, calls, _} = :cover.analyse(:calls, :line)

    report =
      calls
      |> Enum.reject(fn {{_mod, line}, _} -> line == 0 end)
      |> Enum.group_by(fn {{mod, _}, _} -> source(mod, compile_path) end, fn {{_, line}, n} -> {line, n} end)
      |> Enum.reject(fn {source, _} -> source == nil end)
      |> Enum.sort()
      |> Enum.map(fn {source, lines} ->
        hits =
          lines
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          |> Enum.sort()
          |> Enum.map(fn {line, ns} -> "DA:#{line},#{Enum.sum(ns)}\n" end)

        ["SF:", source, "\n", hits, "end_of_record\n"]
      end)

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, report)
  end

  # the source file of a module, from its BEAM file's compile information
  defp source(mod, compile_path) do
    beam = String.to_charlist(Path.join(compile_path, "#{mod}.beam"))

    case :beam_lib.chunks(beam, [:compile_info]) do
      {:ok, {_, [compile_info: info]}} -> info |> Keyword.get(:source) |> to_string()
      _ -> nil
    end
  end
end

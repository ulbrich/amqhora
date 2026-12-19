#!/bin/sh
# Builds the Elixir benchmark program (protocol: ../README.md): compiles this Mix project and the library of
# ../../impl/elixir, a path dependency, in the prod environment, then writes out/bench, a wrapper that starts the
# BEAM with the compiled code on its path (ERL_LIBS) and runs Bench.main/1, without Mix. The build goes where Mix
# puts it: _build/prod here, or below MIX_BUILD_ROOT or at MIX_BUILD_PATH if one is set. The library's NIF and
# SQLite extension need a C compiler.
set -eu
cd "$(dirname "$0")"
command -v mix >/dev/null 2>&1 || { echo "mix is missing" >&2; exit 3; }
command -v "${CC:-cc}" >/dev/null 2>&1 || { echo "no C compiler (${CC:-cc}) for the library's NIF" >&2; exit 3; }
export MIX_ENV=prod
mix deps.get >/dev/null
mix compile >/dev/null
build=$(mix run --no-start -e 'IO.puts(Mix.Project.build_path())' | tail -1)
elixir=$(command -v elixir)
rm -rf out
mkdir -p out
cat > out/bench <<SH
#!/bin/sh
# The Elixir benchmark program, built by ../build.sh: the BEAM with the applications of $build/lib.
ERL_LIBS='$build/lib' exec '$elixir' -e 'Bench.main(System.argv())' -- "\$@"
SH
chmod +x out/bench
elixir --version | tail -1 > out/version.txt

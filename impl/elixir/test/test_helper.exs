# Every run gets a temporary folder of its own: the tests name their files
# with System.unique_integer/1, which starts again in every VM, so two runs
# side by side, or the files a killed run left, would otherwise collide.
tmp = Path.join(System.tmp_dir!(), "amqhora-elixir-run-#{System.pid()}-#{System.system_time(:millisecond)}")
File.mkdir_p!(tmp)
System.put_env("TMPDIR", tmp)
System.at_exit(fn _ -> File.rm_rf(tmp) end)

# exqlite logs every extension a pool's connection loads at :debug
Logger.configure(level: :info)

ExUnit.start()

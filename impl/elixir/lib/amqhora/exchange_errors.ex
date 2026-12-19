defmodule Amqhora.DamagedArchiveError do
  @moduledoc """
  An archive `Amqhora.Exchange.import_from/5` cannot import: damaged, or of
  a kind it does not support (ZIP64, encrypted ZIP entries, a compression
  method other than stored and deflate, a file that is not an SQLite
  Archive). The conformance tests call it `DAMAGED_ARCHIVE`.
  """
  defexception message: "amqhora: damaged or unsupported archive"

  @doc false
  def new(what), do: %__MODULE__{message: "amqhora: damaged or unsupported archive: " <> what}
end

defmodule Amqhora.UnportableNameError do
  @moduledoc """
  An export to a folder refused a name that is not a portable file name
  (`Amqhora.Exchange.portable_name?/1`), or two names in one folder that
  differ only in case. The conformance tests call it `UNPORTABLE_NAME`.
  """
  defexception message: "amqhora: not a portable file name"
end

defmodule Amqhora.TooLargeForZipError do
  @moduledoc """
  An export to a ZIP file would need ZIP64, which this library does not
  write: 65,535 entries or more, an entry of 4 GiB or more, a path longer
  than 65,535 bytes, or a file that grows beyond 4 GiB. The conformance
  tests call it `TOO_LARGE_FOR_ZIP`.
  """
  defexception message: "amqhora: the export is too large for a ZIP file without ZIP64"
end

defmodule Amqhora.Error do
  @moduledoc """
  A broken rule of the format: an operation failed and changed nothing.

  `code` is one of the codes of SPECIFICATION 3.2 as a snake_case atom
  (`:name_taken`); `code_string/1` gives the format's own spelling
  (`"NAME_TAKEN"`), which is the same in every language. Messages are free
  text and may change.

  Errors that are not about the format (a busy or full database, I/O) are
  `Amqhora.SQLiteError`; arguments a caller can never pass validly (a chunk
  size of 0, a range outside the content) raise `ArgumentError`.
  """

  @codes [
    :not_found,
    :id_taken,
    :hard_deleted,
    :invalid_name,
    :not_a_folder,
    :is_root,
    :name_taken,
    :cycle,
    :in_trash,
    :not_in_trash,
    :not_deletable,
    :not_a_file,
    :nested_too_deep,
    :not_writable,
    :invalid_media_type,
    :invalid_text,
    :version_too_long,
    :corrupt,
    :invalid_property,
    :not_a_container,
    :unsupported_version,
    :is_head,
    :invalid_preview,
    :not_encrypted,
    :locked,
    :wrong_key,
    :last_key,
    :invalid_key,
    :signed,
    :other_container,
    :invalid_table,
    :invalid_query
  ]

  @type code ::
          :not_found
          | :id_taken
          | :hard_deleted
          | :invalid_name
          | :not_a_folder
          | :is_root
          | :name_taken
          | :cycle
          | :in_trash
          | :not_in_trash
          | :not_deletable
          | :not_a_file
          | :nested_too_deep
          | :not_writable
          | :invalid_media_type
          | :invalid_text
          | :version_too_long
          | :corrupt
          | :invalid_property
          | :not_a_container
          | :unsupported_version
          | :is_head
          | :invalid_preview
          | :not_encrypted
          | :locked
          | :wrong_key
          | :last_key
          | :invalid_key
          | :signed
          | :other_container
          | :invalid_table
          | :invalid_query

  @type t :: %__MODULE__{code: code(), message: String.t()}
  defexception [:code, :message]

  @doc "Every code of the format, in the order of SPECIFICATION 3.2's table."
  @spec codes() :: [code()]
  def codes, do: @codes

  @doc ~S(The format's spelling of a code: `:name_taken` is `"NAME_TAKEN"`.)
  @spec code_string(code() | t()) :: String.t()
  def code_string(%__MODULE__{code: code}), do: code_string(code)
  def code_string(code) when code in @codes, do: code |> Atom.to_string() |> String.upcase()

  @doc ~S(The code of the format's spelling, `"NAME_TAKEN"` is `:name_taken`; `nil` for an unknown one.)
  @spec from_string(String.t()) :: code() | nil
  def from_string(string), do: Enum.find(@codes, &(code_string(&1) == string))

  @impl true
  def message(%__MODULE__{code: code, message: message}) do
    case message do
      nil -> "amqhora: " <> code_string(code)
      "" -> "amqhora: " <> code_string(code)
      text -> "amqhora: " <> code_string(code) <> ": " <> text
    end
  end

  @doc false
  @spec new(code(), String.t()) :: t()
  def new(code, message \\ "") when code in @codes, do: %__MODULE__{code: code, message: message}
end

defmodule Amqhora.SQLiteError do
  @moduledoc """
  An error of SQLite that is not about the format: a busy or full database,
  I/O, a file opened read-only (`read_only?/1`). It passes through as the
  platform's own error, as in the other libraries.
  """
  @type t :: %__MODULE__{message: String.t(), statement: String.t() | nil}
  defexception [:message, :statement]

  @doc "Whether SQLite refused a write because the file is open read-only (`SQLITE_READONLY`)."
  @spec read_only?(t()) :: boolean()
  def read_only?(%__MODULE__{message: message}) do
    String.contains?(message, "readonly database") or String.contains?(message, "query_only")
  end
end

defmodule Amqhora.CallbackError do
  @moduledoc """
  Raised by a `!` function of a write whose `:transaction` callback returned
  `{:error, reason}`: the write rolled back, as the function without `!`
  then returns `{:error, reason}`.
  """
  defexception [:reason]

  @impl true
  def message(%__MODULE__{reason: reason}),
    do: "amqhora: the transaction callback returned {:error, #{inspect(reason)}}; the write rolled back"
end

defmodule Amqhora.Bang do
  @moduledoc false
  # `use Amqhora.Bang, except: [...]` defines name!/n for every public
  # function name/n of the module whose name ends neither in ? nor in !,
  # except those listed (constants, functions that return no result
  # tuple, hidden ones): it returns the value of {:ok, value}, :ok for
  # :ok, and raises the exception of {:error, exception}.

  defmacro __using__(opts) do
    quote do
      @bang_except unquote(Keyword.get(opts, :except, []))
      @before_compile Amqhora.Bang
    end
  end

  defmacro __before_compile__(env) do
    except = Module.get_attribute(env.module, :bang_except)

    for {name, arity} <- Enum.sort(Module.definitions_in(env.module, :def)),
        text = Atom.to_string(name),
        not String.ends_with?(text, ["?", "!"]),
        not String.starts_with?(text, "__"),
        name not in except do
      bang = :"#{text}!"

      if Module.defines?(env.module, {bang, arity}),
        do: raise(CompileError, description: "#{inspect(env.module)}.#{bang}/#{arity} is defined already")

      args = Macro.generate_arguments(arity, env.module)
      doc = "Like `#{text}/#{arity}`, but returns the value itself and raises the error."

      quote do
        @doc unquote(doc)
        def unquote(bang)(unquote_splicing(args)), do: Amqhora.Bang.unwrap!(unquote(name)(unquote_splicing(args)))
      end
    end
  end

  @doc false
  def unwrap!(:ok), do: :ok
  def unwrap!({:ok, value}), do: value
  def unwrap!({:error, e}) when is_exception(e), do: raise(e)
  def unwrap!({:error, reason}), do: raise(Amqhora.CallbackError, reason: reason)
end

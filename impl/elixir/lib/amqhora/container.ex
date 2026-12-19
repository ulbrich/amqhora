defmodule Amqhora.ClosedError do
  @moduledoc "The container is closed."
  defexception message: "amqhora: the container is closed"
end

defmodule Amqhora.Container do
  @moduledoc """
  An open container: a handle on a process that owns the SQLite connection.

  Every operation is a synchronous call that runs in that process, one at a
  time, so a container may be shared between processes. The process
  monitors the one that opened the container and closes the container when
  that one exits. A container that is closed (or whose process is gone)
  returns `{:error, %Amqhora.ClosedError{}}`.
  """

  use GenServer

  alias Amqhora.{Error, SQLiteError, State}

  @enforce_keys [:pid]
  defstruct [:pid, read_only: false]

  @type t :: %__MODULE__{pid: pid(), read_only: boolean()}

  @doc false
  # Starts the process and runs boot in it, which returns the state or
  # raises; on failure the process ends and the error is returned.
  @spec start((-> State.t())) :: {:ok, t()} | {:error, Exception.t()}
  def start(boot) do
    {:ok, pid} = GenServer.start(__MODULE__, self())

    case call(%__MODULE__{pid: pid}, {:boot, boot}) do
      {:ok, {:booted, read_only}} -> {:ok, %__MODULE__{pid: pid, read_only: read_only}}
      {:error, _} = error -> error
    end
  end

  @doc false
  # Runs fun with the container's state in its process; fun's result r
  # becomes {:ok, r}, an Amqhora.Error or Amqhora.SQLiteError it raises
  # {:error, e}. Any other exception is raised again in the caller.
  @spec run(t(), (State.t() -> term())) :: {:ok, term()} | {:error, Exception.t()}
  def run(%__MODULE__{} = c, fun), do: call(c, {:run, fun})

  @doc false
  @spec run!(t(), (State.t() -> term())) :: term()
  def run!(c, fun) do
    case run(c, fun) do
      {:ok, value} -> value
      {:error, e} -> raise e
    end
  end

  @doc false
  @spec close(t()) :: :ok | {:error, Exception.t()}
  def close(%__MODULE__{pid: pid} = c) do
    if Process.alive?(pid) do
      case call(c, :close) do
        {:ok, _} -> :ok
        {:error, %Amqhora.ClosedError{}} -> :ok
        other -> other
      end
    else
      :ok
    end
  end

  # the callback of a write and the function of a read transaction run in
  # the container's process: a call from it would wait for itself. In a read
  # transaction it runs at once, in the transaction; from the callback of a
  # write it is refused.
  defp call(%__MODULE__{pid: pid}, message) when pid == self() do
    case {Process.get(:amqhora_reading), message} do
      {nil, _} ->
        Amqhora.WriteTx.called_from_own_process!()

      {%State{} = state, {:run, fun}} ->
        case guarded(fn -> fun.(state) end) do
          {:raise, e, stacktrace} -> reraise e, stacktrace
          reply -> reply
        end

      {_, _} ->
        raise ArgumentError, "a container cannot close in a read transaction"
    end
  end

  defp call(%__MODULE__{pid: pid}, message) do
    case GenServer.call(pid, message, :infinity) do
      {:raise, e, stacktrace} -> reraise e, stacktrace
      reply -> reply
    end
  catch
    :exit, _ -> {:error, %Amqhora.ClosedError{}}
  end

  # --- the process ---

  @impl true
  def init(owner) do
    ref = Process.monitor(owner)
    {:ok, %{owner: ref, state: nil}}
  end

  @impl true
  def handle_call({:boot, boot}, _from, s) do
    case guarded(boot) do
      {:ok, %State{} = state} -> {:reply, {:ok, {:booted, state.read_only}}, %{s | state: state}}
      error -> {:stop, :normal, error, s}
    end
  end

  def handle_call(:close, _from, %{state: state} = s) do
    result = guarded(fn -> State.close(state) end)
    {:stop, :normal, result, %{s | state: nil}}
  end

  def handle_call({:run, fun}, _from, %{state: state} = s) do
    {:reply, guarded(fn -> fun.(state) end), s}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{owner: ref, state: state} = s) do
    if state, do: guarded(fn -> State.close(state) end)
    {:stop, :normal, %{s | state: nil}}
  end

  # a process that staged content for a streamed write ended
  def handle_info({:DOWN, ref, :process, _, _}, %{state: state} = s) do
    if state, do: guarded(fn -> Amqhora.Staging.abandoned(state, ref) end)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, %{state: state}) do
    if state, do: guarded(fn -> State.close(state) end)
    :ok
  end

  defp guarded(fun) do
    {:ok, fun.()}
  rescue
    e in [
      Error,
      SQLiteError,
      File.Error,
      Amqhora.ClosedError,
      Amqhora.DamagedArchiveError,
      Amqhora.UnportableNameError,
      Amqhora.TooLargeForZipError
    ] ->
      {:error, e}

    e ->
      {:raise, e, __STACKTRACE__}
  end
end

defmodule Mixtape.SupervisedAgent do
  @moduledoc """
  A supervised wrapper around Clojerl agents.

  Spawns a Clojerl agent process and monitors it. If the agent crashes
  (e.g. from bad eval'd code), automatically restarts it with the
  last-known-good behavior function and preserved state.
  """

  use GenServer

  defstruct [:pid, :handler_fn, :last_good_fn, :state, :initial_state]

  def start_link(handler_fn, initial_state, opts \\ []) do
    GenServer.start_link(__MODULE__, {handler_fn, initial_state}, opts)
  end

  def send_msg(server, msg), do: GenServer.call(server, {:send, msg})
  def ask(server), do: GenServer.call(server, :ask)
  def become(server, new_fn), do: GenServer.call(server, {:become, new_fn})

  def swap_from_string(server, code_str),
    do: GenServer.call(server, {:swap_from_string, code_str})

  # --- Callbacks ---

  @impl true
  def init({handler_fn, initial_state}) do
    pid = spawn_agent(handler_fn, initial_state)

    {:ok,
     %__MODULE__{
       pid: pid,
       handler_fn: handler_fn,
       last_good_fn: handler_fn,
       state: initial_state,
       initial_state: initial_state
     }}
  end

  @impl true
  def handle_call({:send, msg}, _from, state) do
    Mixtape.call("mixtape.agent", "send-msg", [state.pid, msg])
    # Snapshot state after send (agent processes message async)
    Process.sleep(10)

    case safe_ask(state.pid) do
      {:ok, new_state} ->
        # Message processed successfully — current handler is good
        {:reply, :ok,
         %{state | state: new_state, last_good_fn: state.handler_fn}}

      {:error, :dead} ->
        # Agent crashed — rollback to last good
        {new_pid, restored_state} = rollback(state)

        {:reply, {:recovered, restored_state},
         %{state | pid: new_pid, handler_fn: state.last_good_fn, state: restored_state}}
    end
  end

  def handle_call(:ask, _from, state) do
    case safe_ask(state.pid) do
      {:ok, agent_state} ->
        {:reply, agent_state, %{state | state: agent_state}}

      {:error, :dead} ->
        {:reply, state.state, state}
    end
  end

  def handle_call({:become, new_fn}, _from, state) do
    Mixtape.call("mixtape.agent", "become", [state.pid, new_fn])
    {:reply, :ok, %{state | handler_fn: new_fn}}
  end

  def handle_call({:swap_from_string, code_str}, _from, state) do
    Mixtape.call("mixtape.agent", "swap-from-string", [state.pid, code_str])
    new_fn = eval_to_fn(code_str)
    {:reply, :ok, %{state | handler_fn: new_fn}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{pid: pid} = state) do
    {new_pid, restored_state} = rollback(state)

    {:noreply,
     %{state | pid: new_pid, handler_fn: state.last_good_fn, state: restored_state}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Private ---

  defp spawn_agent(handler_fn, initial_state) do
    pid = Mixtape.call("mixtape.agent", "spawn-agent", [handler_fn, initial_state])
    Process.monitor(pid)
    pid
  end

  defp safe_ask(pid) do
    if Process.alive?(pid) do
      {:ok, Mixtape.call("mixtape.agent", "ask", [pid])}
    else
      {:error, :dead}
    end
  end

  defp rollback(state) do
    new_pid = spawn_agent(state.last_good_fn, state.state)
    {new_pid, state.state}
  end

  defp eval_to_fn(code_str) do
    Mixtape.eval(code_str)
  end
end

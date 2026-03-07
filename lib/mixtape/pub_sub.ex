defmodule Mixtape.PubSub do
  @moduledoc """
  Event subscription for Mixtape agents.

  A GUI, LiveView, or any process can subscribe to agent events
  and receive them as messages — no polling needed.

  ## Subscription types

      # All events for one agent
      Mixtape.PubSub.subscribe(:counter)

      # All system events (every agent)
      Mixtape.PubSub.subscribe(:all)

  ## Messages received

      {:mixtape, %{type: :msg, agent: :counter, duration_us: 24, status: :ok, ...}}
      {:mixtape, %{type: :crash, agent: :counter, error: "...", ...}}
      {:mixtape, %{type: :become, agent: :counter, version: 2, ...}}
      {:mixtape, %{type: :spawn, agent: :counter, pid: #PID<...>, ...}}

  ## Unsubscribe

      Mixtape.PubSub.unsubscribe(:counter)
      Mixtape.PubSub.unsubscribe(:all)
  """

  use GenServer

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Subscribe the calling process to events for an agent (or :all)."
  def subscribe(topic) do
    GenServer.call(__MODULE__, {:subscribe, topic, self()})
  end

  @doc "Unsubscribe the calling process."
  def unsubscribe(topic) do
    GenServer.call(__MODULE__, {:unsubscribe, topic, self()})
  end

  @doc "Broadcast an event. Called by AgentServer — not for external use."
  def broadcast(event) do
    GenServer.cast(__MODULE__, {:broadcast, event})
  end

  @doc "List current subscriptions (for debugging)."
  def subscriptions do
    GenServer.call(__MODULE__, :subscriptions)
  end

  # --- Callbacks ---

  @impl true
  def init(_) do
    {:ok, %{subs: %{}}}
  end

  @impl true
  def handle_call({:subscribe, topic, pid}, _from, state) do
    ref = Process.monitor(pid)
    subs = Map.update(state.subs, topic, [{pid, ref}], fn existing ->
      [{pid, ref} | existing]
    end)
    {:reply, :ok, %{state | subs: subs}}
  end

  def handle_call({:unsubscribe, topic, pid}, _from, state) do
    subs = Map.update(state.subs, topic, [], fn existing ->
      Enum.reject(existing, fn {p, ref} ->
        if p == pid do
          Process.demonitor(ref, [:flush])
          true
        else
          false
        end
      end)
    end)
    {:reply, :ok, %{state | subs: subs}}
  end

  def handle_call(:subscriptions, _from, state) do
    summary = Map.new(state.subs, fn {topic, subscribers} ->
      {topic, length(subscribers)}
    end)
    {:reply, summary, state}
  end

  @impl true
  def handle_cast({:broadcast, event}, state) do
    agent = event[:agent]
    message = {:mixtape, event}

    # Send to topic-specific subscribers
    for {pid, _ref} <- Map.get(state.subs, agent, []) do
      send(pid, message)
    end

    # Send to :all subscribers
    for {pid, _ref} <- Map.get(state.subs, :all, []) do
      send(pid, message)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # Clean up dead subscribers
    subs = Map.new(state.subs, fn {topic, subscribers} ->
      {topic, Enum.reject(subscribers, fn {p, _} -> p == pid end)}
    end)
    {:noreply, %{state | subs: subs}}
  end
end

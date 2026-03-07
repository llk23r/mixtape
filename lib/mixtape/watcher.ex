defmodule Mixtape.Watcher do
  @moduledoc """
  Pattern-filtered event watcher.

  Subscribes to PubSub and prints events matching a filter predicate.
  Used by the REPL `(watch ...)` verb.
  """

  use GenServer

  def start_link(opts) do
    topic = Keyword.fetch!(opts, :topic)
    filter_fn = Keyword.get(opts, :filter_fn, fn _ -> true end)
    format_fn = Keyword.get(opts, :format_fn, &inspect/1)
    GenServer.start_link(__MODULE__, %{topic: topic, filter_fn: filter_fn, format_fn: format_fn})
  end

  @impl true
  def init(state) do
    Mixtape.PubSub.subscribe(state.topic)
    {:ok, state}
  end

  @impl true
  def handle_info({:mixtape, event}, state) do
    try do
      if state.filter_fn.(event) do
        formatted = state.format_fn.(event)
        IO.puts("  ⚡ #{formatted}")
      end
    rescue
      _ -> :ok
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end

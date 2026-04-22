defmodule Mixtape.Registry do
  @moduledoc """
  Named agent registry. Maps atoms to PIDs.

  Uses an ETS table so lookups are fast and don't require a bottleneck process.
  """

  @table :mixtape_registry

  def start do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end

    :ok
  end

  def register(name, pid) when is_atom(name) and is_pid(pid) do
    start()
    :ets.insert(@table, {name, pid})
    :ok
  end

  def lookup(name) when is_atom(name) do
    start()

    case :ets.lookup(@table, name) do
      [{^name, pid}] -> {:ok, pid}
      [] -> :error
    end
  end

  def unregister(name) when is_atom(name) do
    start()
    :ets.delete(@table, name)
    :ok
  end

  @doc """
  List all registered agents as `[{name, pid}, ...]`.
  """
  def list_all do
    start()
    :ets.tab2list(@table)
  end

  @doc """
  Reverse lookup — find name for a PID. Returns nil if unregistered.
  """
  def name_for(pid) when is_pid(pid) do
    start()

    case :ets.match(@table, {:"$1", pid}) do
      [[name]] -> name
      _ -> nil
    end
  end

  @doc """
  Resolve a name or PID to a PID.
  """
  def resolve(pid) when is_pid(pid), do: pid

  def resolve(name) when is_atom(name) do
    case lookup(name) do
      {:ok, pid} -> pid
      :error -> raise ArgumentError, "no agent registered as #{inspect(name)}"
    end
  end
end

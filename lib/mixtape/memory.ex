defmodule Mixtape.Memory do
  @moduledoc """
  Mnesia-backed persistent knowledge store for LLM agents.

  Stores learnings, failed attempts, and invariants per agent.
  Survives BEAM restarts via disc_copies. Queryable across all agents.

      Mixtape.Memory.learn(:counter, "nil :inc values cause ArithmeticError")
      Mixtape.Memory.learnings(:counter)
      #=> ["nil :inc values cause ArithmeticError"]

      Mixtape.Memory.record_attempt(:counter, %{source: "...", error: "...", failed_on: {:inc, nil}})
      Mixtape.Memory.attempts(:counter)

      Mixtape.Memory.add_invariant(:counter, "count must be non-negative")
      Mixtape.Memory.invariants(:counter)
  """

  @table :mixtape_memory

  @doc "Initialize Mnesia schema and tables. Called once from Application.start."
  def setup do
    # Check if we already have a disc schema directory
    mnesia_dir = :mnesia.system_info(:directory)
    schema_exists = File.exists?(to_string(mnesia_dir) <> "/schema.DAT")

    unless schema_exists do
      # First run: stop mnesia (auto-started), create disc schema, restart
      :mnesia.stop()
      :mnesia.create_schema([node()])
      :mnesia.start()
    else
      # Schema exists on disc — just ensure mnesia is started
      Application.ensure_all_started(:mnesia)
    end

    case :mnesia.create_table(@table, [
      attributes: [:agent, :type, :data, :timestamp],
      disc_copies: [node()],
      type: :bag
    ]) do
      {:atomic, :ok} -> :ok
      {:aborted, {:already_exists, @table}} ->
        :mnesia.wait_for_tables([@table], 5000)
        :ok
    end
  end

  # --- Write ---

  @doc "Store a learning for an agent."
  def learn(agent, text) when is_atom(agent) and is_binary(text) do
    write(agent, :learning, text)
  end

  @doc "Record a failed code generation attempt."
  def record_attempt(agent, attempt) when is_atom(agent) and is_map(attempt) do
    write(agent, :attempt, attempt)
  end

  @doc "Add an invariant constraint for an agent."
  def add_invariant(agent, text) when is_atom(agent) and is_binary(text) do
    write(agent, :invariant, text)
  end

  # --- Read ---

  @doc "Get all learnings for an agent."
  def learnings(agent), do: get(agent, :learning)

  @doc "Get all failed attempts for an agent."
  def attempts(agent), do: get(agent, :attempt)

  @doc "Get all invariants for an agent."
  def invariants(agent), do: get(agent, :invariant)

  @doc "Get all records of a given type for an agent."
  def get(agent, type) do
    :mnesia.dirty_match_object({@table, agent, type, :_, :_})
    |> Enum.map(fn {_, _, _, data, ts} -> %{data: data, timestamp: ts} end)
    |> Enum.sort_by(& &1.timestamp)
    |> Enum.map(& &1.data)
  end

  @doc "Get everything stored for an agent."
  def get_all(agent) do
    :mnesia.dirty_read(@table, agent)
    |> Enum.map(fn {_, _, type, data, ts} -> %{type: type, data: data, timestamp: ts} end)
    |> Enum.sort_by(& &1.timestamp)
  end

  @doc "Get everything across all agents."
  def all do
    :mnesia.dirty_match_object({@table, :_, :_, :_, :_})
    |> Enum.map(fn {_, agent, type, data, ts} ->
      %{agent: agent, type: type, data: data, timestamp: ts}
    end)
    |> Enum.sort_by(& &1.timestamp)
  end

  # --- Delete ---

  @doc "Clear all records of a type for an agent."
  def forget(agent, type) do
    :mnesia.dirty_match_object({@table, agent, type, :_, :_})
    |> Enum.each(&:mnesia.dirty_delete_object/1)
    :ok
  end

  @doc "Clear all records for an agent."
  def forget(agent) do
    :mnesia.dirty_delete(@table, agent)
    :ok
  end

  # --- Internal ---

  defp write(agent, type, data) do
    record = {@table, agent, type, data, :erlang.monotonic_time(:microsecond)}
    :mnesia.dirty_write(record)
    :ok
  end
end

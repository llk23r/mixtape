defmodule Mixtape.AgentServer do
  @moduledoc """
  A proper OTP GenServer that IS the agent.

  No inner Clojerl process — the handler function runs inside handle_call.
  Crash recovery, knowledge tracking, source history, and cross-language
  tracing all live here.
  """

  use GenServer
  require Logger

  defstruct [
    :handler_fn,
    :last_good_fn,
    :last_good_source,
    :state,
    :source,
    :version,
    :crashes,
    :knowledge,
    :name
  ]

  # --- Public API ---

  def start_link(opts) do
    handler_fn = Keyword.fetch!(opts, :handler_fn)
    initial_state = Keyword.fetch!(opts, :initial_state)
    source = Keyword.get(opts, :source, "<compiled>")
    name = Keyword.get(opts, :name)

    GenServer.start_link(
      __MODULE__,
      %{handler_fn: handler_fn, initial_state: initial_state, source: source, name: name}
    )
  end

  @doc "Spawn via the DynamicSupervisor. Returns {:ok, pid}."
  def spawn_agent(handler_fn, initial_state, opts \\ []) do
    source = Keyword.get(opts, :source, "<compiled>")
    name = Keyword.get(opts, :name)

    child_opts = [
      handler_fn: handler_fn,
      initial_state: initial_state,
      source: source,
      name: name
    ]

    case DynamicSupervisor.start_child(Mixtape.AgentSupervisor, {__MODULE__, child_opts}) do
      {:ok, pid} ->
        # Register in shared ETS (used by both Elixir and Clojerl)
        if name, do: Mixtape.Registry.register(name, pid)
        {:ok, pid}

      error ->
        error
    end
  end

  @doc "Spawn from a snapshot (image restore)."
  def spawn_from_snapshot(name, snapshot) do
    source = snapshot.source || snapshot[:source]
    handler_fn = compile_source(source)

    child_opts = [
      handler_fn: handler_fn,
      initial_state: snapshot[:state],
      source: source,
      name: name,
      restore: snapshot
    ]

    case DynamicSupervisor.start_child(Mixtape.AgentSupervisor, {__MODULE__, child_opts}) do
      {:ok, pid} ->
        if name, do: Mixtape.Registry.register(name, pid)
        {:ok, pid}

      error ->
        error
    end
  end

  def send_msg(agent, msg, opts \\ []) do
    origin = Keyword.get(opts, :origin, :elixir_api)
    GenServer.call(resolve(agent), {:msg, msg, origin})
  end

  def ask(agent), do: GenServer.call(resolve(agent), :get_state)

  def become(agent, new_fn, source \\ "<compiled>", opts \\ []) do
    origin = Keyword.get(opts, :origin, :elixir_api)
    GenServer.call(resolve(agent), {:become, new_fn, source, origin})
  end

  def become_from_string(agent, code_str, opts \\ []) do
    new_fn = compile_source(code_str)
    origin = Keyword.get(opts, :origin, :elixir_api)
    GenServer.call(resolve(agent), {:become, new_fn, code_str, origin})
  end

  def get_crashes(agent), do: GenServer.call(resolve(agent), :get_crashes)
  def get_knowledge(agent), do: GenServer.call(resolve(agent), :get_knowledge)
  def get_source(agent), do: GenServer.call(resolve(agent), :get_source)
  def get_msg_history(agent), do: GenServer.call(resolve(agent), :get_msg_history)
  def get_snapshot(agent), do: GenServer.call(resolve(agent), :get_snapshot)

  # --- Callbacks ---

  @impl true
  def init(%{handler_fn: handler_fn, initial_state: initial_state, source: source, name: name} = opts) do
    knowledge =
      case opts[:restore] do
        nil -> make_knowledge(source)
        snap -> snap[:knowledge] || make_knowledge(source)
      end

    version =
      case opts[:restore] do
        nil -> 1
        snap -> snap[:version] || 1
      end

    crashes =
      case opts[:restore] do
        nil -> []
        snap -> snap[:crashes] || []
      end

    state = %__MODULE__{
      handler_fn: handler_fn,
      last_good_fn: handler_fn,
      last_good_source: source,
      state: initial_state,
      source: source,
      version: version,
      crashes: crashes,
      knowledge: knowledge,
      name: name
    }

    emit(:spawn, state, %{})
    {:ok, state}
  end

  @impl true
  def handle_call({:msg, msg}, from, s), do: handle_call({:msg, msg, :unknown}, from, s)

  def handle_call({:msg, msg, origin}, _from, %__MODULE__{} = s) do
    t0 = :erlang.monotonic_time(:microsecond)

    case try_handle(s.handler_fn, msg, s.state, s.version) do
      {:ok, new_state, _stacktrace_info} ->
        dur = :erlang.monotonic_time(:microsecond) - t0

        new_knowledge =
          s.knowledge
          |> update_knowledge_success(msg, new_state, dur, s.version)

        emit(:msg, s, %{duration_us: dur, status: :ok, origin: origin})

        new_s = %{s |
          state: new_state,
          last_good_fn: s.handler_fn,
          last_good_source: s.source,
          knowledge: new_knowledge
        }

        {:reply, {:ok, new_state}, new_s}

      {:crashed, crash_record} ->
        dur = :erlang.monotonic_time(:microsecond) - t0

        new_knowledge = update_knowledge_crash(s.knowledge, msg)

        emit(:crash, s, %{
          error: crash_record.error,
          version: s.version,
          duration_us: dur,
          origin: origin
        })

        new_s = %{s |
          handler_fn: s.last_good_fn,
          source: s.last_good_source,
          crashes: [crash_record | s.crashes],
          knowledge: new_knowledge
        }

        {:reply, {:crashed, crash_record}, new_s}
    end
  end

  def handle_call(:get_state, _from, s), do: {:reply, s.state, s}

  def handle_call({:become, new_fn, source}, from, s), do: handle_call({:become, new_fn, source, :unknown}, from, s)

  def handle_call({:become, new_fn, source, origin}, _from, s) do
    new_version = s.version + 1

    new_knowledge =
      put_in(s.knowledge, [:source_history, new_version], source)

    emit(:become, s, %{version: new_version, source_preview: String.slice(source, 0..59), origin: origin})

    new_s = %{s |
      handler_fn: new_fn,
      source: source,
      version: new_version,
      knowledge: new_knowledge
    }

    {:reply, :ok, new_s}
  end

  def handle_call(:get_crashes, _from, s), do: {:reply, s.crashes, s}
  def handle_call(:get_source, _from, s), do: {:reply, s.source, s}

  def handle_call(:get_knowledge, _from, s) do
    k = s.knowledge
    msgs_processed = k[:msgs_processed] || 0
    total_dur = k[:total_duration_us] || 0

    reply = %{
      msg_keys_seen: k[:msg_keys_seen] || MapSet.new(),
      state_keys: k[:state_keys] || MapSet.new(),
      msgs_processed: msgs_processed,
      crash_count: k[:crash_count] || 0,
      avg_duration_us: if(msgs_processed > 0, do: div(total_dur, msgs_processed), else: 0),
      handler_msgs: k[:handler_msgs] || %{},
      handler_duration_us: k[:handler_duration_us] || %{},
      version: s.version,
      created_at: k[:created_at],
      source_history: k[:source_history] || %{}
    }

    {:reply, reply, s}
  end

  def handle_call(:get_msg_history, _from, s) do
    {:reply, s.knowledge[:msg_history] || [], s}
  end

  def handle_call(:get_snapshot, _from, s) do
    snap = %{
      state: s.state,
      source: s.source,
      version: s.version,
      crashes: s.crashes,
      knowledge: s.knowledge
    }

    {:reply, snap, s}
  end

  @impl true
  def handle_info({:ok}, state), do: {:noreply, state}
  def handle_info(:ok, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(reason, s) do
    emit(:terminate, s, %{reason: reason})
    :ok
  end

  # --- Handler execution ---

  defp try_handle(handler_fn, msg, state, version) do
    try do
      result = handler_fn.(msg, state)
      {:ok, result, nil}
    rescue
      e ->
        {:crashed, %{
          error: Exception.message(e),
          error_type: :error,
          stacktrace: format_stacktrace(__STACKTRACE__),
          msg: msg,
          state_at_crash: state,
          handler_version: version
        }}
    catch
      kind, reason ->
        {:crashed, %{
          error: inspect(reason),
          error_type: kind,
          stacktrace: format_stacktrace(__STACKTRACE__),
          msg: msg,
          state_at_crash: state,
          handler_version: version
        }}
    end
  end

  defp format_stacktrace(st) do
    Enum.map(st, fn
      {mod, fun, arity, info} ->
        file = Keyword.get(info, :file)
        line = Keyword.get(info, :line, 0)

        base = "#{inspect(mod)}/#{fun}/#{arity_val(arity)}"
        if file, do: "#{base} (#{file}:#{line})", else: base

      other ->
        inspect(other)
    end)
  end

  defp arity_val(a) when is_integer(a), do: a
  defp arity_val(a) when is_list(a), do: length(a)
  defp arity_val(_), do: "?"

  # --- Knowledge helpers ---

  defp make_knowledge(source) do
    %{
      msg_keys_seen: MapSet.new(),
      state_keys: MapSet.new(),
      msgs_processed: 0,
      crash_count: 0,
      total_duration_us: 0,
      created_at: :erlang.monotonic_time(:microsecond),
      handler_msgs: %{},
      handler_duration_us: %{},
      msg_history: [],
      source_history: %{1 => source}
    }
  end

  defp update_knowledge_success(k, msg, new_state, duration_us, version) do
    msg_keys = if is_map(msg), do: MapSet.new(Map.keys(msg)), else: MapSet.new()
    state_keys = if is_map(new_state), do: MapSet.new(Map.keys(new_state)), else: MapSet.new()

    history = k[:msg_history] || []
    new_history = if length(history) < 200, do: history ++ [msg], else: history

    %{k |
      msg_keys_seen: MapSet.union(k[:msg_keys_seen] || MapSet.new(), msg_keys),
      state_keys: MapSet.union(k[:state_keys] || MapSet.new(), state_keys),
      msgs_processed: (k[:msgs_processed] || 0) + 1,
      total_duration_us: (k[:total_duration_us] || 0) + duration_us,
      handler_msgs: Map.update(k[:handler_msgs] || %{}, version, 1, &(&1 + 1)),
      handler_duration_us: Map.update(k[:handler_duration_us] || %{}, version, duration_us, &(&1 + duration_us)),
      msg_history: new_history
    }
  end

  defp update_knowledge_crash(k, msg) do
    history = k[:msg_history] || []
    new_history = if length(history) < 200, do: history ++ [msg], else: history

    %{k |
      crash_count: (k[:crash_count] || 0) + 1,
      msg_history: new_history
    }
  end

  # --- Timeline emission ---

  defp emit(event_type, s, extra) do
    event = Map.merge(extra, %{
      type: event_type,
      agent: s.name,
      layer: :elixir_genserver,
      pid: self()
    })

    try do
      # Record in Clojerl timeline if running (fire-and-forget)
      case :erlang.whereis(:mixtape_timeline) do
        :undefined -> :ok
        tl_pid -> send(tl_pid, {:record, event, self()})
      end

      # Broadcast to PubSub subscribers (GUI, LiveView, etc.)
      Mixtape.PubSub.broadcast(event)
    rescue
      _ -> :ok
    end
  end

  # --- Helpers ---

  defp compile_source(code_str) do
    form = apply(:clj_reader, :read, [code_str])
    {value, _env} = apply(:clj_compiler, :eval, [form])
    value
  end

  defp resolve(pid) when is_pid(pid), do: pid
  defp resolve(name) when is_atom(name) do
    case Mixtape.Registry.lookup(name) do
      {:ok, pid} -> pid
      :error -> raise ArgumentError, "no agent registered as #{inspect(name)}"
    end
  end

end

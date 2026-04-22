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
    :name,
    :middleware,
    :crash_handler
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
    trace_id = Keyword.get(opts, :trace_id)
    GenServer.call(resolve(agent), {:msg, msg, origin, %{trace_id: trace_id}})
  end

  @doc "Directly mutate agent state. Uses :sys.replace_state under the hood."
  def poke(agent, key, value) when is_atom(key) or is_binary(key) do
    GenServer.call(resolve(agent), {:poke, [key], value})
  end

  def poke(agent, path, value) when is_list(path) do
    GenServer.call(resolve(agent), {:poke, path, value})
  end

  @doc "Mutate agent state with a function: poke_fn(agent, fn state -> new_state end)"
  def poke_fn(agent, fun) when is_function(fun, 1) do
    GenServer.call(resolve(agent), {:poke_fn, fun})
  end

  @doc """
  Add middleware around handler execution.

  Positions:
    - `:before` — `fn(msg, state) -> :ok` (side effects only, runs before handler)
    - `:after` — `fn(msg, old_state, new_state) -> :ok` (side effects only, runs after handler)
    - `:around` — `fn(handler_fn, msg, state) -> new_state` (wraps handler, must call handler_fn)

  The `id` atom allows targeted removal via `unadvise/3`.
  """
  def advise(agent, position, id, fun)
      when position in [:before, :after, :around] and is_atom(id) do
    GenServer.call(resolve(agent), {:advise, position, id, fun})
  end

  @doc "Remove middleware by position and id."
  def unadvise(agent, position, id) when position in [:before, :after, :around] do
    GenServer.call(resolve(agent), {:unadvise, position, id})
  end

  @doc "Remove all middleware for a position, or all middleware if position is :all."
  def unadvise(agent, position) when position in [:before, :after, :around, :all] do
    GenServer.call(resolve(agent), {:unadvise_all, position})
  end

  @doc """
  Set a crash handler that decides what to do on crash instead of auto-rollback.

  The handler receives a crash context map and returns a strategy:
    - `:rollback` — revert to last_good_fn (default behavior)
    - `:skip` — drop the message, keep current handler
    - `:retry` — retry the same message (careful: infinite loop if handler is still broken)
    - `{:use_value, state}` — use this state instead, keep current handler
    - `{:fix, code_string}` — compile and install this handler, retry the message

  Pass `nil` to clear and restore default rollback behavior.
  """
  def on_crash(agent, handler_fn) do
    GenServer.call(resolve(agent), {:on_crash, handler_fn})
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

    # Store initial_state in knowledge for replay from scratch
    knowledge = Map.put_new(knowledge, :initial_state, initial_state)

    state = %__MODULE__{
      handler_fn: handler_fn,
      last_good_fn: handler_fn,
      last_good_source: source,
      state: initial_state,
      source: source,
      version: version,
      crashes: crashes,
      knowledge: knowledge,
      name: name,
      middleware: %{before: [], after: [], around: []},
      crash_handler: nil
    }

    emit(:spawn, state, %{})
    {:ok, state}
  end

  @impl true
  def handle_call({:msg, msg}, from, s), do: handle_call({:msg, msg, :unknown, %{}}, from, s)
  def handle_call({:msg, msg, origin}, from, s), do: handle_call({:msg, msg, origin, %{}}, from, s)

  def handle_call({:msg, msg, origin, meta}, _from, %__MODULE__{} = s) do
    # Run :before middleware (side effects only)
    run_before_hooks(s.middleware.before, msg, s.state)

    # Build handler — wrap with :around middleware if any
    effective_handler = apply_around_hooks(s.middleware.around, s.handler_fn)

    t0 = :erlang.monotonic_time(:microsecond)

    case try_handle(effective_handler, msg, s.state, s.version) do
      {:ok, new_state, _stacktrace_info} ->
        dur = :erlang.monotonic_time(:microsecond) - t0

        # Run :after middleware (side effects only)
        run_after_hooks(s.middleware.after, msg, s.state, new_state)

        new_knowledge =
          s.knowledge
          |> update_knowledge_success(msg, new_state, dur, s.version)

        event_extra = %{duration_us: dur, status: :ok, origin: origin}
        event_extra = maybe_add_trace_id(event_extra, meta)
        emit(:msg, s, event_extra)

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

        event_extra = %{error: crash_record.error, version: s.version, duration_us: dur, origin: origin}
        event_extra = maybe_add_trace_id(event_extra, meta)
        emit(:crash, s, event_extra)

        # Consult crash handler if set, otherwise default rollback
        new_s = handle_crash_strategy(s, crash_record, msg, new_knowledge, meta)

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

  def handle_call({:poke, path, value}, _from, s) do
    new_state = put_in_path(s.state, path, value)
    emit(:poke, s, %{path: path, value: value})
    {:reply, :ok, %{s | state: new_state}}
  end

  def handle_call({:poke_fn, fun}, _from, s) do
    new_state = fun.(s.state)
    emit(:poke, s, %{})
    {:reply, :ok, %{s | state: new_state}}
  end

  def handle_call({:advise, position, id, fun}, _from, s) do
    middleware = s.middleware
    hooks = Map.get(middleware, position, [])
    # Remove existing hook with same id, then add new one
    hooks = Enum.reject(hooks, fn {hook_id, _} -> hook_id == id end) ++ [{id, fun}]
    new_middleware = Map.put(middleware, position, hooks)
    emit(:advise, s, %{position: position, id: id})
    {:reply, :ok, %{s | middleware: new_middleware}}
  end

  def handle_call({:unadvise, position, id}, _from, s) do
    middleware = s.middleware
    hooks = Map.get(middleware, position, [])
    hooks = Enum.reject(hooks, fn {hook_id, _} -> hook_id == id end)
    new_middleware = Map.put(middleware, position, hooks)
    {:reply, :ok, %{s | middleware: new_middleware}}
  end

  def handle_call({:unadvise_all, :all}, _from, s) do
    {:reply, :ok, %{s | middleware: %{before: [], after: [], around: []}}}
  end

  def handle_call({:unadvise_all, position}, _from, s) do
    new_middleware = Map.put(s.middleware, position, [])
    {:reply, :ok, %{s | middleware: new_middleware}}
  end

  def handle_call({:on_crash, handler_fn}, _from, s) do
    {:reply, :ok, %{s | crash_handler: handler_fn}}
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
      knowledge: s.knowledge,
      handler_fn: s.handler_fn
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
      result = handler_fn.(msg, state) |> Mixtape.Bridge.to_elixir()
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

  # --- Middleware helpers ---

  defp run_before_hooks(hooks, msg, state) do
    for {_id, fun} <- hooks do
      try do
        fun.(msg, state)
      rescue
        _ -> :ok
      end
    end
  end

  defp run_after_hooks(hooks, msg, old_state, new_state) do
    for {_id, fun} <- hooks do
      try do
        fun.(msg, old_state, new_state)
      rescue
        _ -> :ok
      end
    end
  end

  defp apply_around_hooks([], handler_fn), do: handler_fn

  defp apply_around_hooks(hooks, handler_fn) do
    Enum.reduce(hooks, handler_fn, fn {_id, wrapper}, inner ->
      fn msg, state -> wrapper.(inner, msg, state) end
    end)
  end

  # --- Crash strategy ---

  defp handle_crash_strategy(s, crash_record, msg, new_knowledge, _meta) do
    strategy =
      if s.crash_handler do
        try do
          s.crash_handler.(crash_record)
        rescue
          _ -> :rollback
        end
      else
        :rollback
      end

    case strategy do
      :rollback ->
        %{s |
          handler_fn: s.last_good_fn,
          source: s.last_good_source,
          crashes: [crash_record | s.crashes],
          knowledge: new_knowledge
        }

      :skip ->
        emit(:crash_strategy, s, %{strategy: :skip})
        %{s |
          crashes: [crash_record | s.crashes],
          knowledge: new_knowledge
        }

      :retry ->
        emit(:crash_strategy, s, %{strategy: :retry})
        # Re-run with same handler. If it crashes again, fall back to rollback.
        case try_handle(s.handler_fn, msg, s.state, s.version) do
          {:ok, new_state, _} ->
            emit(:msg, s, %{status: :ok, origin: :retry})
            %{s |
              state: new_state,
              last_good_fn: s.handler_fn,
              last_good_source: s.source,
              crashes: [crash_record | s.crashes],
              knowledge: update_knowledge_success(new_knowledge, msg, new_state, 0, s.version)
            }

          {:crashed, _} ->
            %{s |
              handler_fn: s.last_good_fn,
              source: s.last_good_source,
              crashes: [crash_record | s.crashes],
              knowledge: new_knowledge
            }
        end

      {:use_value, replacement_state} ->
        emit(:crash_strategy, s, %{strategy: :use_value})
        %{s |
          state: replacement_state,
          crashes: [crash_record | s.crashes],
          knowledge: new_knowledge
        }

      {:fix, code_string} ->
        emit(:crash_strategy, s, %{strategy: :fix, source_preview: String.slice(code_string, 0..59)})
        try do
          new_fn = compile_source(code_string)
          new_version = s.version + 1
          fixed_knowledge = put_in(new_knowledge, [:source_history, new_version], code_string)

          case try_handle(new_fn, msg, s.state, new_version) do
            {:ok, new_state, _} ->
              %{s |
                handler_fn: new_fn,
                source: code_string,
                version: new_version,
                state: new_state,
                last_good_fn: new_fn,
                last_good_source: code_string,
                crashes: [crash_record | s.crashes],
                knowledge: update_knowledge_success(fixed_knowledge, msg, new_state, 0, new_version)
              }

            {:crashed, _} ->
              %{s |
                handler_fn: s.last_good_fn,
                source: s.last_good_source,
                crashes: [crash_record | s.crashes],
                knowledge: new_knowledge
              }
          end
        rescue
          _ ->
            %{s |
              handler_fn: s.last_good_fn,
              source: s.last_good_source,
              crashes: [crash_record | s.crashes],
              knowledge: new_knowledge
            }
        end

      _ ->
        # Unknown strategy, fall back to rollback
        %{s |
          handler_fn: s.last_good_fn,
          source: s.last_good_source,
          crashes: [crash_record | s.crashes],
          knowledge: new_knowledge
        }
    end
  end

  # --- Causal tracing ---

  defp maybe_add_trace_id(extra, %{trace_id: nil}), do: extra
  defp maybe_add_trace_id(extra, %{trace_id: trace_id}), do: Map.put(extra, :trace_id, trace_id)
  defp maybe_add_trace_id(extra, _), do: extra

  # --- State path helpers ---

  defp put_in_path(state, [key], value) when is_map(state) do
    Map.put(state, key, value)
  end

  defp put_in_path(state, path, value) when is_map(state) and is_list(path) do
    put_in(state, Enum.map(path, &Access.key(&1, nil)), value)
  end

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

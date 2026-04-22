defmodule Mixtape.Web.ApiRouter do
  @moduledoc "Agent observability API — list, inspect, send, trace, become, eval."
  use Plug.Router

  plug Plug.Parsers, parsers: [:json], json_decoder: Jason
  plug :match
  plug :dispatch

  get "/agents" do
    agents =
      Mixtape.Registry.list_all()
      |> Enum.map(fn {name, pid} ->
        alive = Process.alive?(pid)
        info = if alive, do: Process.info(pid, [:memory, :message_queue_len, :reductions]), else: []
        %{name: name, pid: inspect(pid), alive: alive,
          memory: info[:memory], queue: info[:message_queue_len], reductions: info[:reductions]}
      end)
      |> Enum.sort_by(& &1.name)

    json(conn, 200, agents)
  end

  get "/agents/:name" do
    with_agent(conn, name, fn agent, pid ->
      state = Mixtape.AgentServer.ask(agent)
      source = safe(fn -> Mixtape.AgentServer.get_source(agent) end)
      snapshot = safe(fn -> Mixtape.AgentServer.get_snapshot(agent) end)
      knowledge = safe(fn -> Mixtape.AgentServer.get_knowledge(agent) end)
      crashes = safe(fn -> Mixtape.AgentServer.get_crashes(agent) end)
      info = Process.info(pid, [:memory, :message_queue_len, :reductions, :heap_size, :stack_size, :status])

      schema = Mixtape.Trace.extract_actions(source)

      json(conn, 200, %{
        name: name, pid: inspect(pid), alive: Process.alive?(pid),
        state: san(state), source: source,
        source_file: find_source_file(name),
        handler_version: dig(snapshot, [:version]),
        knowledge: san(knowledge), crashes: san(crashes || []),
        actions: schema.actions,
        process: %{memory: info[:memory], queue: info[:message_queue_len],
                   reductions: info[:reductions], heap_size: info[:heap_size],
                   stack_size: info[:stack_size], status: info[:status]}
      })
    end)
  end

  post "/agents/:name/send" do
    with_agent(conn, name, fn agent, pid ->
      msg = atomize(conn.body_params["msg"] || conn.body_params)
      pre = Process.info(pid, [:reductions, :memory])
      t0 = :erlang.monotonic_time(:microsecond)
      result = Mixtape.AgentServer.send_msg(agent, msg)
      dur = :erlang.monotonic_time(:microsecond) - t0
      post_info = Process.info(pid, [:reductions, :memory])

      {tag, state} = case result do
        {:ok, s} -> {"ok", s}
        {:crashed, c} -> {"crashed", c}
      end

      json(conn, 200, %{result: tag, state: san(state), duration_us: dur,
        reductions: (post_info[:reductions] || 0) - (pre[:reductions] || 0),
        memory_delta: (post_info[:memory] || 0) - (pre[:memory] || 0)})
    end)
  end

  post "/agents/:name/trace" do
    with_agent(conn, name, fn agent, _pid ->
      msg = atomize(conn.body_params["msg"] || conn.body_params)

      trace = try do
        Mixtape.Trace.send(agent, msg)
      rescue
        e -> %{error: Exception.message(e), bindings: [], source: nil,
               state_before: nil, state_after: nil, duration_us: 0}
      end

      source = trace[:source] || safe(fn -> Mixtape.AgentServer.get_source(agent) end)

      # Pre-processed, ready-to-render data
      annotated_lines = if source && trace[:bindings] do
        Mixtape.Trace.annotate(trace, msg) |> san()
      else
        []
      end

      state_diff = Mixtape.Trace.diff_state(trace[:state_before], trace[:state_after]) |> san()
      schema = Mixtape.Trace.extract_actions(source)

      json(conn, 200, %{
        source: source,
        source_file: find_source_file(name),
        msg: san(msg),
        error: trace[:error],
        # Pre-annotated: lines with bindings placed, zones computed, result inserted
        annotated_lines: annotated_lines,
        # Pre-diffed: list of %{key, change, before, after}
        state_diff: state_diff,
        # Pre-parsed: action names + fields per action
        actions: schema.actions,
        # Raw data still available for custom rendering
        bindings: fmt_bindings(trace[:bindings] || []),
        state_before: san(trace[:state_before]),
        state_after: san(trace[:state_after]),
        duration_us: trace[:duration_us] || 0
      })
    end)
  end

  post "/agents/:name/become" do
    with_agent(conn, name, fn agent, _pid ->
      source = conn.body_params["source"]

      try do
        Mixtape.AgentServer.become_from_string(agent, source, origin: :console)
        snapshot = safe(fn -> Mixtape.AgentServer.get_snapshot(agent) end)
        json(conn, 200, %{ok: true, version: dig(snapshot, [:version])})
      rescue
        e -> json(conn, 422, %{error: Exception.message(e)})
      end
    end)
  end

  get "/agents/:name/probe" do
    with_agent(conn, name, fn agent, _pid ->
      latest = safe(fn -> Mixtape.Instruments.Probe.latest(agent) end)
      series = safe(fn -> Mixtape.Instruments.Probe.series(agent, last: 120_000) end) || []
      json(conn, 200, %{latest: latest, count: length(series), series: series})
    end)
  end

  post "/agents/:name/eval" do
    with_agent(conn, name, fn agent, _pid ->
      expr = conn.body_params["expr"] || ""
      raw_bindings = conn.body_params["bindings"] || %{}
      state = Mixtape.AgentServer.ask(agent)

      # Trace-produced sentinels we silently drop rather than reject —
      # they're artifacts of Mixtape.Trace, not something the caller wrote.
      skip = ~w(case-dispatch if-test result)

      # Partition into allowed (valid identifier or skip) vs. rejected.
      # Binding names get splatted into generated Clojerl source, so anything
      # that isn't a plain identifier must fail loudly rather than disappear.
      {allowed, rejected} =
        raw_bindings
        |> Map.to_list()
        |> Enum.split_with(fn
          {k, _} when is_binary(k) -> k in skip or valid_binding_name?(k)
          _ -> false
        end)

      rejected_names = Enum.map(rejected, fn {k, _} -> to_string(k) end)

      if rejected_names != [] do
        json(conn, 400, %{
          error: "invalid binding name(s); only [A-Za-z][A-Za-z0-9_-]* allowed",
          rejected: rejected_names
        })
      else
        # All values live in one fixed pdict slot — no dynamic atoms minted.
        safe =
          allowed
          |> Enum.reject(fn {k, _} -> k in skip end)
          |> Map.new()
          |> Map.put("state", state)

        pdict_key = :_mixtape_eval_bindings
        :erlang.put(pdict_key, safe)

        try do
          let_pairs =
            safe
            |> Enum.map(fn {k, _} ->
              clje_sym = String.replace(k, "_", "-")
              ~s|#{clje_sym} (erlang/map_get #{inspect(k)} (erlang/get :_mixtape_eval_bindings))|
            end)
            |> Enum.join(" ")

          wrapped = "(let [#{let_pairs}] #{expr})"
          result = Mixtape.Bridge.eval(wrapped) |> Mixtape.Bridge.to_elixir()
          json(conn, 200, %{result: san(result)})
        rescue
          e -> json(conn, 200, %{error: Exception.message(e)})
        after
          :erlang.erase(pdict_key)
        end
      end
    end)
  end

  post "/eval" do
    expr = conn.body_params["expr"] || ""
    try do
      result = Mixtape.Bridge.eval(expr) |> Mixtape.Bridge.to_elixir()
      json(conn, 200, %{result: san(result)})
    rescue
      e -> json(conn, 200, %{error: Exception.message(e)})
    end
  end

  match _ do
    json(conn, 404, %{error: "not found"})
  end

  # --- Helpers ---

  @source_cache :mixtape_source_file_cache

  # Short-circuit unknown agent names with a 404 before touching the registry.
  # Using `to_existing_atom` means clients can't grow the atom table through
  # URL paths.
  defp with_agent(conn, name, fun) do
    case to_agent(name) do
      nil ->
        json(conn, 404, %{error: "agent not found: #{name}"})

      agent ->
        case Mixtape.Registry.lookup(agent) do
          {:ok, pid} -> fun.(agent, pid)
          :error -> json(conn, 404, %{error: "agent not found: #{name}"})
        end
    end
  end

  defp to_agent(name) do
    try do
      String.to_existing_atom(name)
    rescue
      ArgumentError -> nil
    end
  end

  # Keys and string values get atomized only when the atom already exists.
  # This keeps clients from growing the atom table by sending novel strings.
  # Handlers that want to dispatch on a new atom need to introduce it in
  # their own code first (which interns the atom at compile time).
  defp atomize(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(k) -> {safe_atom(k), atomize(v)}
      {k, v} -> {k, atomize(v)}
    end)
  end
  defp atomize(list) when is_list(list), do: Enum.map(list, &atomize/1)
  defp atomize(s) when is_binary(s), do: safe_atom(s)
  defp atomize(other), do: other

  defp safe_atom(s) when is_binary(s) do
    try do
      String.to_existing_atom(s)
    rescue
      ArgumentError -> s
    end
  end

  defp valid_binding_name?(s) when is_binary(s),
    do: Regex.match?(~r/^[A-Za-z][A-Za-z0-9_-]*$/, s)

  defp fmt_bindings(bindings) do
    bindings
    |> Enum.map(fn
      {name, value, step} -> %{name: to_string(name), value: san(value), step: step}
      {name, value} -> %{name: to_string(name), value: san(value), step: nil}
      %{name: n, value: v} = m -> %{name: to_string(n), value: san(v), step: m[:step]}
    end)
    |> Enum.sort_by(& &1[:step])
  end

  # Lookup `clje/**/*.clje` for the file that declares this agent. Hit on
  # every agent/trace request in a UI, so cache by name in ETS (no TTL — the
  # clje_paths layout changes across restarts, not at runtime).
  defp find_source_file(name) do
    ensure_source_cache()

    case :ets.lookup(@source_cache, name) do
      [{^name, path}] ->
        path

      [] ->
        path = compute_source_file(name)
        :ets.insert(@source_cache, {name, path})
        path
    end
  end

  defp compute_source_file(name) do
    pattern = ":name :#{name}"
    Mixtape.Runtime.clje_paths()
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*.clje")))
    |> Enum.find(fn path ->
      File.read!(path) |> String.contains?(pattern)
    end)
  end

  defp ensure_source_cache do
    if :ets.whereis(@source_cache) == :undefined do
      try do
        :ets.new(@source_cache, [:named_table, :public, :set, read_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp safe(fun), do: (try do fun.() rescue _ -> nil end)

  defp dig(nil, _), do: nil
  defp dig(map, keys) when is_map(map) do
    Enum.reduce_while(keys, map, fn k, acc ->
      case acc do
        %{^k => v} -> {:cont, v}
        _ -> {:halt, nil}
      end
    end)
  end
  defp dig(_, _), do: nil

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp san(data) when is_map(data) do
    data |> Map.drop([:__struct__]) |> Map.new(fn {k, v} -> {k, san(v)} end)
  end
  defp san(%MapSet{} = ms), do: MapSet.to_list(ms)
  defp san(data) when is_list(data), do: Enum.map(data, &san/1)
  defp san(data) when is_tuple(data), do: data |> Tuple.to_list() |> san()
  defp san(pid) when is_pid(pid), do: inspect(pid)
  defp san(data), do: data
end

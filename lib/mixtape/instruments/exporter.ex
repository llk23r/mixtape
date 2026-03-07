defmodule Mixtape.Instruments.Exporter do
  @moduledoc """
  Prometheus metrics exporter — serves `/metrics` for scraping.

  Zero external dependencies. Uses OTP's `:gen_tcp` for HTTP.
  Reads from Probe (gauges), Monitor (counters), and Catalog (agent stats).

  Opt-in — not started automatically. Call `start/1` when you want it.

      # Start on default port 9568
      Mixtape.Instruments.Exporter.start()

      # Custom port
      Mixtape.Instruments.Exporter.start(port: 9090)

      # Prometheus scrape config:
      #   - job_name: 'mixtape'
      #     static_configs:
      #       - targets: ['localhost:9568']

      # curl localhost:9568/metrics
      # HELP mixtape_agent_memory_bytes Current memory usage per agent
      # TYPE mixtape_agent_memory_bytes gauge
      # mixtape_agent_memory_bytes{agent="counter"} 5784
      # ...

      Mixtape.Instruments.Exporter.stop()
  """

  use GenServer
  require Logger

  @default_port 9568

  # --- Public API ---

  @doc """
  Start the Prometheus exporter.

  Options:
    - `:port` — HTTP port to listen on (default: #{@default_port})
  """
  def start(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Stop the exporter."
  def stop do
    GenServer.stop(__MODULE__)
  end

  @doc "Get the current metrics as a Prometheus text string (without HTTP)."
  def collect do
    render_metrics()
  end

  @doc "Check if the exporter is running."
  def running? do
    Process.whereis(__MODULE__) != nil
  end

  # --- Callbacks ---

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, @default_port)

    case :gen_tcp.listen(port, [
      :binary,
      active: false,
      reuseaddr: true,
      backlog: 16,
      packet: :http_bin
    ]) do
      {:ok, listen_socket} ->
        Logger.info("[Instruments.Exporter] Serving /metrics on http://localhost:#{port}")
        send(self(), :accept)
        {:ok, %{listen: listen_socket, port: port}}

      {:error, reason} ->
        {:stop, {:listen_failed, reason}}
    end
  end

  @impl true
  def handle_info(:accept, state) do
    me = self()
    listen = state.listen

    spawn(fn ->
      try do
        case :gen_tcp.accept(listen, 5000) do
          {:ok, socket} ->
            serve_request(socket)

          {:error, :timeout} ->
            :ok

          {:error, _reason} ->
            :ok
        end
      rescue
        _ -> :ok
      after
        send(me, :accept)
      end
    end)

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen)
    :ok
  end

  # --- HTTP handling ---

  defp serve_request(socket) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, {:http_request, :GET, {:abs_path, "/metrics"}, _version}} ->
        # Drain remaining headers
        drain_headers(socket)

        body = render_metrics()
        response = [
          "HTTP/1.1 200 OK\r\n",
          "Content-Type: text/plain; version=0.0.4; charset=utf-8\r\n",
          "Content-Length: #{byte_size(body)}\r\n",
          "Connection: close\r\n",
          "\r\n",
          body
        ]

        :inet.setopts(socket, [packet: :raw])
        :gen_tcp.send(socket, response)

      {:ok, {:http_request, :GET, {:abs_path, "/"}, _version}} ->
        drain_headers(socket)
        body = "Mixtape Instruments Exporter\n\nGET /metrics for Prometheus scraping\n"
        response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"
        :inet.setopts(socket, [packet: :raw])
        :gen_tcp.send(socket, response)

      {:ok, {:http_request, _method, _path, _version}} ->
        drain_headers(socket)
        :inet.setopts(socket, [packet: :raw])
        :gen_tcp.send(socket, "HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")

      _ ->
        :ok
    end

    :gen_tcp.close(socket)
  end

  defp drain_headers(socket) do
    case :gen_tcp.recv(socket, 0, 2000) do
      {:ok, :http_eoh} -> :ok
      {:ok, {:http_header, _, _, _, _}} -> drain_headers(socket)
      _ -> :ok
    end
  end

  # --- Metrics collection + rendering ---

  defp render_metrics do
    lines = []

    # Agent resource metrics (from Probe or live snapshot)
    lines = lines ++ agent_resource_metrics()

    # Agent lifecycle metrics (from Catalog)
    lines = lines ++ agent_lifecycle_metrics()

    # System alert metrics (from Monitor)
    lines = lines ++ system_alert_metrics()

    # System-wide gauges
    lines = lines ++ system_gauges()

    Enum.join(lines, "\n") <> "\n"
  end

  defp agent_resource_metrics do
    agents = safe_catalog()

    # For tracked agents, use Probe latest (has time-series history).
    # For untracked agents, take a live snapshot.
    metrics =
      Enum.flat_map(agents, fn agent ->
        name = Atom.to_string(agent.name)
        pid = agent.pid

        sample =
          if agent.alive do
            case Mixtape.Instruments.Probe.latest(agent.name) do
              nil ->
                # Not tracked — take live snapshot
                info = Process.info(pid, [:memory, :reductions, :message_queue_len, :heap_size, :stack_size])
                if info do
                  %{
                    memory: info[:memory],
                    reductions: info[:reductions],
                    message_queue_len: info[:message_queue_len],
                    heap_size: info[:heap_size],
                    stack_size: info[:stack_size]
                  }
                end

              probe_sample ->
                probe_sample
            end
          end

        if sample do
          [
            metric_line("mixtape_agent_memory_bytes", name, sample.memory),
            metric_line("mixtape_agent_reductions_total", name, sample.reductions),
            metric_line("mixtape_agent_message_queue_length", name, sample.message_queue_len),
            metric_line("mixtape_agent_heap_size_words", name, sample.heap_size),
            metric_line("mixtape_agent_stack_size_words", name, sample.stack_size)
          ]
        else
          []
        end
      end)

    if metrics == [] do
      []
    else
      [
        "# HELP mixtape_agent_memory_bytes Current process memory in bytes",
        "# TYPE mixtape_agent_memory_bytes gauge",
        "# HELP mixtape_agent_reductions_total Reduction count (proportional to CPU work)",
        "# TYPE mixtape_agent_reductions_total counter",
        "# HELP mixtape_agent_message_queue_length Messages waiting in process mailbox",
        "# TYPE mixtape_agent_message_queue_length gauge",
        "# HELP mixtape_agent_heap_size_words Process heap size in words",
        "# TYPE mixtape_agent_heap_size_words gauge",
        "# HELP mixtape_agent_stack_size_words Process stack size in words",
        "# TYPE mixtape_agent_stack_size_words gauge"
        | metrics
      ]
    end
  end

  defp agent_lifecycle_metrics do
    agents = safe_catalog()

    metrics =
      Enum.flat_map(agents, fn agent ->
        name = Atom.to_string(agent.name)

        [
          metric_line("mixtape_agent_messages_processed_total", name, agent.msgs_processed || 0),
          metric_line("mixtape_agent_crashes_total", name, agent.crash_count || 0),
          metric_line("mixtape_agent_handler_version", name, agent.version || 1),
          metric_line("mixtape_agent_alive", name, if(agent.alive, do: 1, else: 0))
        ]
      end)

    if metrics == [] do
      []
    else
      [
        "# HELP mixtape_agent_messages_processed_total Total messages processed",
        "# TYPE mixtape_agent_messages_processed_total counter",
        "# HELP mixtape_agent_crashes_total Total crash count",
        "# TYPE mixtape_agent_crashes_total counter",
        "# HELP mixtape_agent_handler_version Current handler version number",
        "# TYPE mixtape_agent_handler_version gauge",
        "# HELP mixtape_agent_alive Whether agent process is alive (1=alive, 0=dead)",
        "# TYPE mixtape_agent_alive gauge"
        | metrics
      ]
    end
  end

  defp system_alert_metrics do
    summary =
      try do
        Mixtape.Instruments.Monitor.summary()
      rescue
        _ -> %{}
      end

    if map_size(summary) == 0 do
      [
        "# HELP mixtape_system_alerts_total System monitor alerts by type",
        "# TYPE mixtape_system_alerts_total counter"
      ]
    else
      header = [
        "# HELP mixtape_system_alerts_total System monitor alerts by type",
        "# TYPE mixtape_system_alerts_total counter"
      ]

      lines =
        Enum.map(summary, fn {alert_type, count} ->
          "mixtape_system_alerts_total{alert=\"#{alert_type}\"} #{count}"
        end)

      header ++ lines
    end
  end

  defp system_gauges do
    agents = safe_catalog()
    alive = Enum.count(agents, & &1.alive)

    tracked =
      try do
        length(Mixtape.Instruments.Probe.tracked())
      rescue
        _ -> 0
      end

    active_sessions =
      try do
        Mixtape.Instruments.Session.list()
        |> Enum.count(& &1.recording)
      rescue
        _ -> 0
      end

    # BEAM system metrics
    mem = :erlang.memory()

    [
      "# HELP mixtape_agents_total Total registered agents",
      "# TYPE mixtape_agents_total gauge",
      "mixtape_agents_total #{length(agents)}",
      "# HELP mixtape_agents_alive Alive agent count",
      "# TYPE mixtape_agents_alive gauge",
      "mixtape_agents_alive #{alive}",
      "# HELP mixtape_probe_tracked_agents Number of agents being sampled by Probe",
      "# TYPE mixtape_probe_tracked_agents gauge",
      "mixtape_probe_tracked_agents #{tracked}",
      "# HELP mixtape_recording_sessions_active Active recording sessions",
      "# TYPE mixtape_recording_sessions_active gauge",
      "mixtape_recording_sessions_active #{active_sessions}",
      "# HELP beam_memory_bytes BEAM VM memory usage by type",
      "# TYPE beam_memory_bytes gauge",
      "beam_memory_bytes{type=\"total\"} #{mem[:total]}",
      "beam_memory_bytes{type=\"processes\"} #{mem[:processes]}",
      "beam_memory_bytes{type=\"ets\"} #{mem[:ets]}",
      "beam_memory_bytes{type=\"binary\"} #{mem[:binary]}",
      "beam_memory_bytes{type=\"atom\"} #{mem[:atom]}",
      "beam_memory_bytes{type=\"code\"} #{mem[:code]}",
      "# HELP beam_process_count Total BEAM processes",
      "# TYPE beam_process_count gauge",
      "beam_process_count #{:erlang.system_info(:process_count)}",
      "# HELP beam_run_queue_length Processes waiting to be scheduled",
      "# TYPE beam_run_queue_length gauge",
      "beam_run_queue_length #{:erlang.statistics(:run_queue)}"
    ]
  end

  defp metric_line(name, agent_label, value) do
    "#{name}{agent=\"#{agent_label}\"} #{value}"
  end

  defp safe_catalog do
    try do
      Mixtape.Catalog.list()
    rescue
      _ -> []
    end
  end
end

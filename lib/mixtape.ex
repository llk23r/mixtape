defmodule Mixtape do
  @moduledoc """
  Mixtape v2. Four things exist: a Cell, a Log, a Wire, and a Name.

  Read `SOUL.md` first. This module is the whole write surface. Everything you
  might want to read is a file under the root.
  """

  alias Mixtape.{Flusher, Gen, Log}
  alias Mixtape.Kernel, as: K

  @doc "Start the system on a root directory. Every Cell found there starts again."
  def boot(root, opts \\ []) do
    root = Path.expand(root)
    if ms = opts[:anchor_ms], do: :persistent_term.put(:mx_anchor_ms, ms), else: :persistent_term.erase(:mx_anchor_ms)

    # A copy of another system is not started by mistake: the two would go on apart.
    if why = Mixtape.Receive.standby(root), do: {:error, {:standby, why}}, else: boot_here(root, opts)
  end

  defp boot_here(root, opts) do
    children = [
      # First, before anything of the root is read.
      %{id: Mixtape.Lock, start: {Mixtape.Lock, :start_link, [root]}},
      %{id: Mixtape.Forget, start: {Mixtape.Forget, :start_link, [opts]}},
      %{id: Gen, start: {Gen, :start_link, [opts]}},
      %{id: K, start: {K, :start_link, [[root: root]]}},
      %{id: Flusher, start: {Flusher, :start_link, [opts]}},
      %{id: Mixtape.Copy, start: {Mixtape.Copy, :start_link, [opts]}},
      Mixtape.Door.child_spec(root)
    ]

    # The system outlives whoever booted it. `halt/0` is how it stops.
    # They share what is in memory, so none goes on without the others: if one dies, all
    # start again from the disk, as after a crash.
    with {:ok, sup} <- Supervisor.start_link(children, strategy: :one_for_all, name: Mixtape.Sup) do
      Process.unlink(sup)
      # Dying again and again, the system gives up. A VM that is there only to run it must
      # not stay behind looking alive: it ends, and whoever watches it starts it again.
      if Application.get_env(:mixtape, :exit_on_halt), do: spawn(fn -> end_with(sup) end)
      {:ok, sup}
    end
  end

  @doc """
  Be the system on `root`, in a VM that is there for nothing else (`mx run`, `mx up`).

  The VM ends with the system: with 0 after `mx down` or the signal a server sends to
  stop something (TERM), and with 1 when the system cannot start or gives up, so that
  whatever watches it can start it again.
  """
  def main(root) do
    Process.flag(:trap_exit, true)
    Application.put_env(:mixtape, :exit_on_halt, true)

    case boot(root) do
      {:ok, _} ->
        {:ok, _} = System.trap_signal(:sigterm, fn -> stop_and_exit() end)
        IO.puts("mixtape: running on #{Path.expand(root)}")

      {:error, why} ->
        IO.puts(:stderr, "mixtape: could not start: #{say(why)}")
        System.halt(1)
    end
  end

  defp stop_and_exit do
    halt()
    System.halt(0)
  end

  defp say({:shutdown, {:failed_to_start_child, _, why}}), do: say(why)
  defp say({kind, text}) when kind in [:already_running, :no_lock, :standby, :format], do: text
  defp say({%{__exception__: true} = e, [_ | _] = stack}), do: Exception.format(:error, e, Enum.take(stack, 6))
  defp say(why), do: inspect(why, limit: 20)

  defp end_with(sup) do
    ref = Process.monitor(sup)

    receive do
      {:DOWN, ^ref, _, _, why} ->
        unless :persistent_term.get(:mx_halted, false) do
          IO.puts(:stderr, "mixtape: the system died and could not start again: #{inspect(why, limit: 20)}")
          System.halt(1)
        end
    end
  end

  @doc "Stop the system: kill every Cell, then write everything to disk."
  def halt do
    :persistent_term.put(:mx_halted, true)
    :ok = GenServer.call(K, :halt, 60_000)
    Supervisor.stop(Mixtape.Sup)
  end

  @doc "Store a program. Returns `{:ok, hash}`."
  def gen(source), do: Gen.put(source)

  @doc "Create a Cell at `path` running program `hash`."
  def spawn(path, hash, limits \\ %{}) do
    # The program is built and gives its first state here, not in the kernel.
    with {:ok, state} <- Gen.first(hash), do: call({:spawn, path, hash, state, limits})
  end

  @doc """
  Bind `from`'s output `out` to `to`'s input `inn`. `cap` is how many unread lines the
  wire holds. With `delay`, each line is read no earlier than that many milliseconds
  after it was written: a Cell wired to itself this way can wake itself later.
  """
  def wire(from, out, to, inn, cap \\ 1024, delay \\ nil), do: call({:wire, from, out, to, inn, cap, delay})

  @doc "Give `to` an input named `inn` that the outside world writes with `send/4`."
  def inlet(to, inn, cap \\ 1024), do: call({:inlet, to, inn, cap})

  @doc """
  Make a log an input of `to`, named `inn`. `log` is "events" (every Cell's events),
  "<cell>:steps", "<cell>:events", "<cell>:ctl", "<cell>:out/<name>" or "<cell>:in/<name>".
  """
  def follow(log, to, inn), do: call({:follow, log_path(log), to, inn})

  @doc false
  def log_path("events"), do: "events.log"
  def log_path(spec) do
    case String.split(spec, ":", parts: 2) do
      [cell, what] -> K.rel(cell, what <> ".log")
      _ -> spec
    end
  end

  @doc "Bind `from`'s output `out` to a plain log that no Cell reads. Returns `{:ok, log path}`."
  def tap(from, out), do: call({:tap, from, out})

  @doc """
  Cut a wire, an inlet, a tap or a follow: `what` is `in/NAME` or `out/NAME`. Nothing more
  is written to it, and what is on it is still read. The name can then be wired again.
  """
  def unwire(path, what), do: call({:unwire, path, what})

  @doc """
  Keep a copy of everything on another disk: `to` is a command that ends in `mx receive DIR`
  (`Mixtape.Copy`). `nil` ends it.
  """
  def copy(to, wait \\ true)
  def copy(nil, _), do: call({:copy, nil})
  def copy(to, wait), do: call({:copy, to, wait})

  @doc "A backup of the running system in a new directory. A system can be started on it."
  def backup(to), do: Mixtape.Snapshot.backup(:persistent_term.get(:mx_root), to)

  @doc "Remove a Cell and its whole history. Refused while another Cell is wired to it."
  def rm(path), do: call({:rm, path})

  @doc "Write one line to an inlet. Returns `{:ok, id}`, or `{:error, :full}` when the wire is at its cap."
  def send(to, inn, body, trace \\ nil), do: call({:send, to, inn, body, trace})

  @doc ~S|Control a Cell: `%{"op" => "exec", "gen" => hash}`, `%{"op" => "kill"}`, `%{"op" => "limits", "set" => %{...}}`.|
  def ctl(path, %{"op" => "exec"} = cmd) do
    hash = Gen.resolve(cmd["gen"])

    # A program that cannot start is refused before anything is swapped.
    with {:ok, _} <- if(hash, do: Gen.first(hash), else: {:error, "no generation #{cmd["gen"]}"}), do: call({:ctl, path, cmd})
  end

  def ctl(path, cmd), do: call({:ctl, path, cmd})

  @doc "The live state of a Cell, between two steps: `%{n: steps done, state: ..., gen: hash}`."
  def peek(path, tries \\ 400) do
    case :ets.lookup(:mx_cells, path) do
      [{_, pid, _, _}] when is_pid(pid) and tries > 0 ->
        ref = Process.monitor(pid)
        Kernel.send(pid, {:peek, self(), ref})

        receive do
          {^ref, reply} ->
            Process.demonitor(ref, [:flush])
            reply

          {:DOWN, ^ref, _, _, _} ->
            # the Cell died before answering: ask the process that replaced it
            Process.sleep(5)
            peek(path, tries - 1)
        end

      [_] when tries > 0 ->
        Process.sleep(5)
        peek(path, tries - 1)

      _ ->
        nil
    end
  end

  @doc "Make everything written so far safe. `:ok`, or `{:error, why}` when the disk refuses."
  def sync, do: Flusher.sync()

  @doc "Steps a Cell has finished."
  def n(path), do: :atomics.get(K.slots(path), Mixtape.Slots.cell(:n))

  @doc "Unread lines on a Cell's input."
  def backlog(path, inn) do
    log = Log.open(K.rel(path, "in/#{inn}.log"))
    Log.len(log) - Log.consumed(log)
  end

  defp call(msg), do: GenServer.call(K, {:do, msg}, 30_000)
end

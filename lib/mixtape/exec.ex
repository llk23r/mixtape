defmodule Mixtape.Exec do
  @moduledoc """
  The step of a Cell whose program is an outside command.

  One request, one run, one answer:

      the request body, as JSON, is the program's first argument
      the program prints its answer as JSON on standard output and exits 0

  The program also gets `MX_ID` (the request's id, stable if it is asked again),
  `MX_TRACE`, `MX_CELL`, `MX_N`, `MX_ROOT` (the system's directory, so it can reach
  the door), and `MX_FILES`, a directory of its own to put files in. It starts in
  that directory.

  An outside program always answers. Whatever happens out there comes back as a
  line on the Cell's `reply` wire, and every reply carries its request under `re`:

      {"re": request, ...what the program printed}     it exited 0 and printed JSON
      {"re": request, "error": "exit 2: ..."}          it failed
      {"re": request, "error": "answer is not JSON: ..."}
      {"re": request, "error": "no answer in 300 ms"}  it ran past the Cell's time_ms

  What it is set up with comes from its parent, not from the program's text: the limit
  `"env": {"APP": "..."}` is in its environment, and changing it starts it again.

  A file it made goes on as a name, not as bytes in a line. It puts the file in
  `MX_FILES` and answers `"keep": {"shot": "a.png"}`; the reply then carries
  `"kept": {"shot": name}`, and a Cell sent that name can read it (`Mixtape.Kept`).
  Another outside program finds it at `$MX_ROOT/kept/<name>`.

  The world cannot be replayed, so recovery never runs an answered request again.
  A request whose answer never reached the wire is asked again, which means a
  program can run twice for one request: name what it writes after `MX_ID`.

  ## A program that stays

  With the limit `"stay": true` the program is started once and kept, like a filter on
  a pipe: each request is one line of JSON on its standard input, and it prints one
  line of JSON for each, in order.

      in:   {"id": the request's id, "n": step, "trace": trace, "body": the request}
      out:  the answer, as one line

  It gets `MX_CELL`, `MX_FILES` and `MX_ROOT` once, at its start. It is for a program
  that is slow to start or holds something open (a connection, a session): nothing is
  started per request. It lives no longer than it should: it is ended when its Cell
  dies, when the Cell is given another program, and when it does not answer in time
  (the next request starts a new one). The same promises hold: every request gets
  exactly one reply, carrying the request.
  """

  alias Mixtape.Kept

  # The slot where the Cell says which OS process it is waiting for, so the kernel
  # can end that process if the Cell dies first.
  @os_pid 9

  @doc "Run the program for one request and return the reply."
  def run(file, body, ctx, %{limits: %{"stay" => true}} = cell), do: ask(file, body, ctx, cell)

  def run(file, body, ctx, %{dir: dir, slots: slots, limits: limits, path: path}) do
    files = Path.join(dir, "files")
    File.mkdir_p!(files)
    err = Path.join(dir, "stderr")
    budget = Map.get(limits, "time_ms", 30_000)

    env = env(limits, MX_ID: ctx.id, MX_TRACE: ctx.trace, MX_CELL: path, MX_N: ctx.n, MX_FILES: files, MX_ROOT: root())

    # `exec` makes the program take the shell's place, so the pid we hold is the program's.
    args = ["-c", ~S(exec "$1" "$2" 2>"$3"), "sh", file, JSON.encode!(body), err]
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, :hide, args: args, env: env, cd: files])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> 0
      end

    :atomics.put(slots, @os_pid, os_pid)
    outcome = collect(port, [], System.monotonic_time(:millisecond) + budget)

    reply =
      case outcome do
        {:exit, 0, out} ->
          out |> parse() |> Kept.take(root(), files)

        {:exit, code, out} ->
          %{"error" => "exit #{code}: #{tail(err, out)}"}

        :timeout ->
          kill(os_pid, file)
          close(port)
          %{"error" => "no answer in #{budget} ms"}
      end

    :atomics.put(slots, @os_pid, 0)
    File.rm(err)
    Map.put(reply, "re", body)
  end

  # ------------------------------------------------------------- a program that stays

  # The Cell's process owns the program, so the program's pipe closes with the Cell. The
  # kernel also holds its pid (the same slot as for a one-request program) and ends it
  # if the Cell dies.
  defp ask(file, body, ctx, %{dir: dir, slots: slots, limits: limits, path: path}) do
    budget = Map.get(limits, "time_ms", 30_000)
    {port, os_pid} = living(file, dir, slots, path, limits)
    # Anything it said when nobody had asked is not an answer to this request.
    drain(port)
    Port.command(port, [JSON.encode!(%{"id" => ctx.id, "n" => ctx.n, "trace" => ctx.trace, "body" => body}), ?\n])

    reply =
      case line(port, [], System.monotonic_time(:millisecond) + budget) do
        {:line, text} ->
          text |> parse() |> Kept.take(root(), Path.join(dir, "files"))

        {:exit, code, out} ->
          forget(slots)
          %{"error" => "exit #{code}: #{tail(Path.join(dir, "stderr"), out)}"}

        :timeout ->
          # It may be stuck for good: end it. The next request starts a new one.
          kill(os_pid, file)
          close(port)
          forget(slots)
          %{"error" => "no answer in #{budget} ms"}
      end

    Map.put(reply, "re", body)
  end

  # The program this Cell keeps, started if there is none, or if the Cell now has another program.
  defp living(file, dir, slots, path, limits) do
    case Process.get(:mx_stay) do
      {port, os_pid, ^file} ->
        if Port.info(port), do: {port, os_pid}, else: start(file, dir, slots, path, limits)

      {port, os_pid, old} ->
        kill(os_pid, old)
        close(port)
        start(file, dir, slots, path, limits)

      nil ->
        start(file, dir, slots, path, limits)
    end
  end

  defp start(file, dir, slots, path, limits) do
    files = Path.join(dir, "files")
    File.mkdir_p!(files)
    err = Path.join(dir, "stderr")
    File.write!(err, "")
    env = env(limits, MX_CELL: path, MX_FILES: files, MX_ROOT: root())
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, :hide, args: ["-c", ~S(exec "$1" 2>>"$2"), "sh", file, err], env: env, cd: files])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> 0
      end

    :atomics.put(slots, @os_pid, os_pid)
    Process.put(:mx_stay, {port, os_pid, file})
    {port, os_pid}
  end

  # What its parent gave it (the limit `env`), then what the kernel tells every program.
  defp env(limits, own) do
    for {k, v} <- Enum.to_list(limits["env"] || %{}) ++ own, do: {to_charlist(to_string(k)), to_charlist(to_string(v))}
  end

  defp root, do: :persistent_term.get(:mx_root)

  @doc "What is wrong with an `env` a parent wants to give, or nil."
  def env_problem(nil), do: nil

  def env_problem(%{} = env) do
    Enum.find_value(env, fn {k, v} ->
      cond do
        not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, k) -> "env: #{inspect(k)} is not a variable name"
        String.starts_with?(k, "MX_") -> "env: #{k} is the kernel's to set (names starting with MX_ are)"
        not is_binary(v) or String.contains?(v, <<0>>) -> "env: the value of #{k} must be a string"
        true -> nil
      end
    end)
  end

  def env_problem(_), do: "env is an object of names and strings"

  defp forget(slots) do
    Process.delete(:mx_stay)
    :atomics.put(slots, @os_pid, 0)
  end

  defp drain(port) do
    receive do
      {^port, {:data, _}} -> drain(port)
    after
      0 -> :ok
    end
  end

  # One line from the program: everything up to the first newline.
  defp line(port, acc, deadline) do
    receive do
      {^port, {:data, data}} ->
        case :binary.split(data, "\n") do
          [last, _rest] -> {:line, IO.iodata_to_binary(Enum.reverse([last | acc]))}
          [part] -> line(port, [part | acc], deadline)
        end

      {^port, {:exit_status, code}} ->
        {:exit, code, acc |> Enum.reverse() |> IO.iodata_to_binary()}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end

  defp collect(port, acc, deadline) do
    receive do
      {^port, {:data, data}} -> collect(port, [data | acc], deadline)
      {^port, {:exit_status, code}} -> {:exit, code, acc |> Enum.reverse() |> IO.iodata_to_binary()}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end

  defp parse(out) do
    case out |> String.trim() |> JSON.decode() do
      {:ok, %{} = answer} -> answer
      {:ok, other} -> %{"out" => other}
      _ -> if String.trim(out) == "", do: %{}, else: %{"error" => "answer is not JSON: #{String.slice(String.trim(out), 0, 200)}"}
    end
  end

  defp tail(err, out) do
    text =
      case File.read(err) do
        {:ok, t} when t != "" -> t
        _ -> out
      end

    text |> String.trim() |> String.slice(-300, 300)
  end

  defp close(port) do
    try do
      Port.close(port)
    rescue
      _ -> :ok
    end

    receive do
      {^port, _} -> :ok
    after
      0 -> :ok
    end
  end

  @doc """
  End an outside program and anything it started. Only if the process with that pid
  is still running this program: a pid can be handed to someone else.
  """
  def kill(os_pid, file) when is_integer(os_pid) and os_pid > 0 do
    script = ~S(ps -ww -o command= -p "$1" | grep -qF "$2" && { pkill -9 -P "$1"; kill -9 "$1"; }; true)
    System.cmd("/bin/sh", ["-c", script, "sh", "#{os_pid}", file], stderr_to_stdout: true)
    :ok
  end

  def kill(_os_pid, _file), do: :ok
end

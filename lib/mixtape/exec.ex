defmodule Mixtape.Exec do
  @moduledoc """
  The step of a Cell whose program is an outside command.

  One request, one run, one answer:

      the request body, as JSON, is the program's first argument
      the program prints its answer as JSON on standard output and exits 0

  The program also gets `MX_ID` (the request's id, stable if it is asked again),
  `MX_TRACE`, `MX_CELL`, `MX_N`, `MX_ROOT` (the system's directory: of it, the
  program may read only `kept/`, see `walls/0`), and `MX_FILES`, a directory of its
  own to put files in. It starts in that directory.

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

  # The program's own shell writes down its pid, then becomes the program, behind its wall.
  @once ~S(echo $$ >"$2"; e=$1; shift 2; exec "$@" 2>"$e")
  @stay ~S(echo $$ >"$2"; e=$1; shift 2; exec "$@" 2>>"$e")

  # $1 is the process group, $2 the root. Linux is read through /proc, because a small
  # server often has no `ps`.
  @kill ~S"""
  if [ -r /proc/self/stat ]; then
    group() { cat /proc/[0-9]*/stat 2>/dev/null | awk -v g="$1" '{ pid = $1; sub(/^.*\) /, ""); if ($3 == g && $1 != "Z") print pid }'; }
    ours() { cat "/proc/$1/cmdline" "/proc/$1/environ" 2>/dev/null | tr '\0' '\n' | grep -qF -e "$2/gen/" -e "MX_FILES=$2/cells/"; }
  else
    group() { ps -A -o pid=,pgid=,stat= | awk -v g="$1" '$2 == g && $3 !~ /^Z/ { print $1 }'; }
    ours() { ps -Eww -o command= -p "$1" | grep -qF -e "$2/gen/" -e "MX_FILES=$2/cells/"; }
  fi
  for p in $(group "$1"); do
    if ours "$p" "$2"; then
      kill -9 -- "-$1"
      n=0
      while [ -n "$(group "$1")" ] && [ $n -lt 100 ]; do n=$((n + 1)); sleep 0.02; done
      break
    fi
  done
  """

  @doc "Run the program for one request and return the reply."
  def run(file, body, ctx, cell) do
    Mixtape.Unnamed.spoken()
    if cell.limits["stay"] == true, do: ask(file, body, ctx, cell), else: once(file, body, ctx, cell)
  end

  defp once(file, body, ctx, %{dir: dir, slots: slots, limits: limits, path: path}) do
    files = Path.join(dir, "files")
    File.mkdir_p!(files)
    err = Path.join(dir, "stderr")
    budget = Map.get(limits, "time_ms", 30_000)

    env = env(limits, MX_ID: ctx.id, MX_TRACE: ctx.trace, MX_CELL: path, MX_N: ctx.n, MX_FILES: files, MX_ROOT: root())

    # `exec` makes the program take the shell's place, so the pid we hold is the program's.
    running = Path.join(dir, "running")
    args = ["-c", @once, "sh", err, running] ++ wall(file, files, limits) ++ [file, JSON.encode!(body)]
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
          kill(os_pid)
          close(port)
          %{"error" => "no answer in #{budget} ms"}
      end

    :atomics.put(slots, @os_pid, 0)
    File.rm(running)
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
          kill(os_pid)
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

      {port, os_pid, _old} ->
        kill(os_pid)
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
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, :hide, args: ["-c", @stay, "sh", err, Path.join(dir, "running")] ++ wall(file, files, limits) ++ [file], env: env, cd: files])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> 0
      end

    :atomics.put(slots, @os_pid, os_pid)
    Process.put(:mx_stay, {port, os_pid, file})
    {port, os_pid}
  end

  # ------------------------------------------------------------------- the wall

  @sandbox "/usr/bin/sandbox-exec"

  @doc """
  Can outside programs be walled in here? Asked once, at start: `:ok`, or why not.
  A program behind its wall writes only its own `files/`, reads only those, kept files
  and its own text, and touches nothing else of the system: not its logs, its programs,
  its door. The rest of the machine and the network are the world it is for. With the
  limit `"door": true` it may also read the system and talk to its door, as an operator
  does, and still write nothing of it.
  """
  def walls do
    why =
      cond do
        not File.exists?(@sandbox) -> "this system has no #{@sandbox} (only macOS is walled so far)"
        match?({_, 0}, System.cmd(@sandbox, ["-p", "(version 1)(allow default)", "/usr/bin/true"], stderr_to_stdout: true)) -> nil
        true -> "#{@sandbox} does not work here (inside another sandbox?)"
      end

    :persistent_term.put(:mx_walls, why == nil)
    if why, do: {:error, why}, else: :ok
  end

  defp wall(file, files, limits) do
    if :persistent_term.get(:mx_walls, false) do
      root = real(root())
      q = fn path -> ~s(") <> String.replace(String.replace(path, "\\", "\\\\"), ~s("), ~s(\\")) <> ~s(") end
      door = real(Mixtape.Door.socket_path(root()))

      own =
        if limits["door"] == true,
          do: "(allow file-read* (subpath #{q.(root)}))",
          else: "(deny network-outbound (remote unix-socket (path-literal #{q.(door)})))"

      profile = """
      (version 1)
      (allow default)
      (deny file-read* file-write* (subpath #{q.(root)}))
      (allow file-read* (subpath #{q.(Path.join(root, "kept"))}) (literal #{q.(real(file))}))
      (allow file-read* file-write* (subpath #{q.(real(files))}))
      #{own}
      """

      [@sandbox, "-p", profile]
    else
      []
    end
  end

  # The path with every link followed, as the sandbox sees it (/tmp is /private/tmp on macOS).
  defp real(path) do
    path
    |> Path.expand()
    |> Path.split()
    |> Enum.reduce("/", fn part, at ->
      next = Path.join(at, part)

      case File.read_link(next) do
        {:ok, to} -> real(Path.expand(to, at))
        _ -> next
      end
    end)
  end

  @doc "What is wrong with the limits a parent wants an outside program to have, or nil."
  def problem(limits) do
    env_problem(limits["env"]) || if(Map.has_key?(limits, "door") and not is_boolean(limits["door"]), do: "door is true or false")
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
  End an outside program and everything it started that is still in its process group.

  A pid can have been handed to someone else since. So the group is ended only if one
  process in it is ours: it runs a program of this system, or was started by one (it has
  its `MX_FILES`, which a program that put another in its place has too).
  """
  def kill(os_pid) when is_integer(os_pid) and os_pid > 1 do
    System.cmd("/bin/sh", ["-c", @kill, "sh", "#{os_pid}", root()], stderr_to_stdout: true)
    :ok
  end

  def kill(_os_pid), do: :ok

  @doc """
  End the program a Cell's directory says is running, if there is one. The program's own
  shell wrote its pid there before it became the program, so a program that ran when the
  whole system died is found at the next start.
  """
  def leftover(dir) do
    file = Path.join(dir, "running")

    with {:ok, text} <- File.read(file) do
      with {pid, _} <- Integer.parse(text), do: kill(pid)
      File.rm(file)
    end

    :ok
  end
end

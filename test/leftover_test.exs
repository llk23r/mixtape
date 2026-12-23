defmodule Mixtape.LeftoverTest do
  @moduledoc """
  Guard: nothing an outside program started is still there after the system died.

  The system runs in its own VM and is killed with `kill -9` while outside programs run:
  one for a request and one that stays, each with a child of its own, and one that put
  another program in its place. The next start ends them all before any Cell runs, and
  the request that was out is asked again. A process that only happens to have a pid
  written down is left alone.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case

  @moduletag timeout: 60_000 * Mixtape.Case.slow()

  # Each says its pid and its child's in a file, then waits far longer than the test.
  @once ~S"""
  #!/bin/sh
  sleep 300 &
  echo "$$ $!" >> "$MX_FILES/pids"
  [ $(wc -l < "$MX_FILES/pids") -gt 1 ] && { kill $!; echo '{"answered": true}'; exit 0; }
  trap '' TERM HUP
  wait
  """

  @stays ~S"""
  #!/bin/sh
  trap '' TERM HUP PIPE
  sleep 300 </dev/null >/dev/null 2>&1 &
  echo "$$ $!" >> "$MX_FILES/pids"
  while read -r line; do echo '{"ok": true}'; done
  sleep 300
  """

  @becomes ~S"""
  #!/usr/bin/env python3
  import os, sys
  open(os.environ["MX_FILES"] + "/pids", "a").write(f"{os.getpid()}\n")
  if len(open(os.environ["MX_FILES"] + "/pids").readlines()) > 1: print("{}"); sys.exit(0)
  os.execvp(sys.executable, ["python3", "-c", "import time; time.sleep(300)"])
  """

  defp mx(root, args) do
    {out, _} = System.cmd(Path.expand("bin/mx"), args, env: [{"MX_ROOT", root}], stderr_to_stdout: true)
    String.trim(out)
  end

  defp pids(root, cell) do
    case File.read(Path.join(root, "cells/l/#{cell}/files/pids")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&String.split/1)
      _ -> []
    end
  end

  # A process that ended and was not collected yet does not count as there.
  defp there?(pid) do
    {out, _} = System.cmd("sh", ["-c", "ps -o stat= -p #{pid}"], stderr_to_stdout: true)
    out != "" and not String.starts_with?(String.trim(out), "Z")
  end

  test "a system killed while its outside programs run ends them all at the next start, and only them" do
    root = fresh_root("left")
    File.mkdir_p!(root)
    vm = fn -> with({:ok, pid} <- root |> Path.join("pid") |> File.read(), do: String.trim(pid), else: (_ -> "")) end
    bystander = Port.open({:spawn_executable, "/bin/sleep"}, args: ["300"])
    {:os_pid, innocent} = Port.info(bystander, :os_pid)

    on_exit(fn ->
      ours = [vm.(), "#{innocent}"] ++ List.flatten(for c <- ~w(once stays becomes), do: pids(root, c))
      for pid <- ours, pid != "", do: System.cmd("kill", ["-9", pid], stderr_to_stdout: true)
    end)

    assert mx(root, ["up"]) =~ "up:"

    for {name, source, limits} <- [{"once", @once, "{}"}, {"stays", @stays, ~s({"stay": true})}, {"becomes", @becomes, "{}"}] do
      file = Path.join(root, name)
      File.write!(file, source)
      assert mx(root, ["spawn", "/l/#{name}", file, limits]) == ~s({"ok":true})
      mx(root, ["inlet", "/l/#{name}", "ask"])
      mx(root, ["tap", "/l/#{name}", "reply"])
      assert mx(root, ["send", "/l/#{name}", "ask", ~s({"q": 1})]) =~ "ok"
    end

    wait_until("the programs to run", 10_000, fn -> Enum.all?(~w(once stays becomes), &(pids(root, &1) != [])) and mx(root, ["n", "/l/stays"]) == ~s({"ok":1}) end)
    before = List.flatten(for c <- ~w(once stays becomes), do: hd(pids(root, c)))
    assert length(before) == 5 and Enum.all?(before, &there?/1)

    System.cmd("kill", ["-9", vm.()])
    Process.sleep(200)
    assert Enum.count(before, &there?/1) >= 3, "the crash itself does not end them, or this guard shows nothing"

    # A Cell with nothing running, and a file that names somebody else's process.
    File.write!(Path.join(root, "cells/l/stays/in/note"), "")
    other = Path.join(root, "bystander.sh")
    File.write!(other, "#!/bin/sh\necho '{}'\n")
    File.mkdir_p!(Path.join(root, "cells/l/other"))
    for f <- ~w(gen limits wires state.0), do: File.cp!(Path.join(root, "cells/l/once/#{f}"), Path.join(root, "cells/l/other/#{f}"))
    File.write!(Path.join(root, "cells/l/other/wires"), ~s({"in":{},"out":{}}))
    File.write!(Path.join(root, "cells/l/other/running"), "#{innocent}\n")

    assert mx(root, ["up"]) =~ "up:"
    assert Enum.filter(before, &there?/1) == [], "programs of the system that died are still running"
    assert there?(innocent), "a process that is not ours was killed"

    # What was asked and not answered is asked again, and answered once.
    for c <- ~w(once becomes), do: wait_until("#{c} to answer", 10_000, fn -> mx(root, ["n", "/l/#{c}"]) == ~s({"ok":1}) end)
    assert mx(root, ["down"]) == "down"
    # A Cell whose program is outside has a state like any other, which never changes.
    assert Mixtape.Tools.state(root, "/l/once").state == nil
    for c <- ~w(once stays becomes), do: assert(length(lines(root, "cells/l/#{c}/out/reply.log")) == 1)
    assert List.flatten(for c <- ~w(once stays becomes), do: pids(root, c)) |> Enum.filter(&there?/1) == [], "a stop leaves nothing"
  end
end

defmodule Mixtape.CopyTest do
  @moduledoc """
  Guard: the machine is gone, and the copy goes on.

  The copy is kept by the real `mx receive`, a VM of its own at the other end of a pipe.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case
  alias Mixtape.{Copy, Forget, Tools}

  @moduletag timeout: 120_000 * Mixtape.Case.slow()
  setup do
    on_exit(fn -> if Process.whereis(Mixtape.Sup), do: Supervisor.stop(Mixtape.Sup) end)
  end

  @chain ~S'''
  def init, do: 0

  def step(h, body, _ctx) do
    h = :erlang.phash2({h, body["i"]})
    {h, [{"out", %{"h" => h}}]}
  end
  '''
  @sink ~S'''
  def init, do: 0
  def step(h, body, _ctx), do: {:erlang.phash2({h, body["h"]}), []}
  '''
  @camera ~S'''
  #!/bin/sh
  head -c 20000 /dev/zero > "$MX_FILES/a"
  echo "$MX_ID" >> "$MX_FILES/a"
  echo '{"keep":{"shot":"a"}}'
  '''

  defp expected(n) do
    Enum.reduce(1..n//1, {0, 0}, fn i, {w, s} -> (w = :erlang.phash2({w, i}); {w, :erlang.phash2({s, w})}) end)
  end

  defp receive_at(dir), do: "'#{Path.expand("bin/mx")}' receive '#{dir}'"
  defp live?, do: match?({:ok, %{"live" => true}}, Copy.status()) and Copy.here?()
  defp whole!, do: wait_until("the copy to be whole", 30_000, fn -> live?() and Mixtape.sync() == :ok end)

  # It tried to begin a copy again, and was told no by whoever starts to receive there.
  defp refused!, do: wait_until("it to be refused", 20_000, fn -> match?({:ok, %{"why" => "there is a system at the copy's place already" <> _}}, Copy.status()) end)

  defp there(dir) do
    root = Path.expand(dir)
    {:ok, name} = File.read_link(root)
    real = Path.join(Path.dirname(root), name)
    ours(real)
  end

  defp ours(root) do
    for file <- Path.wildcard(Path.join(root, "**"), match_dot: true), File.regular?(file), rel = Path.relative_to(file, root), Mixtape.Snapshot.ours?(rel), into: %{} do
      {rel, {:crypto.hash(:sha256, File.read!(file)), Bitwise.band(File.stat!(file).mode, 0o777)}}
    end
  end

  # Everything that moves files about: forgetting, sealing, kept files, a Cell that comes and goes.
  defp system(limits \\ %{"keep_mb" => 0.05, "ckpt" => 8}) do
    :ok = Mixtape.spawn("/w/chain", gen!(@chain), limits)
    :ok = Mixtape.spawn("/w/sink", gen!(@sink), limits)
    :ok = Mixtape.inlet("/w/chain", "in")
    :ok = Mixtape.wire("/w/chain", "out", "/w/sink", "in", 64)
    :ok = Mixtape.spawn("/w/camera", gen!(@camera), limits)
    :ok = Mixtape.inlet("/w/camera", "ask")
    {:ok, _} = Mixtape.tap("/w/camera", "reply")
  end

  defp feed(from, to) do
    for i <- from..to do
      until(fn -> Mixtape.send("/w/chain", "in", %{"i" => i, "pad" => String.duplicate("x", 100)}) end)
      if rem(i, 150) == 0, do: until(fn -> Mixtape.send("/w/camera", "ask", %{"i" => i}) end)

      if rem(i, 200) == 0 do
        cell = "/w/passing#{rem(i, 3)}"
        until(fn -> Mixtape.spawn(cell, gen!(@sink)) end)
        until(fn -> Mixtape.inlet(cell, "in") end)
        until(fn -> Mixtape.send(cell, "in", %{"h" => i}) end)
        until(fn -> Mixtape.rm(cell) end)
        Mixtape.ctl("/w/sink", %{"op" => "kill"})
      end
    end
  end

  # Refused while the wire is full or the copy is away: not taken, so said again.
  defp until(fun) do
    case fun.() do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, _} -> (Process.sleep(1); until(fun))
    end
  end

  test "file for file the same, begun and begun again in the middle of everything" do
    root = fresh_root("copy")
    to = Path.join(fresh_root("copy-there"), "shop")
    # A copy that does not answer in time is begun again; on a busy machine it gets longer.
    {:ok, _} = Mixtape.boot(root, flush_ms: 3, forget_ms: 20, anchor_ms: 20, kept_ms: 50, copy_again_ms: 50, copy_ms: patience(10_000))
    system()
    feed(1, 1500)
    me = self()
    # Taken while all this goes on.
    more = fn more, i -> receive(do: (:enough -> send(me, {:fed, i})), after: (0 -> (feed(i + 1, i + 200); more.(more, i + 200)))) end
    feeder = spawn_link(fn -> more.(more, 1500) end)
    :ok = Mixtape.copy(receive_at(to))
    whole!()
    {_, pid} = {nil, receiver(to)}
    System.cmd("kill", ["-9", "#{pid}"])
    wait_until("it to be missed", 5_000, fn -> not live?() end)
    whole!()
    send(feeder, :enough)
    n = receive(do: ({:fed, n} -> n), after: (60_000 -> flunk("it did not go on")))
    wait_until("all of it", 20_000, fn -> Mixtape.n("/w/sink") == n end)
    # A Cell saves what it did soon after there is nothing more to do.
    saved = fn cell -> root |> Path.join("cells/w/#{cell}") |> Mixtape.Kernel.checkpoints() |> Enum.max() end
    wait_until("both to be saved", 5_000, fn -> saved.("chain") > n - 8 and saved.("sink") > n - 8 end)
    # At rest, and all of it passed on.
    Mixtape.halt()
    a = ours(root)
    b = there(to)
    # The last thing said while it stops can be too late for the copy. Nobody was promised it.
    [ja, jb] = for dir <- [root, to], do: File.read!(Path.join(dir, "journal"))
    assert String.starts_with?(ja, jb), "the journal there (#{byte_size(jb)} bytes) is not the beginning of the one here (#{byte_size(ja)})"
    late = for <<_::binary-size(byte_size(jb)), rest::binary>> <- [ja], rest != "", {path, _, lines} <- Mixtape.Flusher.replay(rest, Mixtape.Log.read_cut(root)["journal"], [], &[{&1, &2, &3} | &4]), do: {path, lines}
    assert Enum.all?(late, &(Path.basename(elem(&1, 0)) == "events.log")), "more than an event came too late: #{inspect(late)}"
    if late != [], do: IO.puts("\n    too late for the copy: #{inspect(late, printable_limit: 120)}")
    differ = for k <- Map.keys(Map.merge(a, b)), k != "journal", a[k] != b[k], do: k
    assert differ == [], "not the same there: #{inspect(differ)}"
    assert map_size(a) > 40
    whys = for %{"ev" => "copy_lost"} = e <- Tools.lines(root, "events.log"), do: e["why"]
    lost = length(whys)
    assert lost == 1, "it was cut once, and began again #{lost} times: #{inspect(whys)}"
    IO.puts("\n    copy guard: #{map_size(a)} files the same, byte for byte, after the way there was cut #{lost} time(s)")
  end

  defp receiver(to) do
    {out, _} = System.cmd("sh", ["-c", "ps -A -o pid=,command= | grep -F 'Mixtape.Receive.main' | grep -F -- '#{to}' | grep beam | grep -v grep | awk '{print $1}'"])
    [pid] = String.split(out)
    String.to_integer(pid)
  end

  test "the machine dies at any moment: the copy has everything that was promised, and is exact" do
    lost =
      for round <- 1..4 do
        root = fresh_root("dies")
        to = Path.join(fresh_root("dies-there"), "shop")
        port = Port.open({:spawn_executable, Path.expand("bin/mx")}, [:binary, :exit_status, :stderr_to_stdout, args: ["run"], env: [{~c"MX_ROOT", to_charlist(root)}]])
        {:os_pid, vm} = Port.info(port, :os_pid)
        on_exit(fn -> System.cmd("kill", ["-9", "#{vm}"], stderr_to_stdout: true) end)
        wait_until("it to be up", 20_000, fn -> match?({:ok, _}, File.read(Path.join(root, "door"))) end)
        {:ok, sock} = :gen_tcp.connect({:local, root |> Path.join("door") |> File.read!() |> String.trim()}, 0, [:binary, packet: :line, active: false])

        ask = fn m ->
          with :ok <- :gen_tcp.send(sock, JSON.encode!(m) <> "\n"), {:ok, said} <- :gen_tcp.recv(sock, 0, patience(20_000)), do: JSON.decode!(said), else: (_ -> :gone)
        end

        for {cell, source} <- [{"/w/chain", @chain}, {"/w/sink", @sink}] do
          %{"ok" => hash} = ask.(%{op: "gen", source: source})
          %{"ok" => true} = ask.(%{op: "spawn", cell: cell, gen: hash, limits: %{"keep_mb" => 0.05, "ckpt" => 8}})
        end

        %{"ok" => true} = ask.(%{op: "inlet", to: "/w/chain", in: "in"})
        %{"ok" => true} = ask.(%{op: "wire", from: "/w/chain", out: "out", to: "/w/sink", in: "in", cap: 64})
        %{"ok" => true} = ask.(%{op: "copy", to: receive_at(to)})
        wait_until("the copy to be whole", 30_000, fn -> match?(%{"ok" => %{"live" => true}}, ask.(%{op: "copy"})) end)
        spawn(fn -> Process.sleep(patience(200 + 350 * round + Enum.random(0..60))); System.cmd("kill", ["-9", "#{vm}"]) end)

        # What it was told is safe, until it says no more.
        feed = fn feed, i, promised ->
          case ask.(%{op: "send", to: "/w/chain", in: "in", body: %{"i" => i, "pad" => String.duplicate("x", 200)}, sync: rem(i, 7) == 0}) do
            %{"ok" => _} -> feed.(feed, i + 1, if(rem(i, 7) == 0, do: i, else: promised))
            %{"error" => ":full"} -> (Process.sleep(1); feed.(feed, i, promised))
            :gone -> promised
          end
        end

        promised = feed.(feed, 1, 0)
        assert promised > 20

        # A copy is not started by mistake.
        assert {:error, {:standby, why}} = Mixtape.boot(to)
        assert why =~ "mx takeover" or why =~ "still being received"
        {said, code} = System.cmd(Path.expand("bin/mx"), ["takeover", to], stderr_to_stdout: true)
        assert code == 0, said
        {:ok, _} = Mixtape.boot(to)
        have = Mixtape.Log.len(Mixtape.Log.open("cells/w/chain/in/in.log"))
        assert have >= promised, "#{have} lines are there of #{promised} that were promised (#{to})"
        wait_until("both Cells at #{have} (#{to})", 10_000, fn -> Mixtape.n("/w/chain") == have and Mixtape.n("/w/sink") == have end)
        {w, s} = expected(have)
        assert Mixtape.peek("/w/chain").state == w and Mixtape.peek("/w/sink").state == s
        Mixtape.sync()
        refute Enum.find(Tools.lines(to, "events.log"), &(&1["ev"] in ["broken", "diverged", "step_failed"]))
        # And it goes on.
        for i <- (have + 1)..(have + 50), do: send!("/w/chain", "in", %{"i" => i})
        wait_until("it to go on", 5_000, fn -> Mixtape.n("/w/sink") == have + 50 end)
        Mixtape.halt()
        {promised, have - promised}
      end

    IO.puts("\n    copy guard: the machine killed #{length(lost)} times, after #{inspect(Enum.map(lost, &elem(&1, 0)))} promised lines: none missing")
  end

  test "cut off from its copy it promises nothing, takes nothing in and does nothing out there; taken over, never again" do
    root = fresh_root("alone")
    to = Path.join(fresh_root("alone-there"), "shop")
    {:ok, _} = Mixtape.boot(root, copy_ms: 1500, copy_again_ms: 50)
    :ok = Mixtape.spawn("/p/slow", gen!(@sink))
    :ok = Mixtape.spawn("/p/pays", gen!("#!/bin/sh\necho \"$MX_ID\" >> \"$MX_FILES/paid\"\necho '{}'\n"))
    :ok = Mixtape.inlet("/p/pays", "ask", 100)
    {:ok, _} = Mixtape.tap("/p/pays", "reply")
    paid = fn -> with({:ok, t} <- File.read(Path.join(root, "cells/p/pays/files/paid")), do: length(String.split(t)), else: (_ -> 0)) end
    :ok = Mixtape.copy(receive_at(to))
    whole!()
    send!("/p/pays", "ask", 1)
    wait_until("the first", 5_000, fn -> paid.() == 1 end)

    # The way there hangs: nothing comes back, nothing is closed.
    pid = receiver(to)
    System.cmd("kill", ["-STOP", "#{pid}"])
    {:ok, _} = Mixtape.send("/p/pays", "ask", 2)
    assert {:error, "the copy cannot be reached" <> _} = Mixtape.sync()
    assert {:error, "the copy cannot be reached" <> _} = Mixtape.send("/p/pays", "ask", 3)
    Process.sleep(300)
    assert paid.() == 1, "it acted while its copy knew nothing of it"

    # It is tried again by itself, and then what waited is done.
    whole!()
    wait_until("the second", 10_000, fn -> paid.() == 2 end)

    # Somebody goes on over there. This one must notice and stop promising, for good, and
    # nothing here may be written over what is there.
    assert :ok = Mixtape.Receive.takeover(to)
    wait_until("it to notice", 5_000, fn -> not live?() end)
    assert {:error, _} = Mixtape.sync()
    refused!()
    # Also after a start: it is not known here what was done there since.
    before = ours(Path.expand(to))
    Mixtape.halt()
    {:ok, _} = Mixtape.boot(root, copy_again_ms: 50)
    refused!()
    assert {:error, _} = Mixtape.send("/p/pays", "ask", 4)
    assert paid.() == 2
    assert ours(Path.expand(to)) == before

    # Unless a person says that it goes on alone.
    :ok = Mixtape.copy(nil)
    wait_until("it to go on alone", 5_000, fn -> Mixtape.sync() == :ok end)
    send!("/p/pays", "ask", 5)
    wait_until("the last", 5_000, fn -> paid.() == 3 end)
    Mixtape.halt()
  end

  test "a backup of a running system is one moment of it, and a system starts on it" do
    root = fresh_root("backup")
    {:ok, _} = Mixtape.boot(root, flush_ms: 3, forget_ms: 20, anchor_ms: 20, kept_ms: 50)
    system()
    me = self()
    spawn_link(fn -> feed(1, 4000); send(me, :fed) end)
    dirs = for k <- 1..6 do
      Process.sleep(60)
      :ok = Mixtape.sync()
      at = Mixtape.Log.committed(Mixtape.Log.open("cells/w/chain/in/in.log"))
      to = fresh_root("backup-#{k}")
      {:ok, _} = Mixtape.backup(to)
      {to, at}
    end
    assert {:error, "" <> _} = Mixtape.backup(elem(hd(dirs), 0))
    receive(do: (:fed -> :ok), after: (60_000 -> flunk("it did not go on")))
    Mixtape.halt()

    for {to, at} <- dirs do
      {:ok, _} = Mixtape.boot(to)
      have = Mixtape.Log.len(Mixtape.Log.open("cells/w/chain/in/in.log"))
      assert have >= at
      wait_until("both Cells at #{have} (#{to})", 10_000, fn -> Mixtape.n("/w/chain") == have and Mixtape.n("/w/sink") == have end)
      {w, s} = expected(have)
      assert Mixtape.peek("/w/chain").state == w and Mixtape.peek("/w/sink").state == s
      refute Enum.find(Tools.lines(to, "events.log"), &(&1["ev"] in ["broken", "diverged", "step_failed"]))
      _ = Forget
      Mixtape.halt()
    end
  end
end

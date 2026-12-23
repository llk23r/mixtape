defmodule Mixtape.ServerTest do
  @moduledoc """
  Guard: Mixtape as a service. One system for one root; a stop signal is a clean stop; a
  system that cannot go on ends its VM and says why, instead of looking alive.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case

  @moduletag timeout: 60_000 * Mixtape.Case.slow()

  defp mx(root, args) do
    {out, code} = System.cmd(Path.expand("bin/mx"), args, env: [{"MX_ROOT", root}], stderr_to_stdout: true)
    {String.trim(out), code}
  end

  # `mx run` as a service manager has it: its own child, whose end it hears of.
  defp service(root) do
    port = Port.open({:spawn_executable, Path.expand("bin/mx")}, [:binary, :exit_status, :stderr_to_stdout, args: ["run"], env: [{~c"MX_ROOT", to_charlist(root)}]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", "#{pid}"], stderr_to_stdout: true) end)
    {port, pid}
  end

  # Until it says so or ends: what it said, and with what it ended.
  defp hear({port, _} = service, until, said \\ "") do
    receive do
      {^port, {:data, text}} -> if((said <> text) =~ until, do: {said <> text, nil}, else: hear(service, until, said <> text))
      {^port, {:exit_status, code}} -> {said, code}
    after
      20_000 -> flunk("nothing more from it. It said: #{said}")
    end
  end

  defp file!(root, name, text) do
    file = Path.join(root, name)
    File.write!(file, text)
    file
  end

  test "a stop signal is a clean stop: nothing that was taken in is lost, and the next start has nothing to repair" do
    root = fresh_root("term")
    one = service(root)
    assert {_, nil} = hear(one, "mixtape: running on")
    wait_until("the door", 5_000, fn -> elem(mx(root, ["sync"]), 1) == 0 end)
    door = root |> Path.join("door") |> File.read!() |> String.trim()
    assert Bitwise.band(File.stat!(door).mode, 0o777) == 0o600, "others could write to the door"
    {_, 0} = mx(root, ["spawn", "/s/sum", file!(root, "sum.ex", "def init, do: 0\ndef step(s, b, _), do: {s + b[\"n\"], []}\n")])
    {_, 0} = mx(root, ["inlet", "/s/sum", "in"])

    # Taken in and not asked to be made safe, right before the signal.
    {:ok, sock} = :gen_tcp.connect({:local, door}, 0, [:binary, packet: :line, active: false])

    for n <- 1..200 do
      :ok = :gen_tcp.send(sock, JSON.encode!(%{"op" => "send", "to" => "/s/sum", "in" => "in", "body" => %{"n" => n}}) <> "\n")
      {:ok, _} = :gen_tcp.recv(sock, 0, patience(5_000))
    end

    System.cmd("kill", ["-TERM", "#{elem(one, 1)}"])
    assert {_, 0} = hear(one, "never says this")
    assert {_, 1} = mx(root, ["sync"])

    two = service(root)
    assert {_, nil} = hear(two, "mixtape: running on")
    wait_until("all of it", 5_000, fn -> elem(mx(root, ["n", "/s/sum"]), 0) == ~s({"ok":200}) end)
    {_, 0} = mx(root, ["sync"])
    refute Enum.any?(lines(root, "events.log"), &(&1["ev"] == "unclean_shutdown"))

    # A second system is refused and the first does not notice.
    assert {said, 1} = hear(service(root), "mixtape: running on")
    assert said =~ "already running on"
    assert {"already up" <> _, 0} = mx(root, ["up"])
    assert {~s({"ok":200}), 0} = mx(root, ["n", "/s/sum"])
    assert {"down", 0} = mx(root, ["down"])
    assert {_, 0} = hear(two, "never says this")
  end

  test "of several that start at the same moment one lives, and a lock left by one killed is nobody's" do
    root = fresh_root("one")

    for _ <- 1..3 do
      heard = for(_ <- 1..3, do: service(root)) |> Enum.map(&{&1, hear(&1, "mixtape: running on")})
      alive = for {service, {_, nil}} <- heard, do: service
      assert length(alive) == 1, "#{length(alive)} systems run on one root: #{inspect(Enum.map(heard, &elem(&1, 1)))}"
      assert Enum.all?(heard, fn {_, {said, code}} -> code == nil or said =~ "already running on" end)
      [{port, pid} = one] = alive
      assert root |> Path.join("pid") |> File.read!() |> String.trim() == "#{pid}"
      System.cmd("kill", ["-9", "#{pid}"])
      assert {_, code} = hear(one, "never says this")
      assert code != 0
      _ = port
    end
  end

  test "the lock itself, taken by four within the same moment, over and over, is only ever one's" do
    # As on a machine with too much to do: whoever goes for it stands still for a while at
    # one step in five, longer than anybody would think of waiting.
    :persistent_term.put(:mx_lock_stall, fn -> if(:rand.uniform(5) == 1, do: Process.sleep(Enum.random(1..80))) end)
    on_exit(fn -> :persistent_term.erase(:mx_lock_stall) end)
    took = for(_ <- 1..40, do: fresh_root("race")) |> Enum.map(fn root -> Task.async(fn -> for _ <- 1..9, do: contest(root) end) end) |> Task.await_many(patience(60_000)) |> List.flatten()
    assert Enum.max(took) == 1, "the lock was had by #{Enum.max(took)} at once, in #{Enum.count(took, &(&1 > 1))} of #{length(took)} contests"
    assert Enum.sum(took) > length(took) * 0.9, "too often nobody got it: #{Enum.sum(took)} of #{length(took)}"
  end

  test "however often somebody looks, the lock stays with whoever has it, until they are gone" do
    root = fresh_root("looked")
    File.mkdir_p!(root)
    Process.flag(:trap_exit, true)
    {:ok, holder} = Mixtape.Lock.start_link(root)
    assert Enum.all?(1..300, fn _ -> Mixtape.Lock.taken?(root) end)
    assert {:error, {:already_running, _}} = Mixtape.Lock.start_link(root)
    Process.exit(holder, :kill)
    wait_until("the lock to be free", 2_000, fn -> not Mixtape.Lock.taken?(root) end)
    assert {:ok, next} = Mixtape.Lock.start_link(root)
    GenServer.stop(next)

    # An older Mixtape's lock is a socket of another kind.
    {:ok, older} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(Path.join(root, "lock"))})
    assert {:error, {:already_running, _}} = Mixtape.Lock.start_link(root)
    :gen_tcp.close(older)
    assert {:ok, _} = Mixtape.Lock.start_link(root)
  end

  # Four go for one lock, each up to 0.4 ms after the first. How many have it then?
  defp contest(root) do
    me = self()
    start = System.monotonic_time(:microsecond) + 1000

    tries =
      for _ <- 1..4 do
        spawn(fn ->
          Process.flag(:trap_exit, true)
          at = start + Enum.random(0..400)
          wait = fn wait -> if(System.monotonic_time(:microsecond) < at, do: wait.(wait)) end
          wait.(wait)
          result = Mixtape.Lock.start_link(root)
          send(me, {self(), result})
          receive(do: (:end -> with({:ok, lock} <- result, do: GenServer.stop(lock))))
          send(me, {self(), :ended})
        end)
      end

    got = for pid <- tries, do: receive(do: ({^pid, result} -> result))
    for pid <- tries, do: send(pid, :end)
    for pid <- tries, do: receive(do: ({^pid, :ended} -> :ok))
    Enum.count(got, &match?({:ok, _}, &1))
  end

  test "a system that cannot start says why and ends; one that keeps dying gives up and ends" do
    root = fresh_root("cannot")
    File.mkdir_p!(root)
    payload = :erlang.term_to_binary([{"events.log", 7, ["{}"]}])
    File.write!(Path.join(root, "journal"), [<<"MXJ1", 0::64, byte_size(payload)::64, :erlang.crc32(payload)::32>>, payload])
    assert {said, 1} = hear(service(root), "mixtape: running on")
    assert said =~ "could not start" and said =~ "the journal goes on at line 7 of events.log"
    assert {said, 1} = mx(root, ["up"])
    assert said =~ "did not come up"

    dying = fresh_root("dying")
    code = ~s|Mixtape.main(hd(System.argv())); for _ <- 1..50 do if p = Process.whereis(Mixtape.Kernel), do: Process.exit(p, :kill); Process.sleep(60) end; Process.sleep(:infinity)|
    task = Task.async(fn -> System.cmd("mix", ["run", "--no-halt", "-e", code, dying], stderr_to_stdout: true) end)
    assert {said, 1} = Task.await(task, 20_000)
    assert said =~ "could not start again"
  end

  test "files written by a newer Mixtape are not read, and not touched; older ones are, and say what they are" do
    # A system from before there was a format: it opens, and is format 1 from then on.
    root = fresh_root("format")
    {:ok, _} = Mixtape.boot(root)
    {:ok, g} = Mixtape.gen("def init, do: 0\ndef step(n, _b, _), do: {n + 1, []}")
    :ok = Mixtape.spawn("/f/c", g)
    :ok = Mixtape.inlet("/f/c", "in")
    for _ <- 1..3, do: {:ok, _} = Mixtape.send("/f/c", "in", %{})
    :ok = Mixtape.sync()
    Mixtape.halt()
    assert File.read!(Path.join(root, "format")) == "1\n"
    File.rm!(Path.join(root, "format"))
    {:ok, _} = Mixtape.boot(root)
    wait_until("it to come back", 5_000, fn -> Mixtape.n("/f/c") == 3 end)
    assert File.read!(Path.join(root, "format")) == "1\n"

    # A backup says its format too.
    to = fresh_root("format-backup")
    {:ok, _} = Mixtape.backup(to)
    assert File.read!(Path.join(to, "format")) == "1\n"
    Mixtape.halt()

    # Written by a newer one: refused in words, and nothing of it changed.
    File.write!(Path.join(root, "format"), "2\n")
    before = for f <- Path.wildcard(Path.join(root, "**"), match_dot: true), File.regular?(f), Path.basename(f) != "door.sock", into: %{}, do: {f, File.read!(f)}
    Process.flag(:trap_exit, true)
    assert {:error, why} = Mixtape.boot(root)
    assert inspect(why) =~ "format 2" and inspect(why) =~ "newer Mixtape"
    after_ = for f <- Path.wildcard(Path.join(root, "**"), match_dot: true), File.regular?(f), Path.basename(f) != "door.sock", into: %{}, do: {f, File.read!(f)}
    assert before == after_, "a refused start changed #{inspect(Map.keys(after_) -- Map.keys(before))} #{inspect(for {f, b} <- before, after_[f] != b, do: f)}"

    {_, 1} = System.cmd(Path.expand("bin/mx"), ["up"], env: [{"MX_ROOT", root}], stderr_to_stdout: true) |> tap(fn {out, _} -> assert out =~ "newer Mixtape" end)
  end
end

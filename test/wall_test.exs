defmodule Mixtape.WallTest do
  @moduledoc """
  Guard: a program's mistake stays its own, and an outside program is walled.

  A program that computes runs inside the system's VM, which has no walls inside it, so it
  is not walled: it is bounded. Compiling it, and each of its steps, has a time and memory
  limit, and one that no longer loads stops its own Cell. An outside program, which can
  come from anyone, runs in its own process behind the operating system's wall.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case

  @moduletag timeout: 60_000 * Mixtape.Case.slow()
  setup do
    on_exit(fn -> if Process.whereis(Mixtape.Sup), do: Supervisor.stop(Mixtape.Sup) end)
  end

  defp step(body), do: "def init, do: 0\ndef step(s, b, ctx), do: " <> body

  test "compiling a program is bounded in time and memory, and the system goes on" do
    root = fresh_root("wall")
    {:ok, _} = Mixtape.boot(root)

    for {said, source} <- [
          {"256 MB",
           "@x length(List.duplicate(0, 100_000_000))\ndef step(s, _b, _), do: {s, []}"},
          {"10 seconds",
           "@x (fn f -> f.(f) end).(fn f -> f.(f) end)\ndef step(s, _b, _), do: {s, []}"}
        ] do
      assert {:error, why} = Mixtape.gen(source)
      assert why =~ said, "#{said}: #{why}"
    end

    assert File.ls!(Path.join(root, "gen")) == [], "nothing refused is kept"
    assert Process.whereis(Mixtape.Kernel)

    # What computes still computes, and reads its context.
    {:ok, g} =
      Mixtape.gen(
        "def init, do: 0\ndef step(n, b, ctx), do: {n + b[\"v\"], [{\"out\", %{\"sum\" => n + b[\"v\"], \"n\" => ctx.n}}]}"
      )

    :ok = Mixtape.spawn("/w/sum", g)
    :ok = Mixtape.inlet("/w/sum", "in")
    {:ok, out} = Mixtape.tap("/w/sum", "out")
    for v <- 1..3, do: {:ok, _} = Mixtape.send("/w/sum", "in", %{"v" => v})

    wait_until("three sums", 5_000, fn ->
      Mixtape.sync() == :ok and length(lines(root, out)) == 3
    end)

    assert List.last(lines(root, out))["body"] == %{"sum" => 6, "n" => 3}
  end

  # Tries everything and says what worked. The system's files are reached through MX_ROOT.
  @probe ~S'''
  #!/bin/sh
  r="$MX_ROOT"
  try() { if eval "$2" >/dev/null 2>&1; then printf '"%s":true,' "$1"; else printf '"%s":false,' "$1"; fi; }
  printf '{'
  try own_write 'echo x > "$MX_FILES/mine" && cat "$MX_FILES/mine"'
  try kept_read 'cat "$r"/kept/*'
  try log_read 'cat "$r/events.log"'
  try log_write 'echo x >> "$r/events.log"'
  try other_write 'echo x > "$r/cells/w/other/files/theirs"'
  try program_write 'echo x >> "$r"/gen/*.ex'
  try kept_remove 'rm "$r"/kept/*'
  try door 'printf "{\"op\":\"n\",\"cell\":\"/w/other\"}\n" | nc -U "$DOOR" | grep -q ok'
  try world 'echo x > "$WORLD/out" && cat "$WORLD/out"'
  printf '"done":true}'
  '''

  test "an outside program reaches its own files, kept files and the world, and nothing else of the system" do
    if Mixtape.Exec.walls() != :ok,
      do: flunk("no walls on this machine: #{inspect(Mixtape.Exec.walls())}")

    # Deep enough that its door is not inside it (a Unix socket's path is short): the
    # wall must close the door itself, not only the directory.
    root = fresh_root("wall-out-" <> String.duplicate("d", 90))
    world = fresh_root("wall-world")
    File.mkdir_p!(world)
    {:ok, _} = Mixtape.boot(root)
    wait_until("the door", 5_000, fn -> File.exists?(Path.join(root, "door")) end)
    refute String.starts_with?(File.read!(Path.join(root, "door")), root)
    {:ok, g} = Mixtape.gen(step("{s, []}"))
    :ok = Mixtape.spawn("/w/other", g)
    File.mkdir_p!(Path.join([root, "cells/w/other/files"]))
    File.mkdir_p!(Path.join(root, "kept"))
    File.write!(Path.join(root, "kept/abc"), "kept bytes")
    {:ok, probe} = Mixtape.gen(@probe)
    before = File.read!(Path.join(root, "events.log"))

    ask = fn cell, limits ->
      # The probe is told where the door is: what it must not reach, it may still know.
      door = root |> Path.join("door") |> File.read!() |> String.trim()

      :ok =
        Mixtape.spawn(cell, probe, Map.put(limits, "env", %{"WORLD" => world, "DOOR" => door}))

      :ok = Mixtape.inlet(cell, "in")
      {:ok, reply} = Mixtape.tap(cell, "reply")
      {:ok, _} = Mixtape.send(cell, "in", %{})

      wait_until("the probe's answer", 10_000, fn ->
        Mixtape.sync() == :ok and lines(root, reply) != []
      end)

      hd(lines(root, reply))["body"]
    end

    got = ask.("/w/probe", %{})
    assert got["done"], inspect(got)
    assert %{"own_write" => true, "kept_read" => true, "world" => true} = got

    assert %{
             "log_read" => false,
             "log_write" => false,
             "other_write" => false,
             "program_write" => false,
             "kept_remove" => false,
             "door" => false
           } = got

    assert File.read!(Path.join(root, "kept/abc")) == "kept bytes"
    assert String.starts_with?(File.read!(Path.join(root, "events.log")), before)

    # An operator's program: it may read the system and use the door, and still writes none of it.
    got = ask.("/w/hand", %{"door" => true})
    assert %{"own_write" => true, "log_read" => true, "door" => true} = got

    assert %{
             "log_write" => false,
             "other_write" => false,
             "program_write" => false,
             "kept_remove" => false
           } = got

    assert {:error, "door is true or false"} = Mixtape.spawn("/w/bad", probe, %{"door" => "yes"})
  end

  test "a stored program that no longer loads stops its own Cell and not the system; the Cell comes back" do
    root = fresh_root("wall-old")
    {:ok, _} = Mixtape.boot(root)
    {:ok, g} = Mixtape.gen(step("{s, []}"))
    {:ok, fine} = Mixtape.gen(step("{s + 1, []}"))

    for cell <- ~w(/w/old /w/new /w/deadly /w/fine) do
      :ok = Mixtape.spawn(cell, if(cell == "/w/fine", do: fine, else: g))
      :ok = Mixtape.inlet(cell, "in")
    end

    Mixtape.halt()

    # The same name, now holding what does not compile (an older Elixir took it, say).
    bad = File.read!(Path.join([root, "gen", g <> ".ex"]))
    File.write!(Path.join([root, "gen", g <> ".ex"]), step("{s, [}"))
    :code.purge(Mixtape.Gen.module(g))
    :code.delete(Mixtape.Gen.module(g))
    {:ok, _} = Mixtape.boot(root)

    broken = fn cell ->
      Enum.any?(lines(root, "events.log"), &(&1["cell"] == cell and &1["ev"] == "broken"))
    end

    wait_until("both to be given up on", 10_000, fn ->
      Mixtape.sync() == :ok and broken.("/w/old") and broken.("/w/new")
    end)

    assert Process.whereis(Mixtape.Kernel), "the system is up"
    old = for e <- lines(root, "events.log"), e["cell"] == "/w/old", do: e

    assert Enum.any?(old, &(&1["ev"] == "died" and &1["why"] =~ "line 2")),
           "it says why"

    {:ok, _} = Mixtape.send("/w/fine", "in", %{})
    wait_until("the other Cell to step", 5_000, fn -> Mixtape.n("/w/fine") == 1 end)

    # It rests longer each time: after three more tries its next is 8 s away.
    tries = fn cell ->
      lines(root, "events.log")
      |> Enum.filter(&(&1["cell"] == cell))
      |> Enum.drop_while(&(&1["ev"] != "broken"))
      |> Enum.count(&(&1["ev"] == "died"))
    end

    wait_until("three more tries", 15_000, fn ->
      Mixtape.sync() == :ok and tries.("/w/new") >= 3
    end)

    # Given a program it can run, a Cell that rests starts at once, not at its next try,
    # which is 8 s after its last death. (Measured on the clock: the patience a busy
    # machine gets must not let the next try pass for the start.)
    last =
      lines(root, "events.log")
      |> Enum.filter(&(&1["cell"] == "/w/new" and &1["ev"] == "died"))
      |> List.last()

    :ok = Mixtape.ctl("/w/new", %{"op" => "exec", "gen" => fine})
    {:ok, _} = Mixtape.send("/w/new", "in", %{})
    wait_until("the Cell given a new program to step", 3_000, fn -> Mixtape.n("/w/new") == 1 end)

    assert System.system_time(:millisecond) < last["at"] + 8_000,
           "it started only at its next try"

    assert Mixtape.n("/w/old") == 0

    # Its deaths before are not counted against a new program: one that dies on the first
    # line is tried again at once, sets it aside after three, and does the next. Counted
    # on, each of the three deaths would rest it 8 s and more.
    wait_until("three more tries", 15_000, fn ->
      Mixtape.sync() == :ok and tries.("/w/deadly") >= 3
    end)

    {:ok, deadly} =
      Mixtape.gen(step("if b[\"die\"], do: Process.exit(self(), :kill), else: {s + 1, []}"))

    {:ok, _} = Mixtape.send("/w/deadly", "in", %{"die" => true})
    {:ok, _} = Mixtape.send("/w/deadly", "in", %{})
    from = System.system_time(:millisecond)
    :ok = Mixtape.ctl("/w/deadly", %{"op" => "exec", "gen" => deadly})
    wait_until("the line after the one that kills", 6_000, fn -> Mixtape.n("/w/deadly") == 2 end)

    assert System.system_time(:millisecond) - from < 8_000,
           "it rested for deaths that were not its own"

    # And what was wrong passing (here, its program as it was), it comes back by itself.
    File.write!(Path.join([root, "gen", g <> ".ex"]), bad)
    {:ok, _} = Mixtape.send("/w/old", "in", %{})

    wait_until("the resting Cell to come back by itself", 10_000, fn ->
      Mixtape.n("/w/old") == 1
    end)
  end

  test "a Cell that says nothing runs bounded in memory and time; null takes a bound away" do
    root = fresh_root("wall-bounds")
    {:ok, _} = Mixtape.boot(root)
    {:ok, g} = Mixtape.gen(step("{s, []}"))
    :ok = Mixtape.spawn("/b/plain", g)
    :ok = Mixtape.spawn("/b/free", g, %{"heap_mb" => nil, "time_ms" => nil})
    pid = fn cell -> :ets.lookup_element(:mx_cells, cell, 2) end
    heap = fn cell -> Process.info(pid.(cell), :max_heap_size) |> elem(1) |> Map.fetch!(:size) end

    wait_until("both to run", 5_000, fn ->
      is_pid(pid.("/b/plain")) and is_pid(pid.("/b/free"))
    end)

    # Asked of OTP's own monitor, which finds it out its own way.
    Mix.ensure_application!(:os_mon)
    {:ok, started} = Application.ensure_all_started(:os_mon)
    machine = :memsup.get_system_memory_data()[:system_total_memory]
    for app <- Enum.reverse(started), do: Application.stop(app)
    half = Mixtape.Limits.defaults()["heap_mb"]
    assert_in_delta half, machine / 2 / 1_048_576, 2
    assert div(heap.("/b/plain") * :erlang.system_info(:wordsize), 1_048_576) == half
    assert Mixtape.Kernel.config("/b/plain").limits["time_ms"] == 30_000
    assert heap.("/b/free") == 0, "null takes the bound away"
    assert Mixtape.Kernel.config("/b/free").limits["time_ms"] == nil
  end

  test "a step that grows past its memory is stopped alone: its line is set aside, its Cell and the others go on" do
    root = fresh_root("wall-grow")
    {:ok, _} = Mixtape.boot(root)

    {:ok, g} =
      Mixtape.gen(
        step(
          "if b[\"grow\"], do: {length(List.duplicate(0, 100_000_000)), []}, else: {s + 1, []}"
        )
      )

    :ok = Mixtape.spawn("/g/grow", g, %{"heap_mb" => 50})
    :ok = Mixtape.spawn("/g/other", g)
    for cell <- ~w(/g/grow /g/other), do: :ok = Mixtape.inlet(cell, "in")
    {:ok, watcher} = Mixtape.gen(File.read!(Path.join(__DIR__, "../examples/ops/health.ex")))
    :ok = Mixtape.spawn("/ops/health", watcher)
    :ok = Mixtape.follow("events", "/ops/health", "events")
    {:ok, alerts} = Mixtape.tap("/ops/health", "alert")
    {:ok, _} = Mixtape.send("/g/grow", "in", %{"grow" => true})
    for cell <- ~w(/g/grow /g/other), do: {:ok, _} = Mixtape.send(cell, "in", %{})

    wait_until("both to go on", 15_000, fn ->
      Mixtape.n("/g/grow") == 2 and Mixtape.n("/g/other") == 1
    end)

    Mixtape.sync()
    died = for %{"ev" => "died"} = e <- lines(root, "events.log"), do: {e["cell"], e["in_step"]}

    assert died == List.duplicate({"/g/grow", true}, 3),
           "three tries, and nobody else: #{inspect(died)}"

    over = fn ->
      Mixtape.sync()
      for %{"ev" => "over_memory"} = e <- lines(root, "events.log"), do: {e["cell"], e["limit"]}
    end

    wait_until("each to be named for what it was", 5_000, fn -> length(over.()) == 3 end)
    assert Enum.uniq(over.()) == [{"/g/grow", 50}]

    said = fn ->
      Mixtape.sync()
      for %{"body" => %{"what" => "over_memory"} = b} <- lines(root, alerts), do: b["next"]
    end

    wait_until("the watcher to say it", 5_000, fn -> said.() != [] end)
    assert said.() == [~s(mx limits /g/grow '{"heap_mb": 100}')], "once, with what to do"

    # Long strings are held outside a process's heap, and count.
    {:ok, strings} =
      Mixtape.gen(
        step("{length(for(i <- 1..200, do: String.duplicate(\"x\", 1_048_576 + i))), []}")
      )

    :ok = Mixtape.spawn("/g/strings", strings, %{"heap_mb" => 50, "attempts" => 1})
    :ok = Mixtape.inlet("/g/strings", "in")
    {:ok, _} = Mixtape.send("/g/strings", "in", %{})
    wait_until("the strings to be too much", 10_000, fn -> {"/g/strings", 50} in over.() end)
  end

  test "no program's code runs in the kernel: a bad one is refused, and the others are answered meanwhile" do
    root = fresh_root("wall-kernel")
    {:ok, _} = Mixtape.boot(root)
    kernel = Process.whereis(Mixtape.Kernel)
    {:ok, g} = Mixtape.gen(step("{s + 1, []}"))
    :ok = Mixtape.spawn("/k/a", g)
    :ok = Mixtape.inlet("/k/a", "in")

    {:ok, raises} = Mixtape.gen("def init, do: raise(\"no\")\ndef step(s, _b, _), do: {s, []}")

    {:ok, loops} =
      Mixtape.gen(
        "def init, do: spin(0)\ndefp spin(n), do: spin(n + 1)\ndef step(s, _b, _), do: {s, []}"
      )

    assert {:error, why} = Mixtape.spawn("/k/raises", raises)
    assert why =~ "no"

    # One stored under an Elixir that took it, which this one does not.
    broken = String.duplicate("0", 16)
    File.write!(Path.join([root, "gen", broken <> ".ex"]), "def step(s, [")
    assert {:error, why} = Mixtape.ctl("/k/a", %{"op" => "exec", "gen" => broken})
    assert why =~ "line 1"
    assert {:error, _} = Mixtape.ctl("/k/a", %{"op" => "exec", "gen" => raises})
    assert Mixtape.Kernel.config("/k/a").gen == g, "nothing was swapped"

    # While one never ends compiling and another never ends starting, a line is taken and read.
    endless = "@x (fn f -> f.(f) end).(fn f -> f.(f) end)\ndef step(s, _b, _), do: {s, []}"

    slow = [
      Task.async(fn -> Mixtape.gen(endless) end),
      Task.async(fn -> Mixtape.spawn("/k/loops", loops) end)
    ]

    Process.sleep(200)
    {:ok, _} = Mixtape.send("/k/a", "in", %{})
    wait_until("the line to be read", 3_000, fn -> Mixtape.n("/k/a") == 1 end)
    assert Enum.all?(slow, &(Task.yield(&1, 0) == nil)), "both were still at it"
    for t <- slow, do: assert({:error, _} = Task.await(t, 60_000))
    assert Process.whereis(Mixtape.Kernel) == kernel, "and the kernel never died"
  end

  test "a limit is one there is, with a value it can have; an outside program's time bound can be taken away" do
    root = fresh_root("wall-limits")
    {:ok, _} = Mixtape.boot(root)
    {:ok, g} = Mixtape.gen(step("{s, []}"))

    for {name, value} <- [
          {"heap_mb", "lots"},
          {"heap_mb", 0},
          {"time_ms", -5},
          {"heap_md", 5},
          {"ckpt", nil},
          {"stay", "yes"}
        ] do
      assert {:error, why} = Mixtape.spawn("/l/bad", g, %{name => value})
      assert why =~ name
    end

    :ok = Mixtape.spawn("/l/good", g)

    assert {:error, _} =
             Mixtape.ctl("/l/good", %{"op" => "limits", "set" => %{"heap_mb" => "lots"}})

    {:ok, outside} = Mixtape.gen("#!/bin/sh\necho '{\"ok\":1}'")
    :ok = Mixtape.spawn("/l/world", outside, %{"time_ms" => nil})
    :ok = Mixtape.inlet("/l/world", "in")
    {:ok, reply} = Mixtape.tap("/l/world", "reply")
    {:ok, _} = Mixtape.send("/l/world", "in", %{})
    wait_until("its answer", 10_000, fn -> Mixtape.sync() == :ok and lines(root, reply) != [] end)
    assert [%{"body" => %{"ok" => 1}}] = lines(root, reply)
  end

  test "a Cell cannot have a name that a Cell's directory uses" do
    root = fresh_root("wall-names")
    {:ok, _} = Mixtape.boot(root)
    {:ok, g} = Mixtape.gen(step("{s, []}"))
    {:ok, outside} = Mixtape.gen("#!/bin/sh\nsleep 2\necho '{}'")
    :ok = Mixtape.spawn("/n/a", g)
    :ok = Mixtape.spawn("/n/o", outside)
    for cell <- ~w(/n/a /n/o), do: :ok = Mixtape.inlet(cell, "in")
    {:ok, _} = Mixtape.tap("/n/a", "out")
    :ok = Mixtape.ctl("/n/a", %{"op" => "exec", "gen" => g, "rebuild" => true})
    {:ok, _} = Mixtape.tap("/n/o", "reply")
    {:ok, _} = Mixtape.send("/n/o", "in", %{})

    wait_until("the outside program to run", 5_000, fn ->
      File.exists?(Path.join(root, "cells/n/o/running"))
    end)

    # Read from the directories, not from a list: a file added later is found here.
    used = Enum.flat_map(~w(a o), &File.ls!(Path.join([root, "cells/n", &1]))) |> Enum.uniq()

    assert Enum.all?(~w(in out files gen limits wires rebuilds running), &(&1 in used)),
           inspect(used)

    for name <- used, do: assert({:error, _} = Mixtape.spawn("/n/a/#{name}", g), "taken: #{name}")
    :ok = Mixtape.spawn("/n/a/below", g)
  end
end

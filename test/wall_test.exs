defmodule Mixtape.WallTest do
  @moduledoc """
  Guard: a program that computes can compute, and nothing else.

  It runs inside the system, so without a wall whoever can store a program could stop the
  system, read and write its files, or run anything, and could do it while the program was
  only being compiled. Each attack here is one way through, and each is refused before any
  of it runs (`Mixtape.Pure`), by the system that is running.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case

  @moduletag timeout: 60_000 * Mixtape.Case.slow()
  setup do
    on_exit(fn -> if Process.whereis(Mixtape.Sup), do: Supervisor.stop(Mixtape.Sup) end)
  end

  defp step(body), do: "def init, do: 0\ndef step(s, b, ctx), do: " <> body

  test "a program cannot act while it is compiled, reach out while it runs, or hold the system up" do
    root = fresh_root("wall")
    {:ok, _} = Mixtape.boot(root)
    mark = Path.join(root, "owned")

    attacks = [
      # The body of a module, an attribute and a comprehension run while it compiles.
      {"File.write!", "File.write!(#{inspect(mark)}, \"x\")\ndef step(s, _b, _), do: {s, []}"},
      {"System.cmd",
       "@x System.cmd(\"touch\", [#{inspect(mark)}])\ndef step(s, _b, _), do: {s, []}"},
      {"@on_load", "@on_load :go\ndef go, do: :ok\ndef step(s, _b, _), do: {s, []}"},
      {"defimpl",
       "defimpl String.Chars, for: Integer do\ndef to_string(_), do: \"x\"\nend\ndef step(s, _b, _), do: {s, []}"},
      {"require", "require Logger\ndef step(s, _b, _), do: {s, []}"},
      # What it calls.
      {":erlang.halt", step(":erlang.halt()")},
      {"named only at run time",
       step("(m = String.to_existing_atom(\"Elixir.System\"); m.halt())")},
      {"apply", step("apply(System, :halt, [])")},
      {"System.halt", step("(f = &System.halt/0; f.())")},
      {"send", step("(send(self(), :x); {s, []})")},
      {"receive", "def step(s, _b, _) do\n  receive do\n    x -> {x, []}\n  end\nend"},
      {"String.to_atom", step("{String.to_atom(b[\"x\"]), []}")},
      # Atoms are never freed: atoms from data fill the VM and stop it.
      {"List.to_atom", step("{List.to_atom(String.to_charlist(b[\"x\"])), []}")},
      # A module named as a value: the library calls functions by name on modules it
      # finds in data (here Dict's update/4 on Agent, which calls a process).
      {"Agent", step("{Enum.group_by([1], %{__struct__: Agent}, & &1), []}")},
      {"Mix.Project", step("{%{__struct__: Mix.Project}, []}")},
      # A stack trace a program made names a function, and Elixir calls it to format the error.
      {"Exception.normalize",
       step(
         "{Exception.normalize(:error, :k, [{:m, :f, 0, [error_info: %{module: :persistent_term, function: :put}]}]), []}"
       )},
      {":erlang.raise",
       step(
         ":erlang.raise(:error, :k, [{:m, :f, 0, [error_info: %{module: :persistent_term, function: :put}]}])"
       )},
      {":erlang.error",
       step(":erlang.error(:k, :none, error_info: %{module: :persistent_term, function: :put})")},
      # Global settings, the machine's time zone.
      {"URI.default_port", step("(URI.default_port(\"x\", 1); {s, []})")},
      {":calendar.system_time_to_rfc3339", step("{:calendar.system_time_to_rfc3339(0), []}")},
      {"Macro.__dbg__", step("{dbg(s), []}")},
      # What it does while it compiles, in time and memory.
      {"256 MB", "@x Stream.cycle([1]) |> Enum.to_list()\ndef step(s, _b, _), do: {s, []}"},
      {"10 seconds",
       "@x (fn f -> f.(f) end).(fn f -> f.(f) end)\ndef step(s, _b, _), do: {s, []}"}
    ]

    for {said, source} <- attacks do
      result = Mixtape.gen(source)
      assert match?({:error, _}, result), "let in: #{said}"
      {:error, why} = result
      assert why =~ said, "#{said}: #{why}"
    end

    refute File.exists?(mark), "something ran while it was compiled"
    assert File.ls!(Path.join(root, "gen")) == [], "nothing refused is kept"
    assert to_string(1) == "1", "the protocol for everybody is untouched"

    # A name that can stand for a module is only ever a field: this one fails as a step,
    # and the system goes on.
    {:ok, g} = Mixtape.gen(step("(m = Map; {m.halt, []})"))
    :ok = Mixtape.spawn("/w/odd", g, %{"attempts" => 1})
    :ok = Mixtape.inlet("/w/odd", "in")
    {:ok, _} = Mixtape.send("/w/odd", "in", %{})

    wait_until("the step to fail", 5_000, fn ->
      Mixtape.sync() == :ok and
        Enum.any?(lines(root, "events.log"), &(&1["ev"] in ["step_failed", "set_aside"]))
    end)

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

  test "a program stored before the wall, that it refuses, stops its own Cell and not the system; the Cell comes back" do
    root = fresh_root("wall-old")
    {:ok, _} = Mixtape.boot(root)
    {:ok, g} = Mixtape.gen(step("{s, []}"))
    {:ok, fine} = Mixtape.gen(step("{s + 1, []}"))

    for cell <- ~w(/w/old /w/new /w/fine) do
      :ok = Mixtape.spawn(cell, if(cell == "/w/fine", do: fine, else: g))
      :ok = Mixtape.inlet(cell, "in")
    end

    Mixtape.halt()

    # The same name, now holding what an older system would have taken.
    bad = File.read!(Path.join([root, "gen", g <> ".ex"]))
    File.write!(Path.join([root, "gen", g <> ".ex"]), step("{:erlang.halt(), []}"))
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

    assert Enum.any?(old, &(&1["ev"] == "died" and &1["why"] =~ "may only compute")),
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

    # And what was wrong passing (here, its program as it was), it comes back by itself.
    File.write!(Path.join([root, "gen", g <> ".ex"]), bad)
    {:ok, _} = Mixtape.send("/w/old", "in", %{})

    wait_until("the resting Cell to come back by itself", 10_000, fn ->
      Mixtape.n("/w/old") == 1
    end)
  end
end

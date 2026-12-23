defmodule Mixtape.EdgeTest do
  @moduledoc """
  Guard: nothing leaves the system before what caused it is safe.

  What an outside program does cannot be taken back. If a crash could take its request,
  the world would have an effect nobody here knows of, and the request's id, which is how
  the other side tells a repeat, would be given to another request.

  The program here copies what is on the disk at the moment it acts. The system writes to
  the disk only when somebody asks, so whatever is in the copy was made safe on purpose.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case
  alias Mixtape.Disk

  @moduletag timeout: 60_000 * Mixtape.Case.slow()
  setup do
    on_exit(fn ->
      Disk.alone()
      if Process.whereis(Mixtape.Sup), do: Supervisor.stop(Mixtape.Sup)
    end)
  end

  @once ~S'''
  #!/bin/sh
  mkdir -p "$SEEN/$MX_N/cells"
  cp "$MX_ROOT/cut" "$MX_ROOT/journal" "$MX_ROOT/events.log" "$SEEN/$MX_N/"
  cp -R "$MX_ROOT/cells/" "$SEEN/$MX_N/cells/"
  cp -R "$MX_ROOT/gen" "$SEEN/$MX_N/gen"
  printf '{"id":"%s","body":%s}' "$MX_ID" "$1" > "$SEEN/$MX_N/acted"
  echo '{"done":true}'
  '''
  @stay ~S'''
  #!/usr/bin/env python3
  import json, os, shutil, sys
  root = os.environ["MX_ROOT"]
  for line in sys.stdin:
      m = json.loads(line)
      to = os.path.join(os.environ["SEEN"], str(m["n"]))
      os.makedirs(to)
      for f in ["cut", "journal", "events.log"]: shutil.copy(os.path.join(root, f), to)
      for d in ["cells", "gen"]: shutil.copytree(os.path.join(root, d), os.path.join(to, d))
      json.dump({"id": m["id"], "body": m["body"]}, open(os.path.join(to, "acted"), "w"))
      print('{"done":true}', flush=True)
  '''
  @passes "def init, do: 0\ndef step(n, b, _), do: {n + 1, [{\"out\", b}]}\n"

  for {kind, limits} <- [once: %{}, stay: %{"stay" => true}] do
    test "an outside program (#{kind}) acts only on a request that no crash can take" do
      root = fresh_root("edge")
      seen = fresh_root("edge-seen")
      File.mkdir_p!(seen)
      {:ok, _} = Mixtape.boot(root, flush_ms: 3_600_000)
      # One Cell computes what to do, the next does it: the cause is two lines back.
      :ok = Mixtape.spawn("/e/decides", gen!(@passes))
      :ok = Mixtape.spawn("/e/pays", gen!(if(unquote(kind) == :once, do: @once, else: @stay)), unquote(Macro.escape(limits)) |> Map.put("env", %{"SEEN" => seen}) |> Map.put("door", true))
      :ok = Mixtape.inlet("/e/decides", "in")
      :ok = Mixtape.wire("/e/decides", "out", "/e/pays", "ask")
      {:ok, _} = Mixtape.tap("/e/pays", "reply")
      :ok = Mixtape.sync()

      for i <- 1..5 do
        {:ok, _} = Mixtape.send("/e/decides", "in", %{"pay" => i})
        wait_until("payment #{i}", 10_000, fn -> Mixtape.n("/e/pays") == i end)
      end

      Mixtape.halt()

      for i <- 1..5 do
        left = Path.join(seen, "#{i}")
        acted = left |> Path.join("acted") |> File.read!() |> JSON.decode!()
        Mixtape.Log.restore(left)
        asked = for l <- lines(left, "cells/e/pays/in/ask.log"), do: Map.take(l, ["id", "body"])
        assert acted in asked, "it paid #{inspect(acted)}, and a crash at that moment would have left only #{inspect(asked)}"
        assert %{"pay" => i} in for(l <- lines(left, "cells/e/decides/in/in.log"), do: l["body"]), "what it paid for is not there"
      end
    end
  end

  test "while the disk refuses nothing is done out there, and nobody is told that a line is safe" do
    root = fresh_root("edge-full")
    {:ok, _} = Mixtape.boot(root, flush_ms: 3_600_000)
    :ok = Mixtape.spawn("/e/pays", gen!("#!/bin/sh\necho x >> \"$MX_FILES/paid\"\necho '{}'\n"))
    :ok = Mixtape.inlet("/e/pays", "ask")
    {:ok, _} = Mixtape.tap("/e/pays", "reply")
    :ok = Mixtape.sync()
    Disk.refuse(fn op -> if elem(op, 0) == :append and String.ends_with?(elem(op, 1), "journal"), do: {:error, :enospc} end)

    door = root |> Path.join("door") |> File.read!() |> String.trim()
    {:ok, sock} = :gen_tcp.connect({:local, door}, 0, [:binary, packet: :line, active: false])
    :ok = :gen_tcp.send(sock, ~s({"op":"send","to":"/e/pays","in":"ask","body":1,"sync":true}\n))
    {:ok, said} = :gen_tcp.recv(sock, 0, patience(5_000))
    assert %{"error" => why} = JSON.decode!(said)
    assert why =~ "is taken, but it is not safe yet" and why =~ "/ask:1"
    Process.sleep(300)
    paid = Path.join(root, "cells/e/pays/files/paid")
    refute File.exists?(paid), "it paid while nothing could be written down"
    Disk.alone()
    wait_until("it to go on", 5_000, fn -> Mixtape.n("/e/pays") == 1 end)
    assert File.read!(paid) == "x\n"
    Mixtape.halt()
  end
end

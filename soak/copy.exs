# MIX_ENV=test mix run --no-start soak/copy.exs SECS SEED   (about SECS + 20 seconds)
# A real system (mx run) under load, its copy kept over a bad link (badlink.py): latency,
# stalls past the copy's 10 s, drops. Then the machine is killed, the copy taken over and
# checked: every promised line there, states exact, nothing broken.
[secs, seed] = Enum.map(System.argv(), &String.to_integer/1)
here = File.cwd!()
mx = Path.join(here, "bin/mx")
s = Path.dirname(__ENV__.file)
tmp = System.tmp_dir!()
root = Path.join(tmp, "soak-copy-#{System.pid()}")
to = Path.join(tmp, "soak-copy-there-#{System.pid()}/shop")
linklog = Path.join(tmp, "soak-badlink-#{System.pid()}.log")
File.rm(linklog)
File.mkdir_p!(Path.dirname(to))

chain = "def init, do: 0\ndef step(h, body, _ctx) do\n  h = :erlang.phash2({h, body[\"i\"]})\n  {h, [{\"out\", %{\"h\" => h}}]}\nend\n"
sink = "def init, do: 0\ndef step(h, body, _ctx), do: {:erlang.phash2({h, body[\"h\"]}), []}\n"
act = "#!/bin/sh\nprintf '{\"id\":\"%s\"}' \"$MX_ID\"\n"
expected = fn n -> Enum.reduce(1..n//1, {0, 0}, fn i, {w, s} -> (w = :erlang.phash2({w, i}); {w, :erlang.phash2({s, w})}) end) end

port = Port.open({:spawn_executable, mx}, [:binary, :exit_status, :stderr_to_stdout, args: ["run"], env: [{~c"MX_ROOT", to_charlist(root)}]])
{:os_pid, vm} = Port.info(port, :os_pid)
wait = fn wait, what, ms, f -> cond do f.() -> :ok; ms <= 0 -> raise "timed out: #{what}"; true -> (Process.sleep(50); wait.(wait, what, ms - 50, f)) end end
wait.(wait, "up", 30_000, fn -> match?({:ok, "/" <> _}, File.read(Path.join(root, "door"))) end)
{:ok, sock} = :gen_tcp.connect({:local, root |> Path.join("door") |> File.read!() |> String.trim()}, 0, [:binary, packet: :line, active: false, buffer: 1_000_000])
ask = fn m -> with :ok <- :gen_tcp.send(sock, JSON.encode!(m) <> "\n"), {:ok, said} <- :gen_tcp.recv(sock, 0, 120_000), do: JSON.decode!(said), else: (e -> {:gone, e}) end

for {cell, src, limits} <- [{"/w/chain", chain, %{"keep_mb" => 2, "ckpt" => 64}}, {"/w/sink", sink, %{"keep_mb" => 2}}, {"/w/act", act, %{}}] do
  %{"ok" => hash} = ask.(%{op: "gen", source: src})
  %{"ok" => true} = ask.(%{op: "spawn", cell: cell, gen: hash, limits: limits})
end
%{"ok" => true} = ask.(%{op: "inlet", to: "/w/chain", in: "in"})
%{"ok" => true} = ask.(%{op: "inlet", to: "/w/act", in: "in"})
%{"ok" => _} = ask.(%{op: "tap", from: "/w/act", out: "reply"})
%{"ok" => true} = ask.(%{op: "wire", from: "/w/chain", out: "out", to: "/w/sink", in: "in", cap: 256})
link = "BADLINK_LOG='#{linklog}' python3 -I '#{Path.join(s, "badlink.py")}' #{seed} -- '#{mx}' receive '#{to}'"
%{"ok" => true} = ask.(%{op: "copy", to: link})
t0 = System.monotonic_time(:millisecond)
wait.(wait, "the copy to be whole", 120_000, fn -> match?(%{"ok" => %{"live" => true}}, ask.(%{op: "copy"})) end)
IO.puts("whole after #{System.monotonic_time(:millisecond) - t0} ms")

rss = fn -> case System.cmd("ps", ["-o", "rss=", "-p", "#{vm}"]) do {n, 0} -> div(String.to_integer(String.trim(n)), 1024); _ -> 0 end end
stop = System.monotonic_time(:millisecond) + secs * 1000

feed = fn feed, i, a, acc ->
  now = System.monotonic_time(:millisecond)
  acc = if now >= acc.next_sample, do: %{acc | next_sample: now + 2000, rss: max(acc.rss, rss.())}, else: acc

  if now >= stop do
    {i - 1, a - 1, acc}
  else
    sync = rem(i, 7) == 0
    t = System.monotonic_time(:microsecond)

    case ask.(%{op: "send", to: "/w/chain", in: "in", body: %{"i" => i, "pad" => String.duplicate("x", 200)}, sync: sync}) do
      %{"ok" => _} ->
        us = System.monotonic_time(:microsecond) - t
        acc = if sync, do: %{acc | promised: i, waits: [us | acc.waits]}, else: acc
        {a, acc} =
          if rem(i, 25) == 0 do
            case ask.(%{op: "send", to: "/w/act", in: "in", body: %{"i" => i}, sync: true}) do
              %{"ok" => _} -> {a + 1, %{acc | acts: a}}
              _ -> {a, %{acc | refused: acc.refused + 1}}
            end
          else
            {a, acc}
          end
        feed.(feed, i + 1, a, acc)

      %{"error" => ":full"} -> (Process.sleep(1); feed.(feed, i, a, acc))
      # Taken, and not safe yet: sending it again would send it twice, as the door says.
      %{"error" => why} -> if(why =~ "is taken, but it is not safe yet", do: feed.(feed, i + 1, a, %{acc | taken_unsafe: acc.taken_unsafe + 1}), else: (Process.sleep(20); feed.(feed, i, a, %{acc | refused: acc.refused + 1, why: why})))
      {:gone, e} -> raise "the door went: #{inspect(e)}"
    end
  end
end

{sent, _, acc} = feed.(feed, 1, 1, %{promised: 0, acts: 0, waits: [], refused: 0, taken_unsafe: 0, why: nil, rss: 0, next_sample: 0})
status = ask.(%{op: "copy"})
System.cmd("kill", ["-9", "#{vm}"])
Process.sleep(500)
ws = Enum.sort(acc.waits)
pct = fn p -> ws |> Enum.at(min(length(ws) - 1, div(length(ws) * p, 100))) |> Kernel./(1000) |> Float.round(1) end
IO.puts("sent #{sent} lines in #{secs} s; promised up to #{acc.promised}; #{acc.acts} outside requests promised")
IO.puts("a promise took p50 #{pct.(50)} ms, p99 #{pct.(99)} ms, max #{Float.round(List.last(ws) / 1000, 1)} ms; refused while the copy was away: #{acc.refused}, taken but not yet safe: #{acc.taken_unsafe}")
IO.puts("the machine's VM at most #{acc.rss} MB; copy at the end: #{inspect(status)}")
link_said = File.read!(linklog) |> String.split("\n", trim: true) |> Enum.map(&(&1 |> String.split(" ") |> Enum.at(2))) |> Enum.frequencies()
IO.puts("the link: #{inspect(link_said)}")
ev = for l <- File.stream!(Path.join(root, "events.log")), e = JSON.decode!(l), e["ev"] in ~w(copy_whole copy_lost copy_back), do: e["ev"]
IO.puts("copy events here: #{inspect(Enum.frequencies(ev))}")

{said, code} = System.cmd(mx, ["takeover", to], stderr_to_stdout: true)
if code != 0, do: raise("takeover: #{said}")
{:ok, _} = Mixtape.boot(to)
have = Mixtape.Log.len(Mixtape.Log.open("cells/w/chain/in/in.log"))
acts = Mixtape.Log.len(Mixtape.Log.open("cells/w/act/in/in.log"))
wait.(wait, "both Cells at #{have}", 60_000, fn -> Mixtape.n("/w/chain") == have and Mixtape.n("/w/sink") == have end)
{w, sk} = expected.(have)
exact = Mixtape.peek("/w/chain").state == w and Mixtape.peek("/w/sink").state == sk
bad = for l <- File.stream!(Path.join(to, "events.log")), e = JSON.decode!(l), e["ev"] in ~w(broken diverged step_failed nondeterministic), do: e
IO.puts("the copy, taken over: #{have} lines (promised #{acc.promised}), #{acts} outside requests (promised #{acc.acts}); states exact: #{exact}; broken/diverged: #{length(bad)}")
ok = have >= acc.promised and acts >= acc.acts and exact and bad == []
Mixtape.halt()
IO.puts(if ok, do: "SOAK OK", else: "SOAK FAILED (#{root} #{to})")
if ok, do: (File.rm_rf!(root); File.rm_rf!(Path.dirname(to)); File.rm(linklog)), else: System.halt(1)

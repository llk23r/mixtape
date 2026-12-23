defmodule Mixtape.Door do
  @moduledoc """
  The one door for writes from outside: a Unix socket that takes a line of JSON
  and answers with a line of JSON.

  Reading needs no door. Everything is a file under the root: use `ls`, `cat`,
  `tail -f`, `grep`, `jq`.

      echo '{"op":"send","to":"/shop/worker","in":"orders","body":{"sku":"a"}}' | nc -U "$(cat ROOT/door)"

  Ops: gen (source | file), spawn, wire, inlet, tap, follow, unwire, rm, send, ctl, sync, copy, backup, n, halt.
  The socket's path is written to the file `door` under the root.
  """

  def child_spec(root), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [root]}}

  def start_link(root) do
    Task.start_link(fn ->
      sock = socket_path(root)
      File.rm(sock)

      # Callers who come at the same moment wait in line. Without `backlog` it holds 5, and
      # the rest are turned away.
      case :gen_tcp.listen(0, [:binary, packet: :line, buffer: 4_194_304, active: false, backlog: 1024, ifaddr: {:local, sock}]) do
        {:ok, listener} ->
          # Whoever can write to it can run programs here: its owner only.
          File.chmod!(sock, 0o600)
          # There with its content, or not there.
          File.write!(Path.join(root, "door.new"), sock <> "\n")
          File.rename!(Path.join(root, "door.new"), Path.join(root, "door"))
          accept(listener)

        {:error, why} ->
          # No door is not a reason to stop the system: the Elixir API still works.
          File.write!(Path.join(root, "door"), "no door: #{inspect(why)}\n")
          Process.sleep(:infinity)
      end
    end)
  end

  # A Unix socket path is limited to about 100 bytes, and a root can be deeper.
  def socket_path(root) do
    direct = Path.join(root, "door.sock")
    if byte_size(direct) < 100, do: direct, else: Path.join(System.tmp_dir!(), "mixtape-#{:erlang.phash2(root)}.sock")
  end

  defp accept(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, conn} ->
        pid = spawn(fn -> receive(do: (:yours -> serve(conn))) end)
        :gen_tcp.controlling_process(conn, pid)
        send(pid, :yours)

      # Out of file descriptors, or a caller gone before it was let in: not a reason to stop.
      {:error, _} ->
        Process.sleep(50)
    end

    accept(listener)
  end

  defp serve(conn) do
    case :gen_tcp.recv(conn, 0) do
      {:ok, line} ->
        reply =
          try do
            line |> JSON.decode!() |> run() |> answer()
          rescue
            e -> %{"error" => Exception.message(e)}
          catch
            :exit, why -> %{"error" => inspect(why, limit: 8)}
          end

        :gen_tcp.send(conn, [JSON.encode!(reply), ?\n])
        serve(conn)

      _ ->
        :gen_tcp.close(conn)
    end
  end

  defp run(%{"op" => "gen", "source" => source}), do: Mixtape.gen(source)
  defp run(%{"op" => "gen", "file" => file}), do: Mixtape.gen(File.read!(file))
  defp run(%{"op" => "spawn", "cell" => cell, "gen" => gen} = m), do: Mixtape.spawn(cell, gen, m["limits"] || %{})
  defp run(%{"op" => "wire", "from" => from, "out" => out, "to" => to, "in" => inn} = m), do: Mixtape.wire(from, out, to, inn, m["cap"] || 1024, m["delay"])
  defp run(%{"op" => "inlet", "to" => to, "in" => inn} = m), do: Mixtape.inlet(to, inn, m["cap"] || 1024)
  defp run(%{"op" => "tap", "from" => from, "out" => out}), do: Mixtape.tap(from, out)
  defp run(%{"op" => "follow", "log" => log, "to" => to, "in" => inn}), do: Mixtape.follow(log, to, inn)
  # "sync": true answers only once the line is safe from a crash of the VM.
  defp run(%{"op" => "send", "to" => to, "in" => inn, "body" => body} = m) do
    with {:ok, id} <- Mixtape.send(to, inn, body, m["trace"]) do
      with {:error, why} <- if(m["sync"], do: Mixtape.sync(), else: :ok) do
        # Sending it again would send it twice, so say that it is there.
        {:error, "#{id} is taken, but it is not safe yet: #{why}. Do not send it again; ask with sync"}
      else
        :ok -> {:ok, id}
      end
    end
  end
  defp run(%{"op" => "ctl", "cell" => cell, "cmd" => cmd}), do: Mixtape.ctl(cell, cmd)
  defp run(%{"op" => "unwire", "cell" => cell, "what" => what}), do: Mixtape.unwire(cell, what)
  defp run(%{"op" => "rm", "cell" => cell}), do: Mixtape.rm(cell)
  defp run(%{"op" => "sync"}), do: Mixtape.sync()
  defp run(%{"op" => "copy", "to" => to} = m) when is_binary(to), do: Mixtape.copy(to, m["wait"] != false)
  defp run(%{"op" => "copy", "to" => nil}), do: Mixtape.copy(nil)
  defp run(%{"op" => "copy"}), do: Mixtape.Copy.status()
  defp run(%{"op" => "backup", "to" => to}), do: Mixtape.backup(to)

  # Stop the system. The answer goes out first; then every Cell is killed and the
  # logs are written. A system started by `mx up` also ends its VM.
  defp run(%{"op" => "halt"}) do
    spawn(fn ->
      Process.sleep(50)
      Mixtape.halt()
      if Application.get_env(:mixtape, :exit_on_halt), do: System.halt(0)
    end)

    :ok
  end
  defp run(%{"op" => "n", "cell" => cell}), do: if(:ets.member(:mx_cells, cell), do: {:ok, Mixtape.n(cell)}, else: {:error, "no Cell #{cell}"})
  defp run(other), do: {:error, "unknown request #{inspect(other, limit: 6)}"}

  defp answer(:ok), do: %{"ok" => true}
  defp answer({:ok, value}), do: %{"ok" => value}
  defp answer({:error, why}), do: %{"error" => if(is_binary(why), do: why, else: inspect(why))}
end

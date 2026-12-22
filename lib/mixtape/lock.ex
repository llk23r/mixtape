defmodule Mixtape.Lock do
  @moduledoc """
  One system for one root. Two would write over each other's files.

  The lock is a socket that this process listens on, at `lock` under the root. Whoever
  can connect to it has found a living system. The operating system closes it when the
  process that has it ends, however it ends, so there is never a lock left by the dead to
  be judged by its pid (which in a container is the same one every time).

  Several can start at the same moment, so nothing is concluded from one look:

  - only a name nobody answers at is taken away, and it is asked once more after it was
    moved aside; if somebody answers after all, it is put back;
  - taking the free name is one step that fails for all but one;
  - whoever has it waits a moment and then calls its own name. If somebody else answers,
    or nobody, the name was taken from it, and it gives way.
  """
  use GenServer

  @settle 25

  def start_link(root), do: GenServer.start_link(__MODULE__, root)

  @impl true
  def init(root) do
    File.mkdir_p!(root)

    case through_link(root, &claim(Path.join(&1, "lock"))) do
      {:ok, socket} ->
        File.write!(Path.join(root, "pid"), System.pid() <> "\n")
        {:ok, socket}

      :taken ->
        {:stop, {:already_running, "a system is already running on #{root}"}}

      {:error, why} ->
        {:stop, {:no_lock, "cannot lock #{root}: #{inspect(why)}"}}
    end
  end

  defp claim(path) do
    aside = path <> ".#{System.pid()}-#{System.unique_integer([:positive])}"

    cond do
      answers?(path) ->
        :taken

      File.rename(path, aside) == :ok and answers?(aside) ->
        File.rename(aside, path)
        :taken

      true ->
        File.rm(aside)

        case :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}]) do
          {:ok, socket} ->
            Process.sleep(@settle)
            if mine?(socket, path), do: {:ok, socket}, else: :taken

          {:error, :eaddrinuse} ->
            :taken

          {:error, why} ->
            {:error, why}
        end
    end
  end

  @doc "Does somebody hold the lock of this directory?"
  def taken?(dir), do: File.dir?(dir) and through_link(dir, &answers?(Path.join(&1, "lock")))

  # The path of a socket is limited to about 100 bytes and a root can be deeper, so it is
  # reached through a short link. The socket itself is in the root.
  defp through_link(dir, fun) do
    link = Path.join(System.tmp_dir!(), "mx-#{System.pid()}-#{System.unique_integer([:positive])}")
    :ok = File.ln_s(dir, link)
    result = fun.(link)
    File.rm(link)
    result
  end

  defp answers?(path) do
    with {:ok, other} <- connect(path), do: :gen_tcp.close(other) == :ok, else: (_ -> false)
  end

  defp connect(path), do: :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 1000)

  # Does this name lead to this socket? Say a word nobody else knows and see if it arrives.
  defp mine?(socket, path) do
    word = :crypto.strong_rand_bytes(16)

    with {:ok, call} <- connect(path), :ok <- :gen_tcp.send(call, word) do
      heard = hear(socket, word)
      :gen_tcp.close(call)
      heard
    else
      _ -> false
    end
  end

  # Others who only looked are waiting in line too.
  defp hear(socket, word) do
    case :gen_tcp.accept(socket, 200) do
      {:ok, conn} ->
        said = :gen_tcp.recv(conn, 16, 200)
        :gen_tcp.close(conn)
        said == {:ok, word} or hear(socket, word)

      _ ->
        false
    end
  end
end

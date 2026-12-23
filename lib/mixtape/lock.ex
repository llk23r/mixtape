defmodule Mixtape.Lock do
  @moduledoc """
  One system for one root. Two would write over each other's files.

  Whoever has the lock has a socket with a name of its own under the root,
  `lock.<random>`. The operating system closes it when the process that has it ends,
  however it ends, so there is never a lock left by the dead to be judged by its pid
  (which in a container is the same one every time). To ask whether somebody lives behind
  a name is to connect to it. It is a datagram socket, which has no queue: asking leaves
  nothing behind and takes nothing from whoever is asked, so the answer is the same
  however often it was asked before and however busy they are.

  Several can start at the same moment. No name is ever taken over from somebody, and
  nothing depends on how long anything takes:

  - a name is given to a socket that is alive already, and never given again. So one
    that does not answer is dead for good, and anybody may remove it;
  - whoever wants the lock shows its own name first and looks for others after. Of two,
    the one that looked last saw the other, so two never have it;
  - of several that see each other, the one whose name comes first stays and looks again.
    The others take their names away, and come back only when they see nobody. So one of
    them gets it. Whoever still sees another after a few looks says the root is taken.
  """
  use GenServer

  @looks 10

  def start_link(root), do: GenServer.start_link(__MODULE__, root)

  @impl true
  def init(root) do
    File.mkdir_p!(root)

    case through_link(root, &claim(&1, @looks)) do
      {:ok, socket} ->
        File.write!(Path.join(root, "pid"), System.pid() <> "\n")
        {:ok, socket}

      :taken ->
        {:stop, {:already_running, "a system is already running on #{root}"}}

      {:error, why} ->
        {:stop, {:no_lock, "cannot lock #{root}: #{inspect(why)}"}}
    end
  end

  defp claim(_dir, 0), do: :taken
  defp claim(dir, looks), do: if(others(dir, nil) == [], do: show(dir, looks), else: pause() && claim(dir, looks - 1))

  defp show(dir, looks) do
    name = "lock." <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    [new, mine] = for name <- ["new-" <> name, name], do: Path.join(dir, name)

    with {:ok, socket} <- :socket.open(:local, :dgram), :ok <- :socket.bind(socket, %{family: :local, path: new}), stall(), :ok <- File.rename(new, mine) do
      stay(dir, name, socket, looks)
    end
  end

  defp stay(dir, name, socket, looks) do
    stall()

    case others(dir, name) do
      [] ->
        {:ok, socket}

      [first | _] when first > name and looks > 1 ->
        pause()
        stay(dir, name, socket, looks - 1)

      _ ->
        File.rm(Path.join(dir, name))
        :socket.close(socket)
        pause()
        claim(dir, looks - 1)
    end
  end

  defp pause, do: Process.sleep(Enum.random(5..25))

  @doc "Does somebody hold the lock of this directory?"
  def taken?(dir), do: File.dir?(dir) and through_link(dir, &(others(&1, nil) != []))

  # The path of a socket is limited to about 100 bytes and a root can be deeper, so it is
  # reached through a short link. The socket itself is in the root.
  defp through_link(dir, fun) do
    link = Path.join(System.tmp_dir!(), "mx-#{System.pid()}-#{System.unique_integer([:positive])}")
    :ok = File.ln_s(dir, link)
    result = fun.(link)
    File.rm(link)
    result
  end

  # Any of several can stand still at any step, for as long as a busy machine likes. A guard
  # makes them.
  defp stall, do: with(fun when fun != nil <- :persistent_term.get(:mx_lock_stall, nil), do: fun.())

  # The names of the living, in order. One called just `lock` is an older Mixtape's.
  defp others(dir, mine) do
    names = for name <- File.ls!(dir), name != mine, name =~ ~r/\Alock(\.[0-9a-f]{12})?\z/, do: name

    Enum.filter(Enum.sort(names), fn name ->
      path = Path.join(dir, name)
      alive = alive?(path)
      stall()
      if not alive and name != "lock", do: File.rm(path)
      alive
    end)
  end

  # Only a clear no is a no. Whatever else goes wrong, somebody may be there.
  defp alive?(path) do
    {:ok, socket} = :socket.open(:local, :dgram)
    said = :socket.connect(socket, %{family: :local, path: path})
    :socket.close(socket)
    said not in [{:error, :econnrefused}, {:error, :enoent}]
  end
end

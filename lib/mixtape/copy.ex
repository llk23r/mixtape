defmodule Mixtape.Copy do
  @moduledoc """
  A second disk, usually on another machine, that is given what this one is given.

  **What the copy holds is what a crash of this machine would leave here.** It begins as a
  snapshot (`Mixtape.Snapshot`) and then every operation on the disk (`Mixtape.Disk`) is
  done there too, in the same order, syncs included. So at each moment it is a disk that a
  crash could have left at some moment, and a system starts on it as it does after one.

  **Safe means safe on both.** Once the copy is whole, `sync`, `send` and outside programs
  wait for it as they wait for the disk. While it cannot be reached nothing is promised,
  nothing is taken in and nothing is done out there, exactly as when the disk is full. That
  is what makes it safe to go on with the copy when this machine is silent: if it is not
  dead but cut off, it cannot have promised anything the copy does not know of. With
  `"wait": false` nothing waits, and what was promised last can be missing over there.

  **How it gets there is a pipe.** `to` is any command that ends in `mx receive DIR` with
  its standard input and output: `ssh other mx receive /var/lib/shop`. Who may do that,
  and that nobody listens in, is that command's business.

  What is said over it, each a term behind its size, after the line in `magic/0`:

      copy                                   system
      {:hello, 1}                            {:id, id}
      :ready | {:no, why}                    {:files, [{name, mode, size}]}
      {:need, names, [{name, its hash}]}     {:same, names}, then per file {:file, name, mode}, {:data, bytes} ...
      :got, for each piece                   :whole
      :whole                                 {:ops, k, operations} ...
      {:done, k}
  """
  use GenServer

  alias Mixtape.{Disk, Snapshot}
  alias Mixtape.Kernel, as: K

  @piece 1_048_576
  # How much may wait to be sent before the copy is given up on and later begun again.
  @behind 256 * 1_048_576

  def magic, do: "\n[mixtape copy 1]\n"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Before anything of the root is used: must it wait for a copy?"
  def prepare(root) do
    case setting(root) do
      %{"wait" => true, "joined" => true} -> :persistent_term.put(:mx_copy, :alone)
      _ -> :persistent_term.put(:mx_copy, :none)
    end
  end

  @doc "May something be promised, as far as the copy goes?"
  def here?, do: :persistent_term.get(:mx_copy, :none) != :alone

  @doc "Wait until the copy has everything done on this disk so far. `:ok`, or why it has not."
  def reach do
    case :persistent_term.get(:mx_copy, :none) do
      :none -> :ok
      _ -> GenServer.call(__MODULE__, :reach, :infinity)
    end
  catch
    :exit, _ -> {:error, "it is not started yet"}
  end

  @doc "The system stops: give the copy the last of it, if it is there."
  def finish do
    GenServer.call(__MODULE__, :reach, :infinity)
  catch
    :exit, _ -> :ok
  end

  @doc "The setting changed."
  def reload, do: GenServer.cast(__MODULE__, :reload)

  @doc "How it is with the copy, for people."
  def status, do: GenServer.call(__MODULE__, :status)

  @doc false
  def setting(root) do
    case File.read(Path.join(root, "copy")) do
      {:ok, data} -> JSON.decode!(data)
      _ -> nil
    end
  end

  # ------------------------------------------------------------------- GenServer

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    root = :persistent_term.get(:mx_root)
    {:ok, begin(%{root: root, set: setting(root), link: nil, live: false, why: "it is not there yet", asked: [], command: nil, ms: Keyword.get(opts, :copy_ms, 10_000), again: Keyword.get(opts, :copy_again_ms, 1000)})}
  end

  defp begin(%{set: nil} = st), do: st

  defp begin(st) do
    me = self()
    %{root: root, set: %{"to" => to}, ms: ms} = st
    %{st | link: spawn_link(fn -> link(me, root, to, ms) end)}
  end

  @impl true
  def handle_call(:reach, from, %{live: true} = st) do
    send(st.link, {:reach, from})
    {:noreply, %{st | asked: [from | st.asked]}}
  end

  def handle_call(:reach, _from, st), do: {:reply, if(here?(), do: :ok, else: {:error, st.why}), st}

  def handle_call(:status, _from, st) do
    {:reply, {:ok, if(st.set, do: %{"to" => st.set["to"], "wait" => st.set["wait"], "live" => st.live, "why" => if(st.live, do: nil, else: st.why)}, else: nil)}, st}
  end

  @impl true
  def handle_cast(:reload, st) do
    # The setting is a new one: what was with the old one is over.
    st = lost(st, "it was only just set")
    set = setting(st.root)
    unless set["wait"] && set["joined"], do: :persistent_term.put(:mx_copy, :none)
    {:noreply, begin(%{st | set: set})}
  end

  @impl true
  # It is whole. From here on what is promised is promised for both, and what was
  # promised until this moment is there before anybody is told that it is.
  def handle_info({:whole, link}, %{link: link} = st) do
    if st.set["wait"] do
      set = Map.put(st.set, "joined", true)
      if set != st.set, do: Disk.durable!(Path.join(st.root, "copy"), JSON.encode!(set))
      :persistent_term.put(:mx_copy, :live)
      send(link, :announce)
      {:noreply, %{st | set: set, live: true}}
    else
      send(link, :announce)
      {:noreply, %{st | live: true}}
    end
  end

  def handle_info({:announced, link}, %{link: link} = st) do
    K.note(%{"ev" => "copy_whole", "to" => st.set["to"]})
    {:noreply, st}
  end

  # Only who asked before what was sent was taken together: the others asked about more.
  def handle_info({:reached, link, who}, %{link: link} = st) do
    for from <- who, do: GenServer.reply(from, :ok)
    {:noreply, %{st | asked: st.asked -- who}}
  end

  def handle_info({:command, link, pid}, %{link: link} = st), do: {:noreply, %{st | command: pid}}

  def handle_info({:EXIT, link, why}, %{link: link} = st) do
    why = if is_binary(why), do: why, else: inspect(why, limit: 10, printable_limit: 200)
    if why != st.why, do: K.note(%{"ev" => "copy_lost", "to" => st.set["to"], "why" => why})
    Process.send_after(self(), :again, st.again)
    {:noreply, lost(st, why)}
  end

  def handle_info(:again, %{link: nil} = st), do: {:noreply, begin(st)}
  def handle_info({:EXIT, _, why}, st) when why == :shutdown, do: {:stop, why, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_why, st), do: lost(st, "the system stops")

  defp lost(st, why) do
    if :persistent_term.get(:mx_copy, :none) == :live, do: :persistent_term.put(:mx_copy, :alone)

    if st.link do
      Process.exit(st.link, :kill)
      receive(do: ({:EXIT, link, _} when link == st.link -> :ok), after: (0 -> :ok))
    end

    # A way there that hangs would stay for ever, and hold the copy.
    if st.command, do: System.cmd("/bin/sh", ["-c", "kill -9 $1", "sh", "#{st.command}"], stderr_to_stdout: true)
    Disk.told(false)
    for from <- st.asked, do: GenServer.reply(from, {:error, why})
    %{st | command: nil, link: nil, live: false, why: why, asked: []}
  end

  # ------------------------------------------------- the process that has the pipe

  defp link(me, root, to, ms) do
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, :hide, args: ["-c", to]])
    with {:os_pid, pid} <- Port.info(port, :os_pid), do: send(me, {:command, self(), pid})
    Process.put(:me, me)
    l = %{port: port, root: root, me: me, ms: ms, k: 0}
    # Starting over there takes a while.
    Process.put(:buffer, after_magic("", port, System.monotonic_time(:millisecond) + max(ms, 60_000)))
    {:hello, 1} = hear(l)
    say(l, {:id, String.trim(File.read!(Path.join(root, "id")))})
    :ready = hear(l, 60_000)
    Snapshot.take(root, fn -> Disk.told(true) end, &base(l, &1))
    say(l, :whole)
    :whole = hear(l, 600_000)
    l = pass_on(l)
    send(me, {:whole, self()})
    follow(l)
  end

  defp base(l, files) do
    by = Map.new(files, &{elem(&1, 0), &1})
    say(l, {:files, for({rel, mode, size, _} <- files, do: {rel, mode, size})})
    {:need, need, maybe} = hear(l, 3_600_000)
    {same, not_same} = Enum.split_with(maybe, fn {rel, hash} -> hash(by[rel]) == hash end)
    say(l, {:same, for({rel, _} <- same, do: rel)})

    out =
      for rel <- need ++ for({rel, _} <- not_same, do: rel), {_, mode, size, _} = file = by[rel], reduce: 0 do
        out ->
          say(l, {:file, rel, mode})
          for data <- Snapshot.pieces(file, @piece), size > 0, reduce: out do
            out ->
              say(l, {:data, data})
              # A few pieces under way at once, never more.
              if out < 8, do: out + 1, else: (:got = hear(l, 60_000); out)
          end
      end

    for _ <- 1..out//1, do: :got = hear(l, 60_000)
  end

  @doc false
  def hash(file), do: file |> Snapshot.pieces(@piece) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final()

  # Everything noted so far, until it is done over there.
  defp pass_on(l) do
    ops = for op <- Disk.tell(), op = from_root(op, l.root <> "/"), do: op
    say(l, {:ops, l.k + 1, ops})
    k = l.k + 1
    {:done, ^k} = hear(l)
    %{l | k: k}
  end

  defp follow(l, quiet \\ 0) do
    {asked, announce} = asked(receive(do: ({:reach, from} -> {[from], false}; :announce -> {[], true}), after: (20 -> {[], false})))

    cond do
      Disk.untold() > @behind -> exit("it is more than #{div(@behind, 1_048_576)} MB behind")
      # Now and then with nothing to say: is it still there?
      asked != [] or announce or Disk.untold() > 0 or quiet > 100 ->
        l = pass_on(l)
        if asked != [], do: send(l.me, {:reached, self(), asked})
        if announce, do: send(l.me, {:announced, self()})
        follow(l)

      true ->
        follow(l, quiet + 1)
    end
  end

  # Who has asked by now. Each asks after its own work was noted, so the next pass has it.
  defp asked({asked, announce}) do
    receive do
      {:reach, from} -> asked({[from | asked], announce})
      :announce -> asked({asked, true})
    after
      0 -> {asked, announce}
    end
  end

  # The names in an operation from the root on, or nil when it is none of the copy's business.
  defp from_root(op, root) do
    [_ | args] = Tuple.to_list(op)
    n = if elem(op, 0) == :rename, do: 2, else: 1
    paths = for path <- Enum.take(args, n), do: if(String.starts_with?(path, root), do: String.replace_prefix(path, root, ""))
    dir? = elem(op, 0) in [:sync_dir]

    cond do
      dir? and paths == [nil] -> if elem(op, 1) == String.trim_trailing(root, "/"), do: {:sync_dir, "."}
      Enum.all?(paths, &(&1 != nil and Snapshot.ours?(&1))) -> List.to_tuple([elem(op, 0) | paths ++ for(a <- Enum.drop(args, n), do: if(is_list(a), do: IO.iodata_to_binary(a), else: a))])
      true -> nil
    end
  end

  # -------------------------------------------------------------------- the talk

  @doc false
  def frame(term) do
    data = :erlang.term_to_binary(term)
    [<<byte_size(data)::32>>, data]
  end

  @doc false
  def unframe(<<size::32, data::binary-size(size), rest::binary>>), do: {:erlang.binary_to_term(data), rest}
  def unframe(_), do: nil

  # A pipe nobody reads must not hold this process: it is tried again until time is up.
  defp say(l, term), do: say(l, frame(term), System.monotonic_time(:millisecond) + max(l.ms, 1000))

  defp say(l, data, until) do
    cond do
      Port.command(l.port, data, [:nosuspend]) -> :ok
      System.monotonic_time(:millisecond) > until -> exit("it takes nothing in")
      true ->
        Process.sleep(1)
        say(l, data, until)
    end
  rescue
    ArgumentError -> hear(l, 1000)
  end

  defp hear(l, ms \\ nil), do: heard(l, System.monotonic_time(:millisecond) + (ms || l.ms))

  defp heard(l, until) do
    case unframe(Process.get(:buffer)) do
      {{:no, why}, _} -> exit(why)
      {term, rest} ->
        Process.put(:buffer, rest)
        term

      nil ->
        Process.put(:buffer, Process.get(:buffer) <> more(l.port, until))
        heard(l, until)
    end
  end

  defp more(port, until) do
    receive do
      {^port, {:data, data}} -> data
      {^port, {:exit_status, code}} ->
        send(Process.get(:me), {:command, self(), nil})
        exit("its command ended with #{code}")
    after
      max(until - System.monotonic_time(:millisecond), 0) -> exit("no answer from it in time")
    end
  end

  # Whatever the way there prints first (a greeting, a compiler) is not for us.
  defp after_magic(seen, port, until) do
    case :binary.split(seen, magic()) do
      [_, rest] -> rest
      _ -> after_magic(seen <> more(port, until), port, until)
    end
  end
end

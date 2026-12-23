defmodule Mixtape.Gen do
  @moduledoc """
  A generation is a Cell's program: a file, named by the hash of its text.

  There are two kinds, told apart by the first two bytes.

  **A program that computes** is the body of an Elixir module. It defines `step/3`
  and may define `init/0`:

      def init, do: %{}
      def step(state, body, ctx), do: {state, [{"out", body}]}

  `step` returns the next state and a list of `{output name, body}`. It only
  computes, so the same hash on the same inputs always gives the same outputs.

  **An outside program** starts with `#!`. It is any executable script. The kernel
  runs it once per request (`Mixtape.Exec`) and writes its answer on the Cell's
  `reply` wire. It is how a Cell touches the world.

  Building a program runs code (a macro, an attribute, its `init`), and anybody's code
  can fail, loop or grow. So it is done by this process and never by the kernel, one
  program at a time, each in a process of its own with 10 s and 256 MB: whoever asked
  waits, and the system goes on.
  """
  use GenServer

  alias Mixtape.Disk

  @build_ms 10_000
  @build_mb 256

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Store a program and return `{:ok, hash}`, or why it cannot be one. The same text always gives the same hash."
  def put(source) when is_binary(source), do: GenServer.call(__MODULE__, {:put, source}, :infinity)

  @doc "What to run for a hash: a module, or `{:exec, file}` for an outside program. Built if it is not yet."
  def load(hash) do
    with nil <- ready(hash), {:error, why} <- GenServer.call(__MODULE__, {:build, hash}, :infinity) do
      raise ArgumentError, "program #{hash}: #{why}"
    else
      {:ok, program} -> program
      program -> program
    end
  end

  @doc "The same if it needs no building, or nil. It runs nothing of the program, so the kernel may ask."
  def ready(hash) do
    mod = module(hash)

    cond do
      :erlang.function_exported(mod, :step, 3) -> mod
      File.exists?(file(hash, :exec)) -> {:exec, file(hash, :exec)}
      true -> nil
    end
  end

  @doc "Show that a program can start here: `{:ok, the state it starts with}`, or `{:error, why}`."
  def first(hash) do
    if exists?(hash) do
      program = load(hash)
      with {:error, why} <- within("its init", fn -> initial(program) end), do: {:error, "program #{hash}: #{why}"}
    else
      {:error, "no generation #{hash}"}
    end
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  def hash(source), do: :crypto.hash(:sha256, source) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  def module(hash), do: Module.concat(Mixtape.G, "H" <> hash)
  def kind(source), do: if(String.starts_with?(source, "#!"), do: :exec, else: :ex)

  def file(hash, kind \\ :ex)
  def file(hash, :ex), do: Path.join([:persistent_term.get(:mx_root), "gen", hash <> ".ex"])
  def file(hash, :exec), do: Path.join([:persistent_term.get(:mx_root), "gen", hash <> ".cmd"])

  @doc "The full hash for a hash or a unique start of one (6 or more characters), or nil."
  def resolve(hash) when is_binary(hash) do
    if Regex.match?(~r/^[0-9a-f]{6,16}$/, hash) do
      dir = Path.join(:persistent_term.get(:mx_root), "gen")
      found = for f <- File.ls!(dir), String.starts_with?(f, hash), do: f |> Path.rootname()
      case Enum.uniq(found), do: ([one] -> one; _ -> nil)
    end
  end

  def resolve(_), do: nil

  @doc "Is there a program with this hash?"
  def exists?(hash), do: File.exists?(file(hash, :ex)) or File.exists?(file(hash, :exec))

  @doc "The state a Cell starts with. An outside program keeps no state here."
  def initial({:exec, _}), do: nil
  def initial(mod), do: if(function_exported?(mod, :init, 0), do: mod.init(), else: %{})

  # -------------------------------------------------------------------- the builder

  @impl true
  def init(nil), do: {:ok, nil}

  # Built first, stored after: what is in `gen/` once was a program.
  @impl true
  def handle_call({:put, source}, _from, st) do
    hash = hash(source)
    kind = kind(source)
    file = file(hash, kind)

    with {:ok, _} <- if(kind == :exec, do: {:ok, nil}, else: make(hash, source)) do
      unless File.read(file) == {:ok, source}, do: Disk.durable!(file, source)
      if kind == :exec, do: :ok = Disk.chmod(file, 0o755)
      {:reply, {:ok, hash}, st}
    else
      {:error, why} -> {:reply, {:error, why}, st}
    end
  rescue
    e in File.Error -> {:reply, {:error, "the disk cannot be written: #{Exception.message(e)}"}, st}
  end

  def handle_call({:build, hash}, _from, st) do
    case File.read(file(hash, :ex)) do
      {:ok, source} -> {:reply, make(hash, source), st}
      {:error, _} -> {:reply, {:error, "it is not in gen/"}, st}
    end
  end

  defp make(hash, source) do
    mod = module(hash)

    # Two may have asked while the first was being built.
    if :erlang.function_exported(mod, :step, 3) do
      {:ok, mod}
    else
      with {:ok, quoted} <- read(source), {:ok, _} <- build(mod, quoted, "gen/#{hash}.ex") do
        if :erlang.function_exported(mod, :step, 3) do
          {:ok, mod}
        else
          unload(mod)
          {:error, "it defines no step/3"}
        end
      end
    end
  end

  @doc "A program's text, ready to build: `{:ok, quoted}` or `{:error, why}`."
  def read(source) do
    case Code.string_to_quoted(source, columns: false) do
      {:ok, quoted} -> {:ok, quoted}
      {:error, {meta, msg, token}} -> {:error, "line #{meta[:line]}: #{inspect(msg) |> String.trim("\"")}#{token}"}
    end
  end

  @doc "Build `quoted` as `module`. `{:ok, binary}` or `{:error, why}`."
  def build(module, quoted, file) do
    made =
      within("compiling it", fn ->
        {[{^module, binary} | _], _} = Code.with_diagnostics(fn -> Code.compile_quoted({:defmodule, [], [module, [do: quoted]]}, file) end)
        binary
      end)

    with {:error, _} <- made do
      unload(module)
      made
    end
  end

  # Run a program's own code in a process of its own, and only for so long and so large.
  defp within(what, fun) do
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{size: div(@build_mb * 1_048_576, :erlang.system_info(:wordsize)), kill: true, error_logger: false})

        result =
          try do
            {:ok, fun.()}
          rescue
            e -> {:error, Exception.message(e)}
          catch
            kind, value -> {:error, Exception.format_banner(kind, value)}
          end

        send(me, {self(), result})
      end)

    receive do
      {^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, _, _, why} ->
        {:error, "#{what} was stopped, most likely for going past #{@build_mb} MB (#{inspect(why)})"}
    after
      @build_ms ->
        Process.exit(pid, :kill)
        receive(do: ({:DOWN, ^ref, _, _, _} -> :ok))
        # Its answer may have come at the very end.
        receive(do: ({^pid, _} -> :ok), after: (0 -> :ok))
        {:error, "#{what} took more than #{div(@build_ms, 1000)} seconds"}
    end
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
  end
end

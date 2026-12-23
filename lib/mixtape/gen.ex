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
  """

  @doc "Store a program and return `{:ok, hash}`. The same text always gives the same hash."
  def put(source) when is_binary(source), do: GenServer.call(Mixtape.Kernel, {:gen, source}, 30_000)

  @doc "What to run for a hash: a module, or `{:exec, file}` for an outside program."
  def load(hash) do
    mod = module(hash)

    cond do
      :erlang.function_exported(mod, :step, 3) -> mod
      File.exists?(file(hash, :exec)) -> {:exec, file(hash, :exec)}
      true -> with({:error, why} <- GenServer.call(Mixtape.Kernel, {:load_gen, hash}, 30_000), do: raise(ArgumentError, "program #{hash}: #{why}"))
    end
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
  def init({:exec, _}), do: nil
  def init(mod), do: if(function_exported?(mod, :init, 0), do: mod.init(), else: %{})

  # Called inside the Kernel, so two Cells never compile the same program at once.
  @doc false
  def compile(hash) do
    mod = module(hash)

    cond do
      File.exists?(file(hash, :exec)) ->
        {:exec, file(hash, :exec)}

      :erlang.function_exported(mod, :step, 3) ->
        mod

      true ->
        with {:ok, quoted} <- read(File.read!(file(hash, :ex))),
             {:ok, _} <- build(mod, quoted, "gen/#{hash}.ex") do
          unless :erlang.function_exported(mod, :step, 3), do: raise(ArgumentError, "generation #{hash} defines no step/3")
          mod
        else
          {:error, why} -> raise ArgumentError, why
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

  # What a program can be is not listed: a program that reads the clock or chance is
  # caught by running its steps twice (Cell), one that loops or grows is stopped by
  # its own limits, and only the system's user can store one (the door). Compiling
  # runs code too, so it is bounded the same way, in a process of its own.
  @doc "Build `quoted` as `module`, within 10 s and 256 MB. `{:ok, binary}` or `{:error, why}`."
  def build(module, quoted, file) do
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{size: div(256 * 1024 * 1024, :erlang.system_info(:wordsize)), kill: true, error_logger: false})

        result =
          try do
            {result, _} = Code.with_diagnostics(fn -> Code.compile_quoted({:defmodule, [], [module, [do: quoted]]}, file) end)
            {:ok, result}
          rescue
            e -> {:error, Exception.message(e)}
          end

        send(me, {self(), result})
      end)

    receive do
      {^pid, {:ok, [{^module, binary} | _]}} ->
        Process.demonitor(ref, [:flush])
        {:ok, binary}

      {^pid, {:error, why}} ->
        Process.demonitor(ref, [:flush])
        unload(module)
        {:error, why}

      {:DOWN, ^ref, _, _, why} ->
        unload(module)
        {:error, "compiling it went past 256 MB (#{inspect(why)})"}
    after
      10_000 ->
        Process.exit(pid, :kill)
        unload(module)
        {:error, "compiling it took more than 10 seconds"}
    end
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
  end
end

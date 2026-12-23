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
        # Only what may run here is compiled, and only what computes is kept (Mixtape.Pure).
        with {:ok, quoted} <- Mixtape.Pure.read(File.read!(file(hash, :ex))),
             {:ok, _} <- Mixtape.Pure.compile(mod, quoted, "gen/#{hash}.ex") do
          unless :erlang.function_exported(mod, :step, 3), do: raise(ArgumentError, "generation #{hash} defines no step/3")
          mod
        else
          {:error, why} -> raise ArgumentError, why
        end
    end
  end
end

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
      true -> GenServer.call(Mixtape.Kernel, {:load_gen, hash}, 30_000)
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

  # Calls that make a program give different results for the same input: the clock,
  # random numbers, the process's identity and dictionary, files, the environment.
  @impure %{
    System => ~w(system_time os_time monotonic_time time_offset unique_integer get_env fetch_env fetch_env! cmd pid)a,
    DateTime => ~w(utc_now now)a,
    NaiveDateTime => ~w(utc_now local_now)a,
    Date => ~w(utc_today)a,
    Time => ~w(utc_now)a,
    Enum => ~w(random shuffle take_random)a,
    Process => ~w(get put delete self send whereis)a,
    File => :all,
    Node => :all,
    :os => :all,
    :rand => :all,
    :random => :all,
    :ets => :all,
    :persistent_term => :all,
    :file => :all,
    :crypto => ~w(strong_rand_bytes rand_uniform rand_seed)a,
    :erlang => ~w(system_time monotonic_time now timestamp unique_integer make_ref self node nodes localtime universaltime date time get put erase send spawn spawn_link)a
  }

  @doc """
  The calls in a compiled program that would make it give different results for the
  same input, as "Module.fun/arity". Only direct calls are seen: a call made through
  `apply` or a function passed in is caught at run time instead (Cell's second runs).
  """
  def impure(binary) do
    {:ok, {_, [imports: imports]}} = :beam_lib.chunks(binary, [:imports])

    for {m, f, a} <- imports, funs = @impure[m], funs == :all or f in funs, uniq: true do
      "#{inspect(m)}.#{f}/#{a}"
    end
  end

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
        source = File.read!(file(hash, :ex))
        [{^mod, binary} | _] = Code.compile_string("defmodule #{inspect(mod)} do\n#{source}\nend", "gen/#{hash}.ex")
        unless :erlang.function_exported(mod, :step, 3), do: raise(ArgumentError, "generation #{hash} defines no step/3")
        Process.put({:mx_impure, hash}, impure(binary))
        mod
    end
  end
end

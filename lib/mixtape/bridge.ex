defmodule Mixtape.Bridge do
  @moduledoc """
  Call Clojerl functions from Elixir.

  ## Calling Convention

  Clojerl namespace `my-ns.core` becomes BEAM module `:"my-ns.core"`.
  Function `my-fn` becomes `:"my-fn"`.

      Mixtape.Bridge.call("my-ns.core", "my-fn", [arg])

  ## Data Conversion

  By default, results are returned as-is from the BEAM. If your Clojerl
  code returns `#erl{}` maps and vectors, they'll be native Elixir types
  with zero conversion overhead.

  If your Clojerl code returns Clojerl-native types (clojerl.Map, etc.),
  use `to_elixir/1` to convert them:

      result = Mixtape.Bridge.call("ns", "fn", [])
      Mixtape.Bridge.to_elixir(result)
  """

  @doc """
  Call a Clojerl function by namespace and function name.

  Returns the raw BEAM value. No automatic type conversion —
  use `#erl{}` in your Clojerl code for native Elixir maps,
  or call `to_elixir/1` on the result.
  """
  def call(ns, fn_name, args \\ []) do
    module = String.to_atom(ns)
    func = String.to_atom(fn_name)
    apply(module, func, args)
  end

  @doc """
  Evaluate a Clojerl expression string. Returns the result value.
  """
  def eval(code) when is_binary(code) do
    form = apply(:clj_reader, :read, [code])
    {value, _env} = apply(:clj_compiler, :eval, [form])
    value
  end

  @doc """
  Convert Clojerl types to Elixir types recursively.

  Only needed if your Clojerl code returns native Clojerl collections.
  Prefer using `#erl{}` in your Clojerl code instead.

  Handles:
  - `clojerl.Map` → Elixir map
  - `clojerl.Vector` → Elixir list
  - `clojerl.List` → Elixir list
  - `:undefined` → nil
  """
  def to_elixir(:undefined), do: nil

  def to_elixir(value) when is_tuple(value) and tuple_size(value) > 0 do
    case elem(value, 0) do
      tag when tag in [:clj_vector, :clj_map, :clj_list, :clj_cons, :clj_set] ->
        apply(:clj_rt, :to_list, [value]) |> Enum.map(&to_elixir/1)

      _ ->
        value
    end
  end

  def to_elixir(value) when is_map(value) do
    case Map.get(value, :__type__) do
      :"clojerl.Map" ->
        apply(:clj_rt, :to_list, [value])
        |> Enum.map(&to_elixir/1)
        |> Map.new(fn [k, v] -> {k, v} end)

      nil ->
        Map.new(value, fn {k, v} -> {to_elixir(k), to_elixir(v)} end)

      _ ->
        # Other Clojerl types (Vector, List, Set, etc.) → list
        apply(:clj_rt, :to_list, [value]) |> Enum.map(&to_elixir/1)
    end
  end

  def to_elixir(value) when is_list(value), do: Enum.map(value, &to_elixir/1)
  def to_elixir(value), do: value
end

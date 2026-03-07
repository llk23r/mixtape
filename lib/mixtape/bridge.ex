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
  def to_elixir(%{__type__: :"clojerl.Map", map: map}) do
    Map.new(map, fn {_hash, {k, v}} -> {to_elixir(k), to_elixir(v)} end)
  end

  def to_elixir(%{__type__: :"clojerl.Vector", array: arr}) do
    Enum.map(arr, &to_elixir/1)
  end

  def to_elixir(:undefined), do: nil
  def to_elixir(other), do: other
end

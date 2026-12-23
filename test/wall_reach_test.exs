defmodule Reach do
  # The path from a function to the first thing it reaches that is neither listed nor
  # trusted, or nil. `listed?` false asks about a function as if nothing were listed
  # but its callees (to show the guard sees a hole that is now off the list).
  def door(walk, {m, f, a}, _listed? \\ true), do: go(walk, m, f, a, [])

  def say({m, f, a}), do: "#{inspect(m)}.#{f}/#{a}"
  def say(other), do: inspect(other)

  defp go(walk, m, f, a, path) do
    key = {m, f, a}

    cond do
      path != [] and Map.has_key?(Mixtape.Pure.trusted(), key) ->
        nil

      true ->
        case Agent.get(walk, &Map.fetch(&1, key)) do
          {:ok, :visiting} ->
            nil

          {:ok, r} ->
            r

          :error ->
            Agent.update(walk, &Map.put(&1, key, :visiting))
            r = compute(walk, m, f, a, [key | path])
            Agent.update(walk, &Map.put(&1, key, r))
            r
        end
    end
  end

  defp leaf(m, f, a, path) do
    if Mixtape.Pure.allowed?(m, f, a) or Map.has_key?(Mixtape.Pure.trusted(), {m, f, a}),
      do: nil,
      else: found(Enum.reverse(path))
  end

  # Asked for every door (`all/2`), a door is written down and the walk goes on;
  # otherwise the first one is the answer.
  defp found(path) do
    case Process.get(:reach_all) do
      nil ->
        path

      seen ->
        Process.put(:reach_all, Map.put_new(seen, {Enum.at(path, -2), List.last(path)}, path))
        nil
    end
  end

  @doc "Every door the entries reach: `{caller, door} => an example path`."
  def all(walk, entries) do
    Process.put(:reach_all, %{})
    Enum.each(entries, &door(walk, &1))
    Process.delete(:reach_all)
  end

  @generated [
    :module_info,
    :__info__,
    :__struct__,
    :__protocol__,
    :__impl__,
    :__deriving__,
    :behaviour_info
  ]

  defp compute(walk, m, f, a, path) do
    with fs when is_map(fs) <- forms(m), clauses when clauses != nil <- fs[{f, a}] do
      calls = calls(clauses)

      if native?(calls) do
        leaf(m, f, a, path)
      else
        trusted = Mixtape.Pure.trusted()

        calls
        |> Enum.reject(fn
          {:local, f2, a2} ->
            Map.has_key?(
              trusted,
              {{m, f, a}, {if(Map.has_key?(fs, {f2, a2}), do: m, else: :erlang), f2, a2}}
            )

          {:remote, m2, f2, a2} ->
            Map.has_key?(trusted, {{m, f, a}, {m2, f2, a2}})

          _ ->
            false
        end)
        |> Enum.find_value(fn
          {:local, f2, a2} ->
            if Map.has_key?(fs, {f2, a2}),
              do: go(walk, m, f2, a2, path),
              else: go(walk, :erlang, f2, a2, path)

          {:remote, m2, f2, a2} ->
            go(walk, m2, f2, a2, path)

          {:anymod, f2, a2} ->
            Enum.find_value(Map.get(index(), {f2, a2}, []), &go(walk, &1, f2, a2, path))

          {:anyfun, m2, a2} ->
            Enum.find_value(for({f2, ^a2} <- exports(m2), do: f2), &go(walk, m2, &1, a2, path))

          {:dynamic, what} ->
            found(Enum.reverse([{:dynamic, what} | path]))
        end)
      end
    else
      :none -> leaf(m, f, a, path)
      nil -> if f in @generated, do: nil, else: leaf(m, f, a, path)
    end
  end

  # A function the VM runs natively: its code is only a stub that says so.
  defp native?(calls),
    do:
      Enum.any?(calls, &match?({:remote, :erlang, :nif_error, _}, &1)) or
        Enum.any?(calls, &match?({:local, :nif_stub_error, _}, &1))

  defp forms(m) do
    cached({:forms, m}, fn ->
      with path when is_list(path) <- :code.which(m),
           {:ok, {_, [debug_info: {:debug_info_v1, backend, data}]}} <-
             :beam_lib.chunks(path, [:debug_info]),
           {:ok, forms} <- backend.debug_info(:erlang_v1, m, data, []) do
        for {:function, _, name, arity, clauses} <- forms, into: %{}, do: {{name, arity}, clauses}
      else
        _ -> :none
      end
    end)
  end

  # Every module a program could name (Mixtape.Pure.nameable?), and every Erlang
  # module, since any atom a program writes can stand for one.
  def nameable do
    cached(:nameable, fn ->
      for {name, _, _} <- :code.all_available(),
          m = List.to_atom(name),
          not String.starts_with?(to_string(name), "Elixir.") or Mixtape.Pure.nameable?(m),
          do: m
    end)
  end

  # {fun, arity} => the modules that export it, of those a program could name: where
  # a call on a module found in data can land.
  defp index do
    cached(:index, fn ->
      for m <- nameable(), e <- exports(m), reduce: %{} do
        acc -> Map.update(acc, e, [m], &[m | &1])
      end
    end)
  end

  defp exports(m) do
    cached({:exports, m}, fn ->
      case :code.which(m) do
        path when is_list(path) ->
          case :beam_lib.chunks(path, [:exports]) do
            {:ok, {_, [exports: e]}} -> e
            _ -> []
          end

        _ ->
          try do
            m.module_info(:exports)
          rescue
            _ -> []
          end
      end
    end)
  end

  defp cached(key, fun) do
    case :persistent_term.get({__MODULE__, key}, nil) do
      nil -> tap(fun.(), &:persistent_term.put({__MODULE__, key}, &1))
      v -> v
    end
  end

  defp calls(term), do: walk(term, []) |> Enum.uniq()
  # apply(Module, fun, [a]): any function of that module, of that arity.
  defp walk(
         {:call, _, {:remote, _, {:atom, _, :erlang}, {:atom, _, :apply}},
          [{:atom, _, m}, fun, list]} = t,
         acc
       )
       when elem(fun, 0) != :atom do
    case length_of(list) do
      nil -> [{:dynamic, inspect(t, limit: 4)} | walk([fun, list], acc)]
      n -> walk([fun, list], [{:anyfun, m, n} | acc])
    end
  end

  # apply(module, :fun, [a, b]): a call to fun/2 on whatever module it is given.
  defp walk(
         {:call, _, {:remote, _, {:atom, _, :erlang}, {:atom, _, :apply}},
          [mod, {:atom, _, f}, list]} = t,
         acc
       ) do
    case length_of(list) do
      nil ->
        walk(Tuple.to_list(t), acc) |> then(&[{:dynamic, inspect(t, limit: 4)} | &1])

      n ->
        walk([mod, list], [
          case mod do
            {:atom, _, m} -> {:remote, m, f, n}
            _ -> {:anymod, f, n}
          end
          | acc
        ])
    end
  end

  defp walk({:call, _, {:remote, _, {:atom, _, m}, {:atom, _, f}}, args}, acc),
    do: walk(args, [{:remote, m, f, length(args)} | acc])

  defp walk({:call, _, {:remote, _, mod, {:atom, _, f}}, args}, acc),
    do: walk([mod, args], [{:anymod, f, length(args)} | acc])

  defp walk({:call, _, {:remote, _, {:atom, _, m}, fun}, args}, acc),
    do: walk([fun, args], [{:anyfun, m, length(args)} | acc])

  defp walk({:call, _, {:remote, _, _, _} = r, args}, acc),
    do: walk(args, [{:dynamic, inspect(r, limit: 4)} | acc])

  defp walk({:call, _, {:atom, _, f}, args}, acc),
    do: walk(args, [{:local, f, length(args)} | acc])

  defp walk({:fun, _, {:function, f, a}}, acc) when is_atom(f), do: [{:local, f, a} | acc]

  defp walk({:fun, _, {:function, {:atom, _, m}, {:atom, _, f}, {:integer, _, a}}}, acc),
    do: [{:remote, m, f, a} | acc]

  defp walk({:fun, _, {:function, _, _, _}} = t, acc),
    do: [{:dynamic, inspect(t, limit: 4)} | acc]

  defp walk(t, acc) when is_tuple(t), do: walk(Tuple.to_list(t), acc)
  defp walk(l, acc) when is_list(l), do: Enum.reduce(l, acc, &walk(&1, &2))
  defp walk(_, acc), do: acc

  defp length_of({nil, _}), do: 0

  defp length_of({:cons, _, _, tail}),
    do:
      (case length_of(tail) do
         nil -> nil
         n -> n + 1
       end)

  defp length_of(_), do: nil
end

defmodule Mixtape.WallReachTest do
  # The wall's list says "these only compute". This proves it, on the VM it runs on:
  # every listed function is followed through the code it calls, in every module that
  # code could name, down to what the VM does natively. What it reaches must be listed
  # or trusted (Mixtape.Pure.trusted, each with why). A new Elixir or OTP can add a
  # function to a listed module, or change what one calls: this is where that shows.
  use ExUnit.Case, async: true
  alias Mixtape.Pure

  @moduletag timeout: 120_000 * Mixtape.Case.slow()

  test "nothing on the wall's list reaches what a program may not do" do
    entries =
      for m <- Reach.nameable(),
          Pure.nameable?(m),
          Code.ensure_loaded?(m),
          {f, a} <- m.module_info(:exports),
          Pure.allowed?(m, f, a),
          f not in [:module_info, :__info__],
          not String.starts_with?(Atom.to_string(f), "MACRO-"),
          do: {m, f, a}

    assert length(entries) > 1000, "the list was read: #{length(entries)} functions"
    {:ok, walk} = Agent.start_link(fn -> %{} end)
    found = Reach.all(walk, entries)

    assert found == %{},
           "listed functions reach #{map_size(found)} things a program may not do. Take what leads there off the list in Mixtape.Pure, " <>
             "or, if it only computes, add it (or the one call) to Mixtape.Pure.trusted with why:\n" <>
             Enum.map_join(found, "\n", fn {{from, door}, path} ->
               "  #{Reach.say(from)} > #{Reach.say(door)}, as: " <>
                 Enum.map_join(
                   Enum.take(path, 2) ++ ["..."] ++ Enum.take(path, -5),
                   " > ",
                   &Reach.say/1
                 )
             end)
  end

  test "the guard sees a hole: a function that makes atoms, a write to global state, the clock" do
    {:ok, walk} = Agent.start_link(fn -> %{} end)

    for {m, f, a} <- [
          {List, :to_atom, 1},
          {Inspect.Opts, :default_inspect_fun, 1},
          {:calendar, :iso_week_number, 0},
          {URI, :default_port, 2}
        ] do
      assert Reach.door(walk, {m, f, a}, false),
             "#{inspect(m)}.#{f}/#{a} is a hole the guard must see"
    end
  end
end

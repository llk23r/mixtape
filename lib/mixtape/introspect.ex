defmodule Mixtape.Introspect do
  @moduledoc """
  State shape description for GUI tree-views.

  Walks an agent's state and returns a typed, expandable tree structure
  that a GUI can render without knowing the data in advance.

      Mixtape.Introspect.describe(:counter)
      #=> %{
      #     type: :map,
      #     count: 2,
      #     children: [
      #       %{key: :count, type: :integer, value: 15, expandable: false},
      #       %{key: :items, type: :list, count: 3, expandable: true,
      #         preview: "[\"a\", \"b\", \"c\"]"}
      #     ]
      #   }

      Mixtape.Introspect.describe(:counter, [:items])
      #=> %{type: :list, count: 3, children: [
      #     %{index: 0, type: :binary, value: "a", expandable: false}, ...
      #   ]}
  """

  @doc "Describe the full state shape of an agent."
  def describe(agent) do
    state = Mixtape.AgentServer.ask(agent)
    describe_value(state)
  end

  @doc "Describe a nested path within an agent's state."
  def describe(agent, path) when is_list(path) do
    state = Mixtape.AgentServer.ask(agent)
    value = get_in_flexible(state, path)
    describe_value(value)
  end

  @doc "Describe an arbitrary value (not tied to an agent)."
  def describe_value(value) when is_map(value) do
    children =
      value
      |> Enum.sort_by(fn {k, _} -> inspect(k) end)
      |> Enum.map(fn {k, v} ->
        child = describe_child(v)
        Map.put(child, :key, k)
      end)

    %{type: :map, count: map_size(value), children: children}
  end

  def describe_value(value) when is_list(value) do
    children =
      value
      |> Enum.with_index()
      |> Enum.map(fn {v, i} ->
        child = describe_child(v)
        Map.put(child, :index, i)
      end)

    %{type: :list, count: length(value), children: children}
  end

  def describe_value(value) when is_tuple(value) do
    elements = Tuple.to_list(value)

    children =
      elements
      |> Enum.with_index()
      |> Enum.map(fn {v, i} ->
        child = describe_child(v)
        Map.put(child, :index, i)
      end)

    %{type: :tuple, count: tuple_size(value), children: children}
  end

  def describe_value(value) do
    %{type: type_of(value), value: value, expandable: false}
  end

  # --- Child description (shallow, for list rendering) ---

  defp describe_child(value) when is_map(value) do
    %{
      type: :map,
      count: map_size(value),
      expandable: map_size(value) > 0,
      preview: inspect(value, limit: 3, printable_limit: 60) |> String.slice(0..59)
    }
  end

  defp describe_child(value) when is_list(value) do
    %{
      type: :list,
      count: length(value),
      expandable: length(value) > 0,
      preview: inspect(value, limit: 3, printable_limit: 60) |> String.slice(0..59)
    }
  end

  defp describe_child(value) when is_tuple(value) do
    %{
      type: :tuple,
      count: tuple_size(value),
      expandable: tuple_size(value) > 0,
      preview: inspect(value, limit: 3, printable_limit: 60) |> String.slice(0..59)
    }
  end

  defp describe_child(value) do
    %{type: type_of(value), value: value, expandable: false}
  end

  # --- Type classification ---

  defp type_of(v) when is_integer(v), do: :integer
  defp type_of(v) when is_float(v), do: :float
  defp type_of(v) when is_binary(v), do: :binary
  defp type_of(v) when is_atom(v), do: :atom
  defp type_of(v) when is_boolean(v), do: :boolean
  defp type_of(v) when is_pid(v), do: :pid
  defp type_of(v) when is_reference(v), do: :reference
  defp type_of(v) when is_function(v), do: :function
  defp type_of(v) when is_port(v), do: :port
  defp type_of(_), do: :other

  # --- Flexible get_in that works with atom and string keys ---

  defp get_in_flexible(value, []), do: value

  defp get_in_flexible(value, [key | rest]) when is_map(value) do
    v = Map.get(value, key) || Map.get(value, to_string(key))
    get_in_flexible(v, rest)
  end

  defp get_in_flexible(value, [index | rest]) when is_list(value) and is_integer(index) do
    get_in_flexible(Enum.at(value, index), rest)
  end

  defp get_in_flexible(value, _), do: value
end

defmodule Mixtape.Wires do
  @moduledoc """
  The names in a Cell's `wires` file.

  A program knows an input or an output by a name, `orders`. The file has an entry for
  every wire that name was ever bound to, because a Log has one writer for as long as it
  exists: a name that is cut and wired again gets a new log and a new entry, `orders~2`,
  and the steps recorded before go on meaning the old one.

  An entry with `"cut"` takes nothing more: its writer is gone, and its reader reads what
  is left. One with `"gone"` was in the directory of a Cell that has been removed.
  """

  @doc "The name a program uses for an entry."
  def base(key), do: key |> String.split("~", parts: 2) |> hd()

  @doc "The entry a name is bound to now: `{key, entry}`, or nil."
  def live(entries, name), do: Enum.find(entries, fn {key, w} -> base(key) == name and !w["cut"] end)

  @doc "The key for a new wire with this name."
  def free(entries, name) do
    if Map.has_key?(entries, name), do: Enum.find_value(Stream.iterate(2, &(&1 + 1)), &if(not Map.has_key?(entries, "#{name}~#{&1}"), do: "#{name}~#{&1}")), else: name
  end

  @doc "What is wrong with a name for a new input or output, or nil. It becomes the name of a file."
  def problem(name) do
    unless is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/, name), do: "an input or output is named with letters, digits, _, - and dots, not #{inspect(name, printable_limit: 60)}"
  end
end

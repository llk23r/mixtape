defmodule Mixtape.Slots do
  @moduledoc """
  The numbers a Cell and a Log keep in memory, where every process can read them.

  Each is a row of atomics, and this is the one place that says which slot is which. A
  module takes the ones it uses by name (`@n Slots.cell(:n)`), as it is compiled, so a
  name that is not here does not compile.
  """

  # The kernel owns them, so they outlive the Cell's process. `infl_wire` and `infl_seq`
  # are the line being run: the input by its name's hash, since a position would move when
  # an input is added. `os_pid` is the outside program the Cell waits for.
  @cell ~w(started armed awake infl_wire infl_seq attempts n well os_pid)a

  # The last line that was: written; put in the file; evicted from memory; finished by the
  # log's reader; (whether it has one); safe, in the journal or in its file before the cut;
  # finished by whoever follows it; dropped (`Mixtape.Forget`); put in a sealed file.
  @log ~w(written flushed evicted consumed reader committed followed dropped sealed)a

  def cell(name), do: at(@cell, name)
  def log(name), do: at(@log, name)

  def new_cell, do: :atomics.new(length(@cell), signed: true)
  def new_log, do: :atomics.new(length(@log), signed: true)

  defp at(names, name) do
    case Enum.find_index(names, &(&1 == name)) do
      nil -> raise ArgumentError, "no slot #{inspect(name)}"
      i -> i + 1
    end
  end
end

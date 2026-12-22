defmodule Mixtape.Segments do
  @moduledoc """
  How one log lies on disk.

  A log is written to `NAME.log`. When that file is long enough it is sealed: renamed
  to `NAME.log.FROM-TO`, the numbers of its first and last line, and a new `NAME.log`
  is begun. A sealed file never changes; it can only be dropped, oldest first. The
  names say everything, so there is no index to keep in step: the lines in `NAME.log`
  come after the last sealed one, and the log begins at the first.

  Every function takes the path of `NAME.log`, and works the same from inside a running
  system and from a tool beside it.
  """

  @doc "The sealed files, oldest first: `[{from, to, path}]`."
  def sealed(file) do
    lead = Path.basename(file) <> "."

    case File.ls(Path.dirname(file)) do
      {:ok, names} ->
        for(name <- names, String.starts_with?(name, lead), {from, to} <- range(String.replace_prefix(name, lead, "")), do: {from, to, Path.join(Path.dirname(file), name)})
        |> Enum.sort(:desc)
        |> unbroken()

      _ ->
        []
    end
  end

  # A power cut can bring back a file that was dropped, and not the one after it. A log is
  # what runs without a gap up to its end.
  defp unbroken(newest_first) do
    Enum.reduce_while(newest_first, [], fn
      part, [] -> {:cont, [part]}
      {_, to, _} = part, [{from, _, _} | _] = acc -> if(to == from - 1, do: {:cont, [part | acc]}, else: {:halt, acc})
    end)
  end

  @doc "At a boot: remove sealed files from before a gap."
  def tidy(file) do
    kept = for {_, _, path} <- sealed(file), do: path
    lead = Path.basename(file) <> "."
    dir = Path.dirname(file)
    for name <- File.ls!(dir), String.starts_with?(name, lead), range(String.replace_prefix(name, lead, "")) != [], path = Path.join(dir, name), path not in kept, do: Mixtape.Disk.rm(path)
    :ok
  end

  defp range(text) do
    with [a, b] <- String.split(text, "-"), {from, ""} <- Integer.parse(a), {to, ""} <- Integer.parse(b), do: [{from, to}], else: (_ -> [])
  end

  @doc "The last sealed line: `NAME.log` holds the lines after it."
  def base(file), do: file |> sealed() |> base_of()
  defp base_of(sealed), do: sealed |> List.last({0, 0, nil}) |> elem(1)

  @doc "The number of the first line still kept."
  def first(file), do: file |> sealed() |> List.first({1, 0, nil}) |> elem(0)

  @doc "How many lines the log has ever had, dropped ones included."
  def count(file), do: base(file) + newlines(file)

  defp newlines(file) do
    case File.read(file) do
      {:ok, data} -> data |> :binary.matches("\n") |> length()
      _ -> 0
    end
  end

  @doc "Every kept line: `{number of the first, [line]}`."
  def lines(file) do
    sealed = sealed(file)
    datas = for path <- Enum.map(sealed, &elem(&1, 2)) ++ [file], do: File.read(path)
    {old, [open]} = Enum.split(datas, -1)

    # A file sealed or dropped while this was reading: look again.
    if sealed(file) == sealed and Enum.all?(old, &match?({:ok, _}, &1)) do
      open = with({:ok, data} <- open, do: data, else: (_ -> ""))
      {first_of(sealed), Enum.flat_map(for({:ok, d} <- old, do: d) ++ [open], &String.split(&1, "\n", trim: true))}
    else
      lines(file)
    end
  end

  defp first_of(sealed), do: sealed |> List.first({1, 0, nil}) |> elem(0)

  @doc "Up to `count` lines from line `seq` on, all from one file. `[]` if it is dropped or not written."
  def chunk(file, seq, count) do
    sealed = sealed(file)

    case Enum.find(sealed, fn {_, to, _} -> to >= seq end) do
      {from, _, _} when from > seq ->
        []

      {from, _, path} ->
        take(path, seq - from, count) || chunk(file, seq, count)

      nil ->
        lines = take(file, seq - base_of(sealed) - 1, count) || []
        if base(file) == base_of(sealed), do: lines, else: chunk(file, seq, count)
    end
  end

  defp take(path, skip, count) do
    path |> File.stream!() |> Stream.drop(skip) |> Stream.take(count) |> Enum.map(&String.trim_trailing(&1, "\n"))
  rescue
    File.Error -> nil
  end

  @doc """
  Seal `NAME.log`, which ends at line `to` and is on the disk. One rename, and on the disk
  before a line goes to the new `NAME.log`: it has happened or it has not.
  """
  def seal(file, to) do
    from = base(file) + 1

    if to >= from do
      :ok = Mixtape.Disk.rename(file, "#{file}.#{from}-#{to}")
      :ok = Mixtape.Disk.touch(file)
      :ok = Mixtape.Disk.sync_dir(Path.dirname(file))
    end

    :ok
  end

  @doc "Every log under a root, by the path of its `NAME.log`, whether or not that file exists just now."
  def files(root) do
    for(glob <- ["*.log", "*.log.*-*", "cells/**/*.log", "cells/**/*.log.*-*"], file <- Path.wildcard(Path.join(root, glob)), do: String.replace(file, ~r/\.log\.\d+-\d+\z/, ".log"))
    |> Enum.uniq()
  end
end

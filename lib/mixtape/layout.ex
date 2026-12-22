defmodule Mixtape.Layout do
  @moduledoc """
  A layout is a file that says what a system is made of: one `mx` command per line,
  the same words you would type.

      spawn /shop/totals totals.ex {"time_ms": 500}
      inlet /shop/totals orders
      tap   /shop/totals out
      wire  /shop/a out /shop/b in 64
      wire  /shop/a later /shop/a wakes --delay 500
      follow events /ops/watch all

  `plan/2` reads a layout and the system's files and returns the commands that would
  make the system match: a Cell that is missing is spawned, a Cell whose program file
  changed gets the new program (its state carries over), a wire, inlet, tap or follow
  that is missing is made. Nothing is ever removed, and a wire that exists but differs
  is reported: cutting it (`mx unwire`) is for whoever runs the system to decide. Limits the layout
  states and the Cell does not have are set.

  It only reads. `mx apply` runs what it prints.
  """

  alias Mixtape.{Gen, Tools}

  @doc "The commands that make the system at `root` match the layout in `file`: `{commands, problems}`."
  def plan(root, file) do
    dir = Path.dirname(Path.expand(file))
    cells = MapSet.new(Tools.cells(root))

    {todo, problems, _} =
      file
      |> File.read!()
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reduce({[], [], cells}, fn {line, n}, {todo, problems, cells} ->
        case words(line) do
          [] ->
            {todo, problems, cells}

          ["spawn", cell, program | limits] ->
            path = Path.expand(program, dir)
            limits = Enum.join(limits, " ")

            cond do
              not File.exists?(path) -> {todo, problems ++ ["line #{n}: no program file #{path}"], cells}
              not MapSet.member?(cells, cell) -> {todo ++ [["spawn", cell, path] ++ if(limits == "", do: [], else: [limits])], problems, MapSet.put(cells, cell)}
              true ->
                swap = if gen(root, cell) != Gen.hash(File.read!(path)), do: [["exec", cell, path]], else: []
                {todo ++ swap ++ limits_change(root, cell, limits), problems, cells}
            end

          ["inlet", cell, input] ->
            need(todo, problems, cells, n, cell, live(root, cell, "in", input), &(&1["from"] == "door"), ["inlet", cell, input], "#{cell} input #{input}")

          ["tap", cell, output] ->
            need(todo, problems, cells, n, cell, live(root, cell, "out", output), &(&1["to"] == nil), ["tap", cell, output], "#{cell} output #{output}")

          ["follow", log, cell, input] ->
            need(todo, problems, cells, n, cell, live(root, cell, "in", input), &(&1["follow"] == true and &1["log"] == Mixtape.log_path(log)), ["follow", log, cell, input], "#{cell} input #{input}")

          ["wire", from, out, to, input | rest] ->
            {cap, delay} = wire_options(rest)
            command = ["wire", from, out, to, input, "#{cap}"] ++ if(delay, do: ["--delay", "#{delay}"], else: [])
            there = live(root, to, "in", input)
            here = live(root, from, "out", out)

            cond do
              not MapSet.member?(cells, from) or not MapSet.member?(cells, to) ->
                {todo, problems ++ ["line #{n}: #{if MapSet.member?(cells, from), do: to, else: from} is not a Cell (spawn it on an earlier line)"], cells}

              there == nil and here == nil ->
                {todo ++ [command], problems, cells}

              there != nil and here != nil and there["from"] == from and here["to"] == to and here["log"] == there["log"] and there["delay"] == delay ->
                {todo, problems, cells}

              true ->
                {todo, problems ++ ["line #{n}: #{from} [#{out}] or #{to} [#{input}] is already wired, and differently, so it is left as it is (mx unwire cuts it)"], cells}
            end

          other ->
            {todo, problems ++ ["line #{n}: not understood: #{Enum.join(other, " ")}"], cells}
        end
      end)

    {todo, problems}
  end

  # Make it if it is missing; leave it if it is the same; say so if it differs.
  defp need(todo, problems, cells, n, cell, existing, same?, command, what) do
    cond do
      not MapSet.member?(cells, cell) -> {todo, problems ++ ["line #{n}: no Cell #{cell} (spawn it on an earlier line)"], cells}
      existing == nil -> {todo ++ [command], problems, cells}
      same?.(existing) -> {todo, problems, cells}
      true -> {todo, problems ++ ["line #{n}: #{what} exists and is wired differently, so it is left as it is (mx unwire cuts it)"], cells}
    end
  end

  defp words(line) do
    # Limits are JSON and may hold spaces and "#": everything from the first "{" is one word.
    [before | json] = String.split(line, "{", parts: 2)

    case {String.split(before, "#", parts: 2), json} do
      {[before], [json]} -> String.split(before) ++ [uncomment("{" <> json)]
      {[before | _], _} -> String.split(before)
    end
  end

  # JSON with a comment after it: cut at the last "#" until what is left is JSON.
  defp uncomment(text, whole \\ nil) do
    text = String.trim(text)

    case {JSON.decode(text), String.split(text, "#")} do
      {{:ok, _}, _} -> text
      {_, [_]} -> whole || text
      {_, parts} -> parts |> Enum.drop(-1) |> Enum.join("#") |> uncomment(whole || text)
    end
  end

  defp wire_options(rest) do
    case rest do
      ["--delay", ms] -> {1024, String.to_integer(ms)}
      [cap, "--delay", ms] -> {String.to_integer(cap), String.to_integer(ms)}
      [cap] -> {String.to_integer(cap), nil}
      [] -> {1024, nil}
    end
  end

  defp gen(root, cell), do: root |> Path.join(Tools.cell_file(cell, "gen")) |> File.read!() |> String.trim()

  # A Cell planned on an earlier line is not on disk yet: it has no wires.
  defp wires(root, cell) do
    case File.read(Path.join(root, Tools.cell_file(cell, "wires"))) do
      {:ok, data} -> JSON.decode!(data)
      _ -> %{"in" => %{}, "out" => %{}}
    end
  end

  defp live(root, cell, way, name) do
    with {_, w} <- Mixtape.Wires.live(wires(root, cell)[way], name), do: w
  end

  # Limits the layout states and the Cell does not have: set them (the Cell is started again to take them).
  defp limits_change(_root, _cell, ""), do: []

  defp limits_change(root, cell, limits) do
    now = root |> Path.join(Tools.cell_file(cell, "limits")) |> File.read!() |> JSON.decode!()
    want = JSON.decode!(limits)
    if Map.take(now, Map.keys(want)) == want, do: [], else: [["limits", cell, limits]]
  end

  @doc "`plan`, as the commands themselves, one per line; problems go to standard error. Returns :ok or :problems."
  def print_plan(root, file) do
    {todo, problems} = plan(root, file)
    for command <- todo, do: IO.puts(Enum.map_join(command, " ", &quote_word/1))
    for problem <- problems, do: IO.puts(:stderr, problem)
    if problems == [], do: :ok, else: :problems
  end

  defp quote_word(word), do: if(String.match?(word, ~r{^[A-Za-z0-9_./:-]+$}), do: word, else: "'" <> String.replace(word, "'", "'\\''") <> "'")
end

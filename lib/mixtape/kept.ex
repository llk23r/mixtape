defmodule Mixtape.Kept do
  @moduledoc """
  Kept files: bytes too big for a line (a screenshot, a page), each named by the
  SHA-256 of its content, in `kept/` under the root.

  An outside program hands one over by naming it in its answer (`Mixtape.Exec`). A
  Cell that was sent the name reads it with `ctx.read.(name)`. The name is the
  content, so reading is computing: the same name gives the same bytes now, in
  recovery, in `why` and in `try`. That is checked at every read, so a file changed
  on disk fails the step and never changes a result.
  """

  @doc "At a boot: what a crash left half kept."
  def tidy(root) do
    with {:ok, names} <- File.ls(Path.join(root, "kept")), do: for(name <- names, byte_size(name) != 64, do: Mixtape.Disk.rm(file(root, name)))
    :ok
  end

  @doc "Where a kept file is."
  def file(root, name), do: Path.join([root, "kept", name])

  @doc "Keep these bytes; returns their name. The same bytes are stored once."
  def put(root, bytes) do
    name = name(bytes)
    file = file(root, name)
    Mixtape.Unnamed.fresh(name)

    unless File.read(file) == {:ok, bytes} do
      Mixtape.Disk.mkdir(Path.dirname(file))
      tmp = "#{file}.#{System.unique_integer([:positive])}"
      # On the disk before any line can name it.
      Mixtape.Disk.durable!(tmp, bytes)
      :ok = Mixtape.Disk.chmod(tmp, 0o444)
      :ok = Mixtape.Disk.rename(tmp, file)
      :ok = Mixtape.Disk.sync_dir(Path.dirname(file))
    end

    name
  end

  @doc "The bytes of a kept file. Raises if there is none, or if it is no longer what its name says."
  def read(root, name) do
    unless is_binary(name) and Regex.match?(~r/\A[0-9a-f]{64}\z/, name), do: raise(ArgumentError, "not the name of a kept file: #{inspect(name, printable_limit: 80)}")

    case File.read(file(root, name)) do
      {:ok, bytes} -> if name(bytes) == name, do: bytes, else: raise(ArgumentError, "kept file #{name} was changed on disk")
      {:error, _} -> raise ArgumentError, "no kept file #{name}"
    end
  end

  @doc """
  Take over the files an outside program named in its answer: `"keep": {"shot": "a.png"}`
  becomes `"kept": {"shot": name}`. Each must be inside `dir`, the program's own
  directory, because the original is removed once it is kept.
  """
  def take(%{"keep" => %{} = keep} = answer, root, dir) do
    found =
      for {label, path} <- keep do
        with true <- is_binary(path),
             {:ok, inside} <- Path.safe_relative(path, dir),
             {:ok, bytes} <- File.read(Path.join(dir, inside)) do
          {label, Path.join(dir, inside), bytes}
        else
          _ -> {:error, "could not keep #{label}: no file #{inspect(path, printable_limit: 120)} in MX_FILES"}
        end
      end

    case List.keyfind(found, :error, 0) do
      {:error, why} ->
        %{"error" => why}

      nil ->
        kept = Map.new(found, fn {label, _, bytes} -> {label, put(root, bytes)} end)
        for {_, path, _} <- found, do: File.rm(path)
        answer |> Map.delete("keep") |> Map.put("kept", kept)
    end
  end

  def take(%{"keep" => _}, _root, _dir), do: %{"error" => ~s(could not keep: "keep" is an object of label and file name)}
  def take(answer, _root, _dir), do: answer

  defp name(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end

ExUnit.start(timeout: 60_000)

defmodule Mixtape.Case do
  @moduledoc """
  Helpers for guard tests. Tests check the system the way an agent would: through
  the files under the root, after a sync.
  """

  def fresh_root(name) do
    root = Path.join(System.tmp_dir!(), "mixtape-#{name}-#{System.unique_integer([:positive])}")
    File.rm_rf!(root)
    root
  end

  @doc "Wait until `fun` returns true. A guard that cannot finish fails; it never hangs."
  def wait_until(what, timeout_ms, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    wait_loop(what, deadline, fun)
  end

  defp wait_loop(what, deadline, fun) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> raise "timed out waiting for #{what}"
      true ->
        Process.sleep(5)
        wait_loop(what, deadline, fun)
    end
  end

  def lines(root, path) do
    root |> Path.join(path) |> File.stream!() |> Enum.map(&JSON.decode!/1)
  end

  def gen!(source) do
    {:ok, hash} = Mixtape.gen(source)
    hash
  end

  @doc "Send, waiting while the inlet is full."
  def send!(to, inn, body) do
    case Mixtape.send(to, inn, body) do
      {:ok, id} ->
        id

      {:error, :full} ->
        Process.sleep(1)
        send!(to, inn, body)
    end
  end
end

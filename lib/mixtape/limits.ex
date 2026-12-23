defmodule Mixtape.Limits do
  @moduledoc """
  What a Cell's parent can set for it: every limit, what it is when nothing is said, and
  what it may be. The one place that knows; a limit that is not here is refused.

  One step holds at most half of the machine's memory. Every Cell shares one VM, so the
  bound is there for what would take them all down, not to say how much a program should
  need: one that needs more than half the machine needs `heap_mb` set, or a larger machine.
  """

  @doc "What holds when a Cell's parent said nothing. null in its limits takes a bound away."
  def defaults, do: %{"time_ms" => 30_000, "heap_mb" => half(), "attempts" => 3, "ckpt" => 64, "check_first" => 100, "check_every" => 100}

  @doc "What is wrong with limits a parent wants to set, or nil."
  def problem(%{} = set), do: Enum.find_value(set, fn {name, value} -> wrong(name, value) end)
  def problem(_), do: "limits are an object of names and values"

  defp wrong(name, value) when name in ["time_ms", "heap_mb", "attempts"], do: unless(value == nil or whole?(value), do: "#{name} is a whole number above 0, or null for no bound")
  defp wrong("ckpt", value), do: unless(whole?(value), do: "ckpt is a whole number above 0")
  defp wrong(name, value) when name in ["check_first", "check_every"], do: unless(value == 0 or whole?(value), do: "#{name} is a whole number; 0 checks none")
  defp wrong(name, value) when name in ["stay", "door"], do: unless(is_boolean(value), do: "#{name} is true or false")
  defp wrong("chaos", value), do: unless(is_number(value) and value >= 0 and value <= 1, do: "chaos is a chance between 0 and 1")
  defp wrong("keep_mb", value), do: unless(value == nil or (is_number(value) and value > 0), do: "keep_mb is a number of megabytes above 0, or null to keep everything")
  defp wrong("env", value), do: env(value)
  defp wrong(name, _), do: "there is no limit called #{name}"

  defp whole?(value), do: is_integer(value) and value > 0

  defp env(nil), do: nil

  defp env(%{} = env) do
    Enum.find_value(env, fn {k, v} ->
      cond do
        not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, k) -> "env: #{inspect(k)} is not a variable name"
        String.starts_with?(k, "MX_") -> "env: #{k} is the kernel's to set (names starting with MX_ are)"
        not is_binary(v) or String.contains?(v, <<0>>) -> "env: the value of #{k} must be a string"
        true -> nil
      end
    end)
  end

  defp env(_), do: "env is an object of names and strings"

  # Asked of the machine once.
  defp half do
    with nil <- :persistent_term.get(:mx_half, nil) do
      mb = max(div(memory(), 2 * 1_048_576), 1)
      :persistent_term.put(:mx_half, mb)
      mb
    end
  end

  # The machine's memory in bytes; 2 GB where it cannot be asked.
  defp memory do
    with {:error, _} <- File.read("/proc/meminfo"), {out, 0} <- System.cmd("/usr/sbin/sysctl", ["-n", "hw.memsize"], stderr_to_stdout: true) do
      out |> String.trim() |> String.to_integer()
    else
      {:ok, text} -> text |> then(&Regex.run(~r/MemTotal:\s+(\d+) kB/, &1)) |> List.last() |> String.to_integer() |> Kernel.*(1024)
      _ -> 2 * 1_073_741_824
    end
  rescue
    _ -> 2 * 1_073_741_824
  end
end

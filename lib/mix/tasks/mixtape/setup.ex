defmodule Mix.Tasks.Mixtape.Setup do
  @moduledoc "Clone and build clojerl from source."
  @shortdoc "Bootstrap the Clojerl runtime"

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    root = Mixtape.Runtime.clojerl_root()
    repo = Application.get_env(:mixtape, :clojerl_repo, "https://github.com/llk23r/clojerl.git")
    ref = Application.get_env(:mixtape, :clojerl_ref, "master")
    ebin = Path.join([root, "_build", "default", "lib", "clojerl", "ebin"])

    cond do
      File.dir?(ebin) ->
        Mix.shell().info("Clojerl already built at #{root}")

      File.dir?(root) ->
        Mix.shell().info("Building clojerl at #{root}...")
        build!(root)

      true ->
        Mix.shell().info("Cloning clojerl from #{repo} (#{ref})...")
        clone!(repo, ref, root)
        Mix.shell().info("Building clojerl...")
        build!(root)
    end

    Mix.shell().info("Clojerl ready.")
  end

  defp clone!(repo, ref, dest) do
    case System.cmd("git", ["clone", "--depth", "1", "--branch", ref, repo, dest],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {output, code} -> Mix.raise("git clone failed (exit #{code}):\n#{output}")
    end
  end

  defp build!(root) do
    case System.cmd("make", [], cd: root, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, code} -> Mix.raise("make failed (exit #{code}):\n#{output}")
    end
  end
end

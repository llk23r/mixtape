defmodule Mixtape.Runtime do
  @moduledoc """
  Boots the Clojerl runtime and compiles .clje source files.

  Call `boot!/0` in your Application.start/2 to:
  1. Inject clojerl beam files into the VM code path
  2. Start the clojerl OTP application
  3. Compile all .clje source files
  """

  require Logger

  # Captured at compile time — resolves to the framework's source dir
  @framework_root Path.join([__DIR__, "..", ".."]) |> Path.expand()

  @doc """
  Boot the Clojerl runtime and compile .clje files.

  Raises if clojerl is not installed. Run `mix mixtape.setup` first.
  """
  def boot! do
    case load_beams() do
      :ok ->
        start_runtime!()
        compile_sources!()
        :ok

      {:error, :not_built} ->
        raise "Clojerl not found at #{clojerl_root()}. Run `mix mixtape.setup` first."
    end
  end

  @doc """
  Boot the Clojerl runtime, returning :ok or {:error, reason}.

  Use this instead of `boot!/0` when you want graceful degradation.
  """
  def boot do
    case load_beams() do
      :ok ->
        start_runtime!()
        compile_sources!()
        :ok

      {:error, reason} ->
        Logger.warning("Mixtape: Clojerl not available (#{reason}). Run `mix mixtape.setup`.")
        {:error, reason}
    end
  end

  @doc """
  Returns the path where clojerl is installed.
  """
  def clojerl_root do
    Application.get_env(:mixtape, :clojerl_root, Path.join(File.cwd!(), "_clojerl"))
  end

  @doc """
  Returns the configured paths to search for .clje source files.
  """
  def clje_paths do
    Application.get_env(:mixtape, :clje_paths, ["clje"])
  end

  # --- Private ---

  defp framework_clje_path do
    clje = Path.join(@framework_root, "clje")
    if File.dir?(clje), do: [clje], else: []
  end

  defp load_beams do
    root = clojerl_root()
    ebin = Path.join([root, "_build", "default", "lib", "clojerl", "ebin"])

    if File.dir?(ebin) do
      # Add clojerl's own ebin
      :code.add_pathz(String.to_charlist(ebin))

      # Add all transitive dependency ebins
      deps_lib = Path.join([root, "_build", "default", "lib"])

      if File.dir?(deps_lib) do
        deps_lib
        |> File.ls!()
        |> Enum.each(fn dep ->
          dep_ebin = Path.join([deps_lib, dep, "ebin"])
          if File.dir?(dep_ebin), do: :code.add_pathz(String.to_charlist(dep_ebin))
        end)
      end

      :ok
    else
      {:error, :not_built}
    end
  end

  defp start_runtime! do
    :application.ensure_all_started(:clojerl)
  end

  defp compile_sources! do
    all_paths = framework_clje_path() ++ clje_paths()

    all_paths
    |> Enum.flat_map(fn path ->
      path
      |> Path.join("**/*.clje")
      |> Path.wildcard()
    end)
    |> Enum.uniq()
    |> Enum.each(fn path ->
      Logger.debug("Mixtape: compiling #{path}")
      apply(:clj_compiler, :file, [path])
    end)
  end
end

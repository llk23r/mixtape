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

    files =
      all_paths
      |> Enum.flat_map(fn path ->
        path
        |> Path.join("**/*.clje")
        |> Path.wildcard()
      end)
      |> Enum.uniq()

    files
    |> sort_by_deps()
    |> Enum.each(fn path ->
      Logger.debug("Mixtape: compiling #{path}")
      apply(:clj_compiler, :file, [path])
    end)
  end

  # Topological sort: files that depend on other namespaces compile after them.
  defp sort_by_deps(files) do
    # Build namespace → file path map
    ns_map =
      files
      |> Enum.map(fn path -> {namespace_from_path(path), path} end)
      |> Map.new()

    # Build dependency graph: file → list of namespace deps
    graph =
      files
      |> Enum.map(fn path ->
        deps = extract_ns_deps(path, Map.keys(ns_map))
        {path, deps}
      end)
      |> Map.new()

    # Topological sort via Kahn's algorithm
    topo_sort(graph, ns_map)
  end

  # Convert file path to namespace: "clje/mixtape/agent.clje" → "mixtape.agent"
  defp namespace_from_path(path) do
    path
    |> Path.rootname()
    |> String.split("/")
    |> Enum.drop_while(&(&1 != "clje"))
    |> Enum.drop(1)
    |> Enum.join(".")
  end

  # Scan file content for references to known namespaces
  defp extract_ns_deps(path, known_namespaces) do
    content = File.read!(path)
    self_ns = namespace_from_path(path)

    known_namespaces
    |> Enum.filter(fn ns ->
      ns != self_ns and String.contains?(content, ns <> "/")
    end)
  end

  defp topo_sort(graph, ns_map) do
    # in_degree: how many deps each file has (that are in our file set)
    in_degree =
      graph
      |> Enum.map(fn {path, deps} ->
        count = Enum.count(deps, &Map.has_key?(ns_map, &1))
        {path, count}
      end)
      |> Map.new()

    # Start with files that have no deps
    queue =
      in_degree
      |> Enum.filter(fn {_path, deg} -> deg == 0 end)
      |> Enum.map(fn {path, _} -> path end)
      |> Enum.sort()

    do_topo_sort(queue, graph, ns_map, in_degree, [])
  end

  defp do_topo_sort([], _graph, _ns_map, _in_degree, result), do: result

  defp do_topo_sort([current | rest], graph, ns_map, in_degree, result) do
    current_ns = namespace_from_path(current)

    # Find files that depend on current_ns and decrement their in-degree
    {new_queue_additions, new_in_degree} =
      graph
      |> Enum.reduce({[], in_degree}, fn {path, deps}, {additions, deg} ->
        if path != current and current_ns in deps do
          new_deg = Map.update!(deg, path, &(&1 - 1))

          if new_deg[path] == 0 do
            {[path | additions], new_deg}
          else
            {additions, new_deg}
          end
        else
          {additions, deg}
        end
      end)

    next_queue = rest ++ Enum.sort(new_queue_additions)
    do_topo_sort(next_queue, graph, ns_map, new_in_degree, result ++ [current])
  end
end

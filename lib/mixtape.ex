defmodule Mixtape do
  @moduledoc """
  Mixtape — a Mix project that tapes Clojerl and Elixir together on the BEAM.

  ## Usage

  Add Mixtape to your Mix project, configure your clojerl source, and call
  Clojerl functions from Elixir with zero ceremony:

      # In your Application.start/2:
      Mixtape.Runtime.boot!()

      # Then call Clojerl functions:
      Mixtape.call("my-ns.core", "my-function", [arg1, arg2])

  ## Configuration

      config :mixtape,
        clojerl_repo: "https://github.com/llk23r/clojerl.git",
        clojerl_ref: "master",
        clje_paths: ["clje"]
  """

  @doc """
  Call a Clojerl function by namespace and name.

  Clojerl namespace `my-ns.core` becomes BEAM module `:"my-ns.core"`.
  Function `my-fn` becomes `:"my-fn"`.

  Returns the raw result. Use `#erl{}` maps in your Clojerl code
  to return Elixir-compatible data without conversion.

  ## Examples

      Mixtape.call("my-ns.core", "greet", ["world"])
      #=> "Hello, world!"
  """
  defdelegate call(ns, fn_name, args \\ []), to: Mixtape.Bridge

  @doc """
  Evaluate a Clojerl expression string. Returns the result value.

  ## Examples

      Mixtape.eval("(+ 1 2 3)")
      #=> 6
  """
  defdelegate eval(code), to: Mixtape.Bridge
end

defmodule Mix.Tasks.Mixtape.Repl do
  @moduledoc "Start a Clojerl REPL with Mixtape loaded."
  @shortdoc "Mixtape REPL"

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    # Boot Mixtape — compiles all .clje files
    Mix.Task.run("app.start")

    # Launch the REPL from Clojerl — passing :init as a keyword-value pair
    Mixtape.eval("""
    (clojure.main/repl
      :init (fn []
              (require '[mixtape.repl :refer :all])
              (println "")
              (println "  Mixtape REPL ready.")
              (println "  Type (help) for available verbs.")
              (println "")))
    """)
  end
end

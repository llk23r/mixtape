defmodule Mixtape.LLMTest do
  use ExUnit.Case, async: false

  alias Mixtape.{AgentServer, LLM, Memory, Registry}

  # We use plain Elixir anonymous-function handlers so these tests do not
  # require `mix mixtape.setup` (no clojerl bootstrap needed).

  setup do
    on_exit(fn ->
      Registry.list_all()
      |> Enum.each(fn {name, pid} ->
        if Process.alive?(pid) do
          DynamicSupervisor.terminate_child(Mixtape.AgentSupervisor, pid)
        end

        Registry.unregister(name)
      end)

      Memory.forget(:llm_test_parent)
    end)

    :ok
  end

  defp inc_handler do
    fn msg, state ->
      n = msg[:inc] || 0
      Map.update(state, :n, n, &(&1 + n))
    end
  end

  defp spawn_test_agent(name, source \\ "<test>") do
    {:ok, _pid} =
      AgentServer.spawn_agent(inc_handler(), %{n: 0}, name: name, source: source)

    name
  end

  describe "slice/3 :history" do
    test "returns trajectory window with replayed states" do
      a = spawn_test_agent(:slice_history_a)
      for i <- 1..10, do: AgentServer.send_msg(a, %{inc: i})

      result = LLM.slice(a, :history, from: 2, to: 5)

      assert length(result) == 4
      assert Enum.all?(result, &Map.has_key?(&1, :state))
      assert Enum.map(result, & &1.index) == [2, 3, 4, 5]
    end

    test "replay: false returns just messages" do
      a = spawn_test_agent(:slice_history_b)
      for i <- 1..5, do: AgentServer.send_msg(a, %{inc: i})

      result = LLM.slice(a, :history, from: 0, to: 4, replay: false)

      assert length(result) == 5
      assert Enum.all?(result, &(Map.keys(&1) |> Enum.sort() == [:index, :msg]))
    end

    test ":where predicate filters messages" do
      a = spawn_test_agent(:slice_history_c)
      for i <- 1..6, do: AgentServer.send_msg(a, %{inc: i})

      result = LLM.slice(a, :history, where: fn m -> m[:inc] > 3 end, replay: false)

      assert length(result) == 3
      assert Enum.map(result, & &1.msg[:inc]) == [4, 5, 6]
    end

    test "out-of-range returns empty list" do
      a = spawn_test_agent(:slice_history_d)
      for i <- 1..3, do: AgentServer.send_msg(a, %{inc: i})

      assert LLM.slice(a, :history, from: 100, to: 200) == []
      assert LLM.slice(a, :history, from: 5, to: 2) == []
    end

    test "empty history returns empty list" do
      a = spawn_test_agent(:slice_history_e)
      assert LLM.slice(a, :history) == []
    end
  end

  describe "slice/3 :crashes" do
    test "returns crashes filtered by handler version" do
      crashing = fn _msg, _state -> raise "boom" end

      {:ok, _} =
        AgentServer.spawn_agent(crashing, %{}, name: :slice_crash_a, source: "<test>")

      AgentServer.send_msg(:slice_crash_a, %{x: 1})
      AgentServer.send_msg(:slice_crash_a, %{x: 2})

      all = LLM.slice(:slice_crash_a, :crashes)
      assert length(all) == 2

      v1 = LLM.slice(:slice_crash_a, :crashes, version: 1)
      assert length(v1) == 2

      v99 = LLM.slice(:slice_crash_a, :crashes, version: 99)
      assert v99 == []
    end

    test ":matching predicate filters crashes" do
      crashing = fn msg, _state -> raise "boom-#{msg[:tag]}" end

      {:ok, _} =
        AgentServer.spawn_agent(crashing, %{}, name: :slice_crash_b, source: "<test>")

      AgentServer.send_msg(:slice_crash_b, %{tag: :alpha})
      AgentServer.send_msg(:slice_crash_b, %{tag: :beta})

      result =
        LLM.slice(:slice_crash_b, :crashes, matching: fn c -> c.msg[:tag] == :alpha end)

      assert length(result) == 1
    end
  end

  describe "slice/3 :state" do
    test "returns Introspect description for the given path" do
      a = spawn_test_agent(:slice_state_a)
      AgentServer.send_msg(a, %{inc: 7})

      result = LLM.slice(a, :state, path: [:n])
      assert result.type == :integer
      assert result.value == 7
    end

    test "no :path returns the whole state description" do
      a = spawn_test_agent(:slice_state_b)
      AgentServer.send_msg(a, %{inc: 3})

      result = LLM.slice(a, :state)
      assert result.type == :map
      assert result.count >= 1
    end
  end

  describe "slice/3 :source" do
    test "returns the source string for the current handler version" do
      spawn_test_agent(:slice_source_a, "(fn [m s] s)")
      assert LLM.slice(:slice_source_a, :source) == "(fn [m s] s)"
      assert LLM.slice(:slice_source_a, :source, version: 1) == "(fn [m s] s)"
      assert LLM.slice(:slice_source_a, :source, version: 99) == nil
    end
  end

  describe "slice/3 :schema" do
    test "returns observed message and state keys" do
      a = spawn_test_agent(:slice_schema_a)
      AgentServer.send_msg(a, %{inc: 1})
      AgentServer.send_msg(a, %{inc: 2, tag: :extra})

      schema = LLM.slice(a, :schema)
      assert :inc in schema.msg_keys
      assert :tag in schema.msg_keys
      assert :n in schema.state_keys
    end
  end

  describe "slice/3 :learnings" do
    test "filters learnings by substring" do
      Memory.forget(:llm_test_parent)
      Memory.learn(:llm_test_parent, "nil values cause crashes")
      Memory.learn(:llm_test_parent, "negative inc is fine")

      assert LLM.slice(:llm_test_parent, :learnings) |> length() == 2

      filtered = LLM.slice(:llm_test_parent, :learnings, matching: "nil")
      assert filtered == ["nil values cause crashes"]

      filtered_re = LLM.slice(:llm_test_parent, :learnings, matching: ~r/inc/)
      assert filtered_re == ["negative inc is fine"]
    end
  end

  describe "fanout/4" do
    test "runs successful shards in parallel and reduces results" do
      handler = fn _msg, state -> Map.update(state, :n, 1, &(&1 + 1)) end

      out =
        LLM.fanout(nil, [%{n: 0}, %{n: 10}, %{n: 100}], handler,
          msg: :go,
          reduce: fn results -> Enum.map(results, & &1.value.n) end
        )

      assert out.survivors == 3
      assert Enum.sort(out.reduced) == [1, 11, 101]
      assert Registry.list_all() == []
    end

    test "captures crashes as data and records them as attempts" do
      crashing = fn _msg, _state -> raise "kaboom" end

      out = LLM.fanout(:llm_test_parent, [%{}, %{}, %{}], crashing, msg: :go)

      assert out.survivors == 0
      assert Enum.all?(out.results, &(&1.status == :crashed))

      attempts = Memory.attempts(:llm_test_parent)
      assert length(attempts) == 3
      assert Enum.all?(attempts, &(&1.status == :crashed))
    end

    test "honors :budget_us and marks late children as :timeout" do
      slow = fn _msg, state ->
        Process.sleep(200)
        state
      end

      out = LLM.fanout(nil, [%{}, %{}], slow, msg: :go, budget_us: 50_000)

      assert Enum.all?(out.results, &(&1.status == :timeout))
      assert out.survivors == 0
    end

    test "cleanup: :never keeps children alive for inspection" do
      handler = fn _msg, state -> state end

      out =
        LLM.fanout(nil, [%{tag: :a}, %{tag: :b}], handler,
          msg: :go,
          cleanup: :never,
          name_prefix: "kept"
        )

      assert out.survivors == 2

      registered = Registry.list_all() |> Enum.map(fn {name, _} -> name end)
      assert :kept_0 in registered
      assert :kept_1 in registered

      # Manually clean up since we asked for :never
      for {_name, pid} <- Registry.list_all() do
        DynamicSupervisor.terminate_child(Mixtape.AgentSupervisor, pid)
      end
    end
  end
end

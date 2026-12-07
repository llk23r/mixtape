# A small system to look at:  mix run examples/shop.exs <root> [serve]
#
#   door -> /shop/orders -> /shop/totals -> out/totals.log
#
# /shop/totals starts with a program that walks its whole history on every step.
# With "serve" the system keeps running so you can poke it with bin/mx.

[root | rest] = System.argv()
File.rm_rf!(root)
{:ok, _} = Mixtape.boot(root)

{:ok, check} =
  Mixtape.gen(~S'''
  def step(state, %{"sku" => sku, "qty" => qty}, _ctx) when is_integer(qty) and qty > 0, do: {state, [{"ok", %{"sku" => sku, "qty" => qty}}]}
  def step(_state, body, _ctx), do: raise("not an order: #{inspect(body)}")
  ''')

{:ok, slow} =
  Mixtape.gen(~S'''
  def init, do: %{"seen" => []}

  def step(state, body, _ctx) do
    seen = [body | state["seen"]]
    total = seen |> Enum.filter(&(&1["sku"] == body["sku"])) |> Enum.map(& &1["qty"]) |> Enum.sum()
    {%{"seen" => seen}, [{"totals", %{"sku" => body["sku"], "total" => total}}]}
  end
  ''')

:ok = Mixtape.spawn("/shop/orders", check)
:ok = Mixtape.spawn("/shop/totals", slow, %{"time_ms" => 200})
:ok = Mixtape.inlet("/shop/orders", "in", 4096)
:ok = Mixtape.wire("/shop/orders", "ok", "/shop/totals", "orders")
{:ok, _} = Mixtape.tap("/shop/totals", "totals")

n = 3_000
t0 = System.monotonic_time(:millisecond)

for i <- 1..n do
  body = if rem(i, 1000) == 0, do: %{"sku" => "sku-#{rem(i, 7)}", "qty" => "three"}, else: %{"sku" => "sku-#{rem(i, 7)}", "qty" => rem(i, 5) + 1}
  {:ok, _} = Mixtape.send("/shop/orders", "in", body)
end

wait = fn wait, cell, target -> if Mixtape.n(cell) < target, do: (Process.sleep(5); wait.(wait, cell, target)) end
wait.(wait, "/shop/totals", n - 3)
IO.puts("#{n} orders through two Cells in #{System.monotonic_time(:millisecond) - t0} ms")
Mixtape.sync()
Mixtape.Tools.print_top(root)

if rest == ["serve"] do
  IO.puts("serving. MX_ROOT=#{root} bin/mx ls")
  Process.sleep(:infinity)
else
  Mixtape.halt()
end

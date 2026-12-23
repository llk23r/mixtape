# A bank: every account's balance, and money moved between two of them.
# One Cell holds all the accounts, so a line is one step: wholly done or not at all.
#
#   open   {"from": 1, "to": 100000, "balance": 1000000}   accounts, with what they start with
#   move   [1, 2, 50,  7, 9, 10, ...]                      50 cents from 1 to 2, then 10 from 7 to 9, ...
#   done   [0, 1, ...]                                     for each: 0 moved | 1 not enough money | 2 cannot be
def init, do: %{}

def step(accounts, %{"from" => from, "to" => to, "balance" => balance}, _ctx) do
  {Enum.reduce(from..to//1, accounts, &Map.put_new(&2, &1, balance)), []}
end

def step(accounts, moves, _ctx) when is_list(moves) do
  {accounts, codes} = move(moves, accounts, [])
  {accounts, [{"done", codes}]}
end

defp move([s, d, a | rest], accounts, codes) when is_integer(a) and a > 0 and s != d do
  case accounts do
    %{^s => have, ^d => has} when have >= a -> move(rest, %{accounts | s => have - a, d => has + a}, [0 | codes])
    %{^s => _, ^d => _} -> move(rest, accounts, [1 | codes])
    _ -> move(rest, accounts, [2 | codes])
  end
end

defp move([_, _, _ | rest], accounts, codes), do: move(rest, accounts, [2 | codes])
defp move([], accounts, codes), do: {accounts, Enum.reverse(codes)}

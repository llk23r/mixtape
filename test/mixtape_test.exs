defmodule MixtapeTest do
  use ExUnit.Case
  doctest Mixtape

  test "greets the world" do
    assert Mixtape.hello() == :world
  end
end

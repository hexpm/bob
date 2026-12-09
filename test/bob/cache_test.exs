defmodule Bob.CacheTest do
  use ExUnit.Case, async: false

  setup do
    Bob.Cache.clear()
    :ok
  end

  test "delete/1 drops a cached value so the next fetch refetches it" do
    assert Bob.Cache.fetch(:key, 60, fn -> :first end) == :first
    assert Bob.Cache.fetch(:other, 60, fn -> :other end) == :other

    assert Bob.Cache.delete(:key) == :ok

    assert Bob.Cache.fetch(:key, 60, fn -> :second end) == :second
    assert Bob.Cache.fetch(:other, 60, fn -> :refetched end) == :other
  end
end

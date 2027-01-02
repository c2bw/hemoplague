defmodule Hemoplague.NestedTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Nested

  defp numbers(items), do: Enum.map(items, &Nested.number/1)

  test "results contain resources" do
    assert numbers(Nested.items(5)) == [0, 1, 2, 3, 4]
    assert Nested.items(0) == []

    assert {a, "rest", b} = Nested.split(7)
    assert numbers([a, b]) == [7, 6]
    assert {_, "rest", nil} = Nested.split(0)

    assert %{name: "x", item: item} = Nested.named("x", 3)
    assert Nested.number(item) == 3

    assert Nested.slot(0) == :empty
    assert {:full, one} = Nested.slot(1)
    assert {:pair, "two", two} = Nested.slot(2)
    assert {:labelled, %{label: "more", item: nine}} = Nested.slot(9)
    assert numbers([one, two, nine]) == [1, 2, 9]

    assert {:ok, items} = Nested.try_items(true)
    assert numbers(items) == [0, 1]
    assert Nested.try_items(false) == {:error, :refused}
  end

  test "a result that cannot be converted after a resource raises" do
    assert {_, 0.5} = Nested.with_ratio(1.0, 2.0)
    assert_raise ArithmeticError, fn -> Nested.with_ratio(0.0, 0.0) end
  end

  test "arguments contain resources, which stay usable" do
    items = Nested.items(10)
    for _ <- 1..3, do: assert(Nested.sum(items) == 45)
    for item <- items, do: Nested.bump(item)
    assert Nested.sum(items) == 55
    assert Nested.sum([]) == 0

    assert Nested.maybe(nil) == 0
    assert Nested.maybe(hd(items)) == 1

    deep = [{"a", nil}, {"b", %{name: "n", item: hd(items)}}, {"c", Nested.named("m", 5)}]
    # A struct in a result is the same map as one in an argument.
    assert Nested.sum_deep(deep) == 6
    assert Nested.sum_deep(deep) == 6

    slots = Enum.map([3, 0, 2, 1], &Nested.slot/1)
    for _ <- 1..2, do: assert(Nested.sum_slots(slots) == 3 + 4 + 2 + 1)
  end

  test "each value goes back to its own reference" do
    items = Enum.shuffle(Nested.items(200))
    before = numbers(items)
    Nested.sum(items)
    assert numbers(items) == before
  end

  test "`mut` beside nested resources" do
    target = Nested.item(1)
    assert Nested.add_to(target, Nested.items(4)) == 7
    assert Nested.number(target) == 7
  end

  test "`move` consumes all of them" do
    items = Nested.items(3)
    assert Nested.eat(items) == [0, 1, 2]

    for item <- items do
      assert_raise ArgumentError, ~r/given a resource that is gone/, fn -> Nested.number(item) end
    end

    assert numbers(Nested.reverse(Nested.items(3))) == [2, 1, 0]
  end

  test "a refused argument leaves all resources alone" do
    [a, b] = items = Nested.items(2)

    for bad <- [[a, :x], [a | b], :x, [make_ref()]] do
      assert_raise ArgumentError, ~r/argument 1 of .*eat\/1 (at \[\d\] )?must be/, fn ->
        Nested.eat(bad)
      end
    end

    assert_raise ArgumentError, ~r/argument 2/, fn -> Nested.at(items, -1) end
    assert_raise ArgumentError, ~r/the same resource twice/, fn -> Nested.eat([a, b, a]) end
    assert_raise ArgumentError, ~r/the same resource twice/, fn -> Nested.add_to(a, items) end
    assert numbers(items) == [0, 1]

    gone = Nested.item(1)
    Nested.eat([gone])

    assert_raise ArgumentError, ~r/given a resource that is gone/, fn ->
      Nested.eat([a, gone, b])
    end

    assert numbers(items) == [0, 1]
  end

  test "a trap loses all of them" do
    items = Nested.items(6)
    assert_raise Hemoplague.TrapError, fn -> Nested.at(items, 6) end

    for item <- items do
      assert_raise ArgumentError, ~r/given a resource that is gone/, fn -> Nested.number(item) end
    end
  end

  test "calls with overlapping lists from many processes" do
    items = Nested.items(20)

    1..40
    |> Task.async_stream(fn _ ->
      for _ <- 1..50 do
        Nested.sum(Enum.take_random(items, 7))
        Nested.bump(Enum.random(items))
      end
    end)
    |> Stream.run()

    assert Nested.sum(items) == 190 + 2000
  end

  test "fields may have the names of generated variables" do
    versions = Nested.versions(1)
    assert versions.v0 == 2
    # Twice, as the first call must give the resources back to the right fields.
    for _ <- 1..2, do: assert(Nested.sum_versions(versions) == 1 + 20 + 300)
    assert {Nested.number(versions.v1), Nested.number(versions.v2)} == {1, 3}
  end

  test "a type that contains itself beside a resource" do
    nest = fn levels -> Enum.reduce(2..levels//1, {:leaf, 2}, fn _, t -> {:node, [t]} end) end
    held = %{tree: nest.(64), item: Nested.item(1)}
    # A new thread has not counted levels before.
    assert Hemoplague.Job.await(Nested.weigh_in_thread(held)) == 3
    for _ <- 1..2, do: assert(Nested.weigh(held) == 3)

    assert_raise ArgumentError, ~r/argument 1 of .* has too many levels/, fn ->
      Nested.weigh(%{held | tree: nest.(65)})
    end

    assert Nested.weigh(held) == 3
  end

  test "a call refused for its levels leaves the resource alone, at every depth" do
    empty = Map.new(1..36, &{:"f#{&1}", nil}) |> Map.put(:next, nil)
    item = Nested.item(7)

    for call <- [&Nested.large/1, &Nested.large_dirty/1] do
      for levels <- 1..66 do
        large = Enum.reduce(2..levels//1, empty, fn _, inner -> %{empty | next: inner} end)

        try do
          assert call.(%{item: item, large: large}) == 7
        rescue
          error in ArgumentError -> assert error.message =~ "too many levels"
        end

        assert {levels, Nested.number(item)} == {levels, 7}
      end
    end
  end
end

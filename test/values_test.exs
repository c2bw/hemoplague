defmodule Hemoplague.ValuesTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Job
  alias Hemoplague.Test.Values

  defp nested(levels), do: Enum.reduce(1..levels//1, nil, fn _, inner -> [inner] end)

  test "terms of every kind go through Blood unchanged" do
    kinds = [
      {nil, "nil"},
      {true, "bool"},
      {:"ünïcode atom", "atom"},
      {-(2 ** 63), "int"},
      {2 ** 63, "big"},
      {-(2 ** 300), "big"},
      {1.5, "float"},
      {"tëxt", "text"},
      {"", "text"},
      {<<0, 255>>, "bytes"},
      {[], "list"},
      {[1, [2], "x"], "list"},
      {{}, "tuple"},
      {{:a, nil, {1}}, "tuple"},
      {%{}, "map"},
      {%{"a" => [1, %{b: 2}], 1 => 2.5, {1, 2} => nil}, "map"},
      {Map.new(1..100, &{&1, &1}), "map"},
      {~D[2026-12-24], "map"},
      {self(), "pid"},
      {make_ref(), "other"},
      {&String.length/1, "other"},
      {hd(Port.list()), "other"},
      {[1 | 2], "other"},
      {<<1::3>>, "other"}
    ]

    for {term, kind} <- kinds do
      assert Values.kind(term) == kind
      assert Values.same(term) === term
      assert Values.same([term, %{x: {term}}]) === [term, %{x: {term}}]
    end
  end

  test "Blood looks inside" do
    assert Values.sum(%{"a" => 1, "b" => [2, {3, "x"}], "c" => %{d: 4}}) == 10
    assert Values.at(%{"name" => "Ada"}, "name") == "Ada"
    assert Values.at(%{name: [1]}, "name") == [1]
    assert Values.at(%{name: 1}, "age") == nil
    assert Values.at([1], "age") == nil
  end

  test "in resources, messages and jobs" do
    term = %{"list" => Enum.to_list(1..100), pid: self()}
    doc = Values.doc(term)
    assert Values.doc_value(doc) == term
    assert Values.doc_value(doc) == term
    assert Values.tell(self(), term)
    assert_receive {:changed, ^term}
    assert Job.await(Values.same_in_thread(term)) == term
  end

  test "of equal keys the last one counts" do
    assert Values.twice() == %{1 => "last"}
  end

  test "Blood cannot make new atoms" do
    assert Values.atom("ok") == :ok

    for name <- [
          "an atom nobody has made, #{System.unique_integer()}",
          String.duplicate("x", 300)
        ] do
      assert_raise ArgumentError, ~r/returned an atom that does not exist yet/, fn ->
        Values.atom(name)
      end
    end
  end

  test "a float that is no term raises" do
    assert_raise ArithmeticError, fn -> Values.ratio(0.0, 0.0) end
  end

  test "the depth is limited, on every kind of thread" do
    calls = [&Values.same/1, &Values.same_dirty/1, &Job.await(Values.same_in_thread(&1))]

    for same <- calls do
      assert same.(nested(64)) == nested(64)
    end

    for same <- Enum.take(calls, 2), levels <- [65, 100_000] do
      assert_raise ArgumentError, ~r/must be a term with at most 64 levels/, fn ->
        same.(nested(levels))
      end
    end

    assert Values.nest(64) == nested(64)

    assert_raise ArgumentError, ~r/returned a value with more than 64 levels/, fn ->
      Values.nest(65)
    end
  end
end

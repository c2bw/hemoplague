defmodule Hemoplague.ArgumentErrorsTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Job
  alias Hemoplague.Test.{Nested, Person, Terms, Views, Vm}

  defp message(call), do: Exception.message(assert_raise(ArgumentError, call))

  # What follows the name of the function.
  defp problem(call) do
    [_, problem] = Regex.run(~r"\Aargument 1 of [\w.]+/1 (.*)\z"s, message(call))
    problem
  end

  @string "must be a string of valid UTF-8"

  test "name the element of a list" do
    assert problem(fn -> Terms.nested([["a"], ["b", 1]]) end) == "at [1][1] #{@string}"
    assert problem(fn -> Terms.nested([["a"], "b"]) end) =~ ~r"\Aat \[1\] must be a list, each"

    assert problem(fn -> Terms.small_ints([1, 2, 300]) end) =~
             "at [2] must be an integer from -128"

    assert problem(fn -> Terms.percents([1, 101]) end) =~
             ~r"\Aat \[1\] must be .* with self <= 100"

    assert problem(fn -> Views.total(["a", nil]) end) == "at [1] must be a binary"
  end

  test "name the field of a struct or map" do
    person = %Person{name: "a", age: 1, tags: ["x"], home: %{x: 1.0, y: 2.0}}
    assert problem(fn -> Terms.person(%{person | name: nil}) end) == "at .name #{@string}"

    assert problem(fn -> Terms.person(%{person | tags: ["x", :y]}) end) ==
             "at .tags[1] #{@string}"

    assert problem(fn -> Terms.person(%{person | home: %{x: 1, y: 2.0}}) end) ==
             "at .home.x must be a float (f64)"

    assert problem(fn -> Terms.person(%{person | home: %{x: 1.0}}) end) ==
             "at .home must be nil or a map with exactly the keys :x, :y (geo.Point)"
  end

  test "name the element of a tuple, also of one that stands for a variant" do
    assert problem(fn -> Terms.tuple({1, {"a", nil}, "b"}) end) ==
             "at .elem(1).elem(1) must be a boolean"

    assert problem(fn -> Terms.shape({:circle, %{x: 0.0, y: 0}, 1.0}) end) ==
             "at .elem(1).y must be a float (f64)"

    assert problem(fn -> Terms.shape({:polygon, %{points: [nil], closed: true}}) end) =~
             ~r"\Aat \.elem\(1\)\.points\[0\] must be a map with exactly the keys :x, :y"
  end

  test "name the key of a map" do
    assert problem(fn -> Terms.map(%{"a" => [1], "b" => [1, -1]}) end) =~
             ~s(at ["b"][1] must be an integer from 0)

    assert problem(fn -> Terms.map(%{:c => []}) end) == "at .key(c) #{@string}"
    assert problem(fn -> Terms.map(%{<<0, 255>> => []}) end) == "at .key(...) #{@string}"

    assert problem(fn -> Terms.map(%{String.duplicate("k", 9_999) => nil}) end) =~
             "at [...] must be"
  end

  test "describe the whole argument if all of it is wrong" do
    assert problem(fn -> Terms.nested(nil) end) ==
             "must be a list, each element a list, each element a string of valid UTF-8"

    assert problem(fn -> Terms.shape(:square) end) =~ ~r"\Amust be one of :empty"
  end

  test "do not show where a variant without a tag was tried" do
    assert problem(fn -> Vm.same_scalar([1, "x"]) end) =~ ~r"\Amust be one of an integer"
    assert Vm.same_scalar("x") == "x"
  end

  test "name the place of a resource, and of what is beside one" do
    [item] = Nested.items(1)

    assert problem(fn -> Nested.sum([item, make_ref()]) end) ==
             "at [1] must be a reference to a nested.Item"

    assert problem(fn -> Nested.sum_deep([{"a", %{name: 1, item: item}}]) end) ==
             "at [0].elem(1).name #{@string}"

    assert problem(fn -> Nested.sum_deep([{"a", nil}, {"b", %{name: "c", item: nil}}]) end) ==
             "at [1].elem(1).item must be a reference to a nested.Item"

    assert Nested.sum([item]) == 0
  end

  test "stay short for a deep place" do
    deep = for _ <- 1..3, do: ["a"]
    assert byte_size(message(fn -> Terms.nested(deep ++ [[nil]]) end)) < 200
  end

  test "belong to one call" do
    message(fn -> Terms.nested([[1]]) end)
    assert problem(fn -> Terms.string(1) end) == @string
    assert problem(fn -> Terms.nested(1) end) =~ ~r"\Amust be a list"
    task = Task.async(fn -> problem(fn -> Terms.nested([["a", 2]]) end) end)
    assert Task.await(task) == "at [0][1] #{@string}"
  end

  test "reach the caller of a job" do
    assert problem(fn -> [1] |> Views.total_in_thread() |> Job.await() end) ==
             "at [0] must be a binary"
  end
end

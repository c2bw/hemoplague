defmodule Hemoplague.OddTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError
  alias Hemoplague.Test.Odd

  test "types may have the names of common ones" do
    assert Odd.swap(%{x: 1, y: 2}) == %{x: 2, y: 1}
    assert Odd.flip(:some) == {:other, 1}
    assert Odd.flip({:other, 5}) == :some
    assert Odd.count(%{"a" => 1}) == 1
  end

  test "such a type does not hide that readers can change a resource" do
    world = Odd.world()
    assert Odd.hit(world, 0) == 1
    assert_raise Hemoplague.TrapError, fn -> Odd.hit(world, 5) end
    assert_raise ArgumentError, ~r/is gone/, fn -> Odd.hit(world, 0) end
  end

  test "names may be keywords of Blood" do
    words = %{match: 1, fn: "a", if: nil}
    assert Odd.words(words) == words
    for kind <- [:plain, {:named, %{match: 1, let: "b"}}], do: assert(Odd.kind(kind) == kind)
    assert Odd.match(1) == 2
    assert apply(Odd, :while, ["a"]) == "a"
  end

  test "default values may contain commas and raw strings" do
    assert Odd.generic_default(%{"a" => 1}, 2) == 3
    assert Odd.raw_default("abc", 2) == 5
  end

  test "a function that cannot be called does not take the others with it" do
    refute function_exported?(Odd, :greet, 1)

    error = compile_error("source: \"test/native/odd.blood\"", "native :greet")
    assert error.description =~ "uses `odd.Name`, a refinement of a type that is not a number"
  end

  test "an integer that is too large for Erlang raises" do
    assert Odd.power(100) == Integer.pow(2, 100)
    message = ~r/power\/1 returned an integer that is too large for Erlang/
    assert_raise ArithmeticError, message, fn -> Odd.power(5_000_000) end
    assert_raise ArithmeticError, message, fn -> Odd.maybe_power(5_000_000) end
  end

  test "the place of a wrong value says if it is cut" do
    [a, b, c, d] = for letter <- ~w(a b c d), do: String.duplicate(letter, 36)

    error =
      assert_raise ArgumentError, fn -> Odd.by_name(%{a => %{b => %{c => %{d => [-1]}}}}) end

    assert [_, place] = Regex.run(~r/ at (.*) must be an integer/, error.message)
    assert String.starts_with?(place, ~s(["#{a}"]["#{b}"]))
    assert String.ends_with?(place, "...")
  end

  test "long keys are left out, and cost nothing" do
    long = String.to_atom(String.duplicate("k", 100))

    for key <- [long, Integer.pow(2, 400_000), -Integer.pow(2, 70)] do
      {time, error} =
        :timer.tc(fn -> assert_raise ArgumentError, fn -> Odd.by_name(%{key => %{}}) end end)

      assert error.message =~ "at .key(...) must be a string"
      assert time < 200_000
    end

    for {key, text} <- [
          {:short, "short"},
          {-5, "-5"},
          {Integer.pow(2, 63), "9223372036854775808"}
        ] do
      assert_raise ArgumentError, ~r/at \.key\(#{text}\)/, fn -> Odd.by_name(%{key => %{}}) end
    end
  end

  test "a function of the module does not get replaced by one that was found" do
    error =
      compile_error("source: \"test/native/store.blood\", discover: true", """
      def total(x) when is_binary(x), do: x
      """)

    assert error.description =~ "defines total/1, and so does store.total"
    assert error.description =~ "native :other_name, function: \"total\""
  end
end

defmodule Hemoplague.CallsTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.{Bytes, Calc}
  alias Hemoplague.TrapError

  test "calls Blood" do
    assert Calc.add(20, 22) == 42
    assert Calc.answer() == 42
    assert Calc.add(1, 2, 3) == 6
    assert Calc.even?(4)
    refute Calc.even?(-3)
    assert Calc.heap_dirty(100, 1) == 4950
  end

  test "a typespec of the module's own takes the place of the generated one" do
    {:ok, specs} = Code.Typespec.fetch_specs(Hemoplague.Test.Strings)

    for {name, text} <- [yes: "yes(true) :: true", size: "size(String.t()) :: non_neg_integer()"] do
      assert {_, [spec]} = List.keyfind(specs, {name, 1}, 0)
      assert Macro.to_string(Code.Typespec.spec_to_quoted(name, spec)) == text
    end
  end

  test "natives have typespecs and work as captures" do
    {:ok, specs} = Code.Typespec.fetch_specs(Hemoplague.Test.Calc)
    assert {{:even?, 1}, _} = List.keyfind(specs, {:even?, 1}, 0)
    assert Enum.map([1, 2], &Calc.add(&1, 1)) == [2, 3]
  end

  test "traps name the kind, the function and the place" do
    error = assert_raise TrapError, fn -> Calc.divide(1, 0) end
    assert %{kind: :division_by_zero, code: 2, function: "Hemoplague.Test.Calc.divide/2"} = error

    assert Exception.message(error) =~
             ~r"Calc.divide/2 trapped: division_by_zero in native:calc.divide at test/native/calc/calc.blood:\d+"

    assert %{kind: :integer_overflow} = trap(fn -> Calc.add(9_223_372_036_854_775_807, 1) end)

    assert %{kind: :integer_overflow} =
             trap(fn -> Calc.divide(-9_223_372_036_854_775_808, -1) end)

    assert %{kind: :bounds_check} = trap(fn -> Bytes.at("abc", 3) end)
    assert %{kind: :assertion_failed} = trap(fn -> Calc.checked(5) end)
  end

  test "an allocation that cannot succeed is a trap" do
    assert %{kind: :arena_out_of_memory} = trap(fn -> Calc.reserve(0x0FFFFFFFFFFFFFFF) end)
    assert Calc.reserve(10) == 1
  end

  test "a trap does not leak into the next call or into another library" do
    trap(fn -> Calc.divide(1, 0) end)
    assert Bytes.length("abc") == 3
    trap(fn -> Calc.divide(1, 0) end)
    assert Calc.divide(6, 3) == 2
  end

  test "a trap message that was cut inside a character is still valid text" do
    error = %TrapError{
      function: "M.f/0",
      kind: :unknown,
      code: 99,
      detail: "trap: caf" <> <<0xC3>>
    }

    assert Exception.message(error) == "M.f/0 trapped: caf\uFFFD"
  end

  test "many processes at once, with traps in between" do
    1..200
    |> Task.async_stream(
      fn i ->
        for j <- 1..500 do
          ^i = Calc.add(i - j, j)
          4950 = Calc.heap(100, 1)
          if rem(j, 25) == 0, do: %{kind: :division_by_zero} = trap(fn -> Calc.heap(100, 0) end)
          if rem(j, 25) == 1, do: 4950 = Calc.heap_dirty(100, 1)
        end

        :ok
      end,
      max_concurrency: 200,
      timeout: :infinity
    )
    |> Enum.each(&assert(&1 == {:ok, :ok}))
  end

  defp trap(function), do: assert_raise(TrapError, function)
end

defmodule Hemoplague.NumbersTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Job
  alias Hemoplague.Test.Numbers

  @integers for sign <- [:i, :u],
                bits <- [8, 16, 32, 64],
                {sign, bits} != {:u, 8},
                do: {sign, bits}

  defp range({:i, bits}), do: {-Integer.pow(2, bits - 1), Integer.pow(2, bits - 1) - 1}
  defp range({:u, bits}), do: {0, Integer.pow(2, bits) - 1}

  defp call(prefix, type, arguments),
    do: apply(Numbers, String.to_existing_atom("#{prefix}_#{type}"), arguments)

  test "lists of every type of integer arrive whole" do
    for {sign, bits} = type <- @integers do
      {least, most} = range(type)
      name = "#{sign}#{bits}"
      xs = [1, least, most, 0, 7]
      assert call(:rest, name, [xs]) == tl(xs)
      assert for(i <- 0..4, do: call(:at, name, [xs, i])) == xs
      assert call(:rest, name, [[]]) == []

      for wrong <- [least - 1, most + 1, 1.0, nil] do
        message = ~r/argument 1 of .* at \[2\] must be an integer from #{least} to #{most}/
        assert_raise ArgumentError, message, fn -> call(:rest, name, [[1, 2, wrong, :x]]) end
      end
    end
  end

  test "lists of floats arrive whole" do
    xs = [0.5, -1.0e30, 3.0]
    assert Numbers.rest_f64(xs) == tl(xs)
    assert Numbers.at_f32(xs, 0) == 0.5
    assert [rounded, 3.0] = Numbers.rest_f32(xs)
    assert_in_delta rounded / 1.0e30, -1.0, 1.0e-6

    assert_raise ArgumentError, ~r/at \[0\] must be a float \(f64\)/, fn ->
      Numbers.rest_f64([1])
    end

    assert_raise ArgumentError, ~r/at \[1\] must be a float/, fn ->
      Numbers.rest_f32([1.0, 1.0e300])
    end
  end

  test "other terms are refused" do
    for wrong <- [:a, nil, "ab", %{}, [1 | 2]] do
      message = ~r/argument 1 of .* must be a list, each element an integer/
      assert_raise ArgumentError, message, fn -> Numbers.at_i64(wrong, 0) end
    end

    assert_raise ArgumentError, ~r/argument 2 of .* at \[0\]/, fn -> Numbers.dot([1.0], [nil]) end
  end

  test "work on every scheduler, and next to other arguments" do
    {a, b} = {Enum.map(1..10_000, &(&1 * 1.0)), List.duplicate(2.0, 10_000)}
    assert Numbers.dot(a, b) == 100_010_000.0
    assert Numbers.dot_dirty(a, b) == 100_010_000.0
    assert Job.await(Numbers.dot_in_thread(a, b)) == 100_010_000.0
    assert Numbers.dot([], []) == 0.0
    assert Numbers.mixed("a", [1, 2], "abc", [1]) == {"a", 6}
    assert_raise ArgumentError, ~r/argument 4/, fn -> Numbers.mixed("a", [1], "abc", [nil]) end
  end

  test "work with a resource that several processes use" do
    sum = Numbers.sum()

    1..32
    |> Task.async_stream(fn _ -> for _ <- 1..50, do: Numbers.add(sum, [1.0, 2.0]) end)
    |> Stream.run()

    assert Numbers.add(sum, []) == 4800.0
  end
end

defmodule Hemoplague.NumbersMemoryTest do
  # Alone, as it measures the memory of everything.
  use ExUnit.Case, async: false

  alias Hemoplague.Test.Numbers

  test "a trap does not leak the list" do
    xs = Enum.map(1..100_000, &(&1 * 1.0))
    trap = fn -> assert_raise Hemoplague.TrapError, fn -> Numbers.at_f64(xs, 100_000) end end
    for _ <- 1..20, do: trap.()
    before = memory()
    for _ <- 1..400, do: trap.()
    # All of the lists would take 320 MB.
    assert memory() - before < 150_000_000
  end

  # Of the whole operating system process, as Blood's memory is not the VM's.
  defp memory do
    case File.read("/proc/self/statm") do
      {:ok, pages} -> (pages |> String.split() |> Enum.at(1) |> String.to_integer()) * 4096
      {:error, _} -> memory_from_ps()
    end
  end

  defp memory_from_ps do
    {kilobytes, 0} = System.cmd("ps", ["-o", "rss=", "-p", System.pid()])
    (kilobytes |> String.trim() |> String.to_integer()) * 1024
  end
end

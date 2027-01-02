defmodule Hemoplague.ReadableTest do
  use ExUnit.Case, async: true

  alias Hemoplague.{Job, TrapError}
  alias Hemoplague.Test.Readable

  @only_read ~r/was given a resource that can only be read now: an earlier call trapped while reading it/
  @gone ~r/given a resource that is gone/

  defp trapped(size \\ 3) do
    index = Readable.index(size)
    assert_raise TrapError, fn -> Readable.at(index, size) end
    index
  end

  test "a resource can still be read after a trap in a call that read it" do
    for at <- [&Readable.at/2, &Readable.at_dirty/2, &Job.await(Readable.at_in_thread(&1, &2))] do
      index = Readable.index(3)
      for _ <- 1..3, do: assert_raise(TrapError, fn -> at.(index, 3) end)
      assert Readable.size(index) == 3
      assert at.(index, 2) == 2
    end
  end

  test "calls that change or consume it are refused, and leave it readable" do
    index = trapped()

    for call <- [&Readable.add(&1, 1), &Readable.finish/1, &Readable.sizes([&1])] do
      assert_raise ArgumentError, @only_read, fn -> call.(index) end
      assert Readable.size(index) == 3
    end

    # Other resources of a refused call stay as they are.
    fresh = Readable.index(1)
    assert_raise ArgumentError, @only_read, fn -> Readable.sizes([fresh, index]) end
    assert Readable.add(fresh, 1) == 2
  end

  test "all resources that the call read stay readable" do
    {a, b} = {Readable.index(1), Readable.index(2)}
    assert_raise TrapError, fn -> Readable.at_or_first(a, b, 5) end
    assert_raise TrapError, fn -> Readable.at_or_first(a, a, 5) end
    assert {Readable.size(a), Readable.size(b)} == {1, 2}
  end

  test "a trap in a call that changes a resource loses it, also if it was only readable before" do
    index = Readable.index(1)
    assert_raise TrapError, fn -> Readable.add_then_trap(index, 9) end
    assert_raise ArgumentError, @gone, fn -> Readable.size(index) end
  end

  test "what a call with `mut` reads is lost with the rest" do
    {to, from} = {Readable.index(1), Readable.index(1)}
    assert_raise TrapError, fn -> Readable.copy_to(to, from, 9) end

    for index <- [to, from],
        do: assert_raise(ArgumentError, @gone, fn -> Readable.size(index) end)
  end

  test "a resource that readers can change is lost, however deep that is" do
    counted = Readable.counted()
    assert Readable.hits(counted, 0) == 0
    assert_raise TrapError, fn -> Readable.hits(counted, 1) end
    assert_raise ArgumentError, @gone, fn -> Readable.hits(counted, 0) end
  end

  test "many processes read while some of them trap" do
    index = Readable.index(10)

    1..64
    |> Task.async_stream(fn i ->
      for j <- 1..200 do
        if rem(i + j, 10) == 0,
          do: assert_raise(TrapError, fn -> Readable.at(index, 10) end),
          else: assert(Readable.at(index, 9) == 9)
      end
    end)
    |> Stream.run()

    assert Readable.size(index) == 10
    assert_raise ArgumentError, @only_read, fn -> Readable.add(index, 1) end
  end

  test "freeing it afterwards is safe" do
    Task.await(Task.async(fn -> for _ <- 1..500, do: Readable.size(trapped()) end))
    :erlang.garbage_collect()
    assert Readable.size(Readable.index(2)) == 2
  end

  test "`move` for another parameter does not matter" do
    index = Readable.index(3)
    assert Readable.at_named(index, "ab", 2) == 4
    assert_raise TrapError, fn -> Readable.at_named(index, "ab", 3) end
    assert Readable.size(index) == 3
  end
end

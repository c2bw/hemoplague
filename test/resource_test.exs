defmodule Hemoplague.ResourceTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Store

  test "a value lives between calls" do
    store = Store.new()
    assert is_reference(store)
    assert Store.push(store, "a") == 1
    assert Store.push(store, "b") == 2
    assert Store.total(store) == 2
    assert Store.items(store) == ["a", "b"]
    assert Store.get(store, 1) == "b"
    assert Store.get(store, 2) == nil
    assert Store.total(Store.new()) == 0
  end

  test "resources come out of options and results" do
    assert Store.maybe(false) == nil
    assert Store.total(Store.maybe(true)) == 0
    assert Store.open(false) == {:error, :refused}
    assert {:ok, store} = Store.open(true)
    assert Store.total(store) == 0
  end

  test "several resources in a call" do
    {a, b} = {Store.sized(2), Store.sized(3)}
    assert Store.append(a, b) == :ok
    assert {Store.total(a), Store.total(b)} == {5, 3}

    assert_raise ArgumentError, ~r/append\/2 was given the same resource twice/, fn ->
      Store.append(a, a)
    end

    assert Store.total(a) == 5
  end

  test "`move` consumes a resource" do
    store = Store.new()
    Store.push(store, "a")
    assert Store.finish(store) == ["a"]
    assert_raise ArgumentError, ~r/given a resource that is gone/, fn -> Store.finish(store) end
    assert_raise ArgumentError, ~r/given a resource that is gone/, fn -> Store.total(store) end
  end

  test "a refused argument leaves the resource alone" do
    store = Store.sized(1)
    assert_raise ArgumentError, ~r/argument 2/, fn -> Store.push(store, <<255>>) end
    assert Store.push(store, "a") == 2
  end

  test "other terms are refused" do
    for term <- [Store.other(), make_ref(), nil, self()] do
      assert_raise ArgumentError, ~r/must be a reference to a store.Store/, fn ->
        Store.total(term)
      end
    end
  end

  test "a trap loses the resources of the call and keeps its message" do
    for trap <- [&Store.push_then_trap(&1, "x"), &Store.at(&1, 9)] do
      store = Store.sized(1)
      error = assert_raise Hemoplague.TrapError, fn -> trap.(store) end
      assert error.kind == :bounds_check
      assert Exception.message(error) =~ "index"
      assert_raise ArgumentError, ~r/given a resource that is gone/, fn -> Store.total(store) end
    end
  end

  test "calls from many processes take turns" do
    store = Store.new()

    1..50
    |> Task.async_stream(fn i ->
      for _ <- 1..200, do: Store.push(store, "#{i}")
    end)
    |> Stream.run()

    assert Store.total(store) == 10_000
    assert store |> Store.items() |> Enum.frequencies() |> Map.values() |> Enum.uniq() == [200]
  end

  test "a long call blocks neither the schedulers nor calls in the opposite order" do
    {a, b} = {Store.new(), Store.new()}
    long = Task.async(fn -> Store.spin(a, 2_000_000_000) end)
    Process.sleep(10)

    waiting =
      for i <- 1..(System.schedulers_online() * 2),
          do:
            Task.async(fn ->
              if rem(i, 2) == 0, do: Store.append(a, b), else: Store.append(b, a)
            end)

    # Every normal scheduler still runs processes while those wait on dirty ones.
    1..200
    |> Task.async_stream(fn i -> i end, max_concurrency: 200)
    |> Stream.run()

    assert Task.yield(long, 0) == nil
    Task.await_many([long | waiting], 30_000)
    assert Store.total(a) >= 1
  end

  test "calls that only read run at the same time" do
    store = Store.sized(3)
    # Each call waits until the other one has started, or for ever if they took turns.
    calls = for _ <- 1..2, do: Task.async(fn -> Store.meet(store, 2) end)
    assert Task.await_many(calls, 30_000) == [3, 3]
    # The same resource twice is fine then, too.
    assert Store.both(store, store) == 6
  end

  # A call that is inside of `store`, and stays there until the gate opens.
  defp hold(store) do
    gate = Store.new()
    reader = Task.async(fn -> Store.hold(store, gate) end)
    wait_until(fn -> Store.held(gate) end)
    {reader, gate}
  end

  defp wait_until(condition) do
    unless condition.() do
      Process.sleep(1)
      wait_until(condition)
    end
  end

  test "a call that changes a resource waits for the readers" do
    store = Store.sized(1)
    {reader, gate} = hold(store)
    writer = Task.async(fn -> Store.push(store, "x") end)
    assert Task.yield(writer, 100) == nil
    Store.open_gate(gate)
    assert Task.await(reader, 30_000) == 1
    assert Task.await(writer, 30_000) == 2
    assert Store.total(store) == 2
  end

  test "a trap in one reader does not disturb another" do
    store = Store.sized(1)
    {reader, gate} = hold(store)
    assert_raise Hemoplague.TrapError, fn -> Store.at(store, 5) end
    assert_raise ArgumentError, ~r/given a resource that is gone/, fn -> Store.total(store) end
    Store.open_gate(gate)
    assert Task.await(reader, 30_000) == 1
  end

  test "neither readers nor writers starve" do
    store = Store.new()
    parent = self()

    loop = fn loop, call ->
      call.()
      loop.(loop, call)
    end

    busy =
      for i <- 1..(System.schedulers_online() * 2) do
        call =
          if rem(i, 2) == 0, do: fn -> Store.total(store) end, else: fn -> Store.grow(store) end

        spawn_link(fn -> loop.(loop, call) end)
      end

    for call <- [fn -> Store.total(store) end, fn -> Store.grow(store) end] do
      spawn_link(fn ->
        for _ <- 1..200, do: call.()
        send(parent, :done)
      end)
    end

    assert_receive :done, 20_000
    assert_receive :done, 20_000

    for pid <- busy do
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end
  end
end

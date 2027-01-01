defmodule Hemoplague.IsolatedTest do
  # Everything here could take down a VM, so it runs in one of its own.
  use ExUnit.Case, async: true

  @ebin Path.expand(Mix.Project.compile_path())

  test "exhausting the stack kills the VM, on normal and dirty schedulers" do
    for function <- ["recurse", "recurse_dirty"] do
      assert {output, 0} = vm("IO.write Hemoplague.Test.Calc.#{function}(100)")
      assert output =~ ~r/\A\d+\z/

      {output, status} =
        vm("""
        try do
          Hemoplague.Test.Calc.#{function}(100_000_000)
        rescue
          error -> IO.puts("rescued \#{inspect(error)}")
        end
        """)

      assert status != 0
      refute output =~ "rescued"
    end
  end

  test "a job has a stack of 8 MB" do
    # A dirty scheduler dies of a tenth of this.
    assert {output, 0} =
             vm("""
             alias Hemoplague.{Job, Test.Calc}
             IO.write(is_integer(Job.await(Calc.recurse_in_thread(50_000), 30_000)))
             """)

    assert output == "true"
  end

  test "1,024 jobs can run at a time in a library" do
    assert {output, 0} =
             vm("""
             alias Hemoplague.{Job, Test.Vm}
             # All but one wait for the resource, so they need no processor.
             cell = Vm.cell(1)
             jobs = for _ <- 1..1024, do: Vm.hold(cell)
             IO.inspect(catch_error.(fn -> Vm.hold(cell) end))
             Enum.each(jobs, &Job.cancel/1)
             for job <- jobs, do: {:ok, _} = Job.yield(job, 60_000)
             job = Vm.hold(cell)
             Job.cancel(job)
             IO.inspect(elem(Job.yield(job, 10_000), 0))
             """)

    assert output =~ "SystemLimitError"
    assert String.ends_with?(output, ":ok\n")
  end

  # Reads /proc.
  @tag :linux
  test "the library stays mapped after its module is gone, and the VM stops cleanly" do
    # Without that, an exiting scheduler thread would run a destructor in unmapped memory.
    {output, status} =
      vm("""
      alias Hemoplague.Test.Calc
      1..2000
      |> Task.async_stream(fn _ -> {Calc.heap(1000, 1), Calc.heap_dirty(1000, 1)} end)
      |> Stream.run()
      path = to_string(:code.which(Calc))
      :code.purge(Calc)
      :code.delete(Calc)
      :code.purge(Calc)
      Process.sleep(200)
      IO.puts("loaded: \#{:erlang.module_loaded(Calc)}")
      IO.puts("mapped: \#{File.read!("/proc/self/maps") =~ "Hemoplague.Test.Calc-"}")
      true = File.exists?(path)
      System.stop(0)
      Process.sleep(:infinity)
      """)

    assert {output, status} == {"loaded: false\nmapped: true\n", 0}
  end

  test "a module can be reloaded while its natives run" do
    {output, status} =
      vm("""
      alias Hemoplague.Test.Calc
      tasks = for _ <- 1..50, do: Task.async(fn -> for i <- 1..20_000, do: ^i = Calc.add(i, 0) end)
      for _ <- 1..5 do
        {:module, _} = :code.load_file(Calc)
        :code.soft_purge(Calc)
      end
      Task.await_many(tasks, :infinity)
      IO.write(Calc.add(20, 22))
      """)

    assert {output, status} == {"42", 0}
  end

  # Reads /proc.
  @tag :linux
  test "calls that end normally or refuse an argument do not leak" do
    {output, status} =
      vm("""
      alias Hemoplague.Test.{Store, Terms}
      rss = fn -> File.read!("/proc/self/statm") |> String.split() |> Enum.at(1) |> String.to_integer() end
      text = String.duplicate("x", 100_000)
      call = fn ->
        ^text = Terms.string(text)
        catch_error.(fn -> Terms.nested([[text, <<255>>]]) end)
        store = Store.new()
        Store.push(store, text)
        Store.finish(store)
        # Freed by the garbage collector.
        Store.push(Store.new(), text)
        :erlang.garbage_collect()
      end
      for _ <- 1..300, do: call.()
      before = rss.()
      for _ <- 1..3000, do: call.()
      # Any one of these leaking would be 300 MB.
      IO.write((rss.() - before) * 4 < 100_000)
      """)

    assert {output, status} == {"true", 0}
  end

  # Reads /proc.
  @tag :linux
  test "messages, jobs, terms and large integers do not leak" do
    {output, status} =
      vm("""
      alias Hemoplague.{Job, Test.Vm}
      rss = fn -> File.read!("/proc/self/statm") |> String.split() |> Enum.at(1) |> String.to_integer() end
      call = fn ->
        1000 = Vm.count(self(), 1000)
        for _ <- 0..1000, do: (receive do _ -> :ok end)
        3 = Job.await(Vm.total_in_thread(<<1, 2>>))
        {:error, _} = Job.yield(Vm.find_in_thread(:refused))
        x = 2 ** 80_000
        ^x = Vm.same_integer(x)
        ^x = Vm.cell_term(Vm.cell(x))
        :erlang.garbage_collect()
      end
      for _ <- 1..100, do: call.()
      before = rss.()
      for _ <- 1..1500, do: call.()
      # The messages alone would be more than 150 MB.
      IO.write((rss.() - before) * 4 < 40_000)
      """)

    assert {output, status} == {"true", 0}
  end

  test "traps do not use up the table of resources" do
    # A table of the Blood runtime has room for 65,536.
    {output, status} =
      vm("""
      # A module, because `elixir -e` interprets other code, which takes 20 times as long.
      defmodule Traps do
        alias Hemoplague.Test.Store

        def run(0), do: :ok

        def run(n) do
          try do
            Store.at(Store.new(), 0)
          rescue
            Hemoplague.TrapError -> run(n - 1)
          end
        end
      end

      {time, :ok} = :timer.tc(fn -> Traps.run(70_000) end)
      # Shown by CI for each system.
      File.mkdir_p!("tmp")
      File.write!("tmp/traps.txt", Integer.to_string(div(time, 1000)) <> " ms for 70,000 traps")
      IO.write(Hemoplague.Test.Store.total(Hemoplague.Test.Store.new()))
      """)

    assert {output, status} == {"0", 0}
  end

  test "there is no limit to the number of resources, and their memory comes back" do
    {output, status} =
      vm("""
      # A module, because `elixir -e` interprets other code.
      defmodule Many do
        alias Hemoplague.Test.Store

        def run(count) do
          stores = for _ <- 1..count, do: Store.sized(1)
          total = Enum.reduce(stores, 0, &(Store.total(&1) + &2))
          rss = if File.exists?("/proc/self/statm"), do: rss()
          {total, rss}
        end

        def rss,
          do: File.read!("/proc/self/statm") |> String.split() |> Enum.at(1) |> String.to_integer()
      end

      {200_000, first} = Task.await(Task.async(fn -> Many.run(200_000) end), 50_000)

      last =
        for _ <- 1..6, reduce: 0 do
          _ -> Task.async(fn -> Many.run(200_000) end) |> Task.await(50_000) |> elem(1)
        end

      IO.write(first == nil or last < first * 1.5)
      """)

    assert {output, status} == {"true", 0}
  end

  test "resources survive a reload of their module" do
    {output, status} =
      vm("""
      alias Hemoplague.Test.Store
      store = Store.sized(2)
      for _ <- 1..3 do
        :code.purge(Store)
        {:module, _} = :code.load_file(Store)
        Store.push(store, "x")
      end
      IO.write(Store.total(store))
      """)

    assert {output, status} == {"5", 0}
  end

  @tag :tmp_dir
  test "a missing library raises with the reason when a native is called", %{tmp_dir: tmp_dir} do
    ebin = Path.join([tmp_dir, "hemoplague", "ebin"])
    File.mkdir_p!(ebin)

    for beam <- Path.wildcard(@ebin <> "/*.{beam,app}"),
        do: File.cp!(beam, Path.join(ebin, Path.basename(beam)))

    {output, status} =
      vm(
        "IO.write(Exception.message(catch_error.(fn -> Hemoplague.Test.Calc.add(1, 2) end)))",
        ebin
      )

    assert status == 0
    assert output =~ "the native library of Hemoplague.Test.Calc could not be loaded. load_failed"
    # The words of the system, on Linux and on macOS.
    assert output =~ ~r/cannot open shared object file|Error loading shared library|dlopen\(/
  end

  defp vm(code, ebin \\ @ebin) do
    prelude = "catch_error = fn f -> try do f.() rescue e -> e end end; _ = catch_error; "

    System.cmd("elixir", ["-pa", ebin, "-e", prelude <> code],
      stderr_to_stdout: true,
      env: [{"ERL_CRASH_DUMP", "/dev/null"}, {"ERL_CRASH_DUMP_SECONDS", "0"}]
    )
  end
end

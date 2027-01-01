defmodule Hemoplague.TwoBuildsTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  # Mix 1.17 lets two builds of a project run at once, for example from an editor and a shell.
  # Later versions do so only if told to.
  test "two builds of a project at once do not disturb each other", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    # Mix itself does not stand two builds there.
    mix_exs = File.read!(Path.join(app, "mix.exs"))
    without = String.replace(mix_exs, "deps:", "consolidate_protocols: false, deps:")
    Consumer.write!(app, "mix.exs", without)
    assert {_, 0} = Consumer.mix(app, ["deps.compile"])

    builds =
      for i <- 0..2 do
        Task.async(fn ->
          Process.sleep(i * 300)
          Consumer.mix(app, ["compile"], [{"MIX_OS_CONCURRENCY_LOCK", "0"}])
        end)
      end

    for {output, status} <- Task.await_many(builds, 170_000), do: assert(status == 0, output)
    # Left by a build that was killed long ago, and by one that may still run.
    directory = Path.join(app, "_build/dev/lib/consumer/hemoplague")
    for pid <- [1, 2], do: File.mkdir_p!(Path.join(directory, "Consumer~#{pid}/native"))
    File.touch!(Path.join(directory, "Consumer~1"), System.os_time(:second) - 7200)
    Consumer.write!(app, "native/more.blood", "namespace math\n\npub fn one() -> i64 { 1 }\n")
    assert {_, 0} = Consumer.mix(app, ["compile"])
    refute File.exists?(Path.join(directory, "Consumer~1"))
    File.rm_rf!(Path.join(directory, "Consumer~2"))

    assert {"3", _, 0} = Consumer.run(app, "IO.puts(Consumer.add(1, 2))")

    # The last one is kept, to look at, and nothing else.
    assert Enum.sort(File.ls!(directory)) == ["Consumer", "Consumer.library"]
    assert File.regular?(Path.join(directory, "Consumer/nif.c"))
  end
end

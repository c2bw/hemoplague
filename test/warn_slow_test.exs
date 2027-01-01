defmodule Hemoplague.WarnSlowTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @calls """
  for _ <- 1..2, do: Consumer.spin(20_000_000)
  IO.puts("after two")
  for _ <- 1..5, do: Consumer.spin(20_000_000)
  for _ <- 1..5, do: Consumer.spin_dirty(20_000_000)
  for _ <- 1..5, do: Hemoplague.Job.await(Consumer.spin_in_thread(20_000_000))
  for _ <- 1..1000, do: Consumer.add(1, 2)
  for _ <- 1..3, do: Consumer.spin_over("", 20_000_000)
  Process.sleep(300)
  IO.puts("done")
  """

  setup %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)

    Consumer.write!(app, "native/math.blood", """
    namespace math

    pub fn add(a: i64, b: i64) -> i64 { a + b }
    pub fn spin(rounds: u64) -> u64 {
        let x: u64 = 1
        for _ in 0..rounds { x = x.wrapping_mul(6364136223846793005).wrapping_add(1) }
        x
    }
    pub fn spin_over(data: [u8], rounds: u64) -> u64 { spin(rounds).wrapping_add(data.len()) }
    """)

    Consumer.write!(app, "lib/consumer.ex", """
    defmodule Consumer do
      use Hemoplague, source: "native", discover: true
      native :spin
      native :spin_dirty, function: "spin", schedule: :dirty_cpu
      native :spin_in_thread, function: "spin", schedule: :thread
      native :spin_over, schedule: {:dirty_cpu, above: 1_000}
    end
    """)

    %{app: app}
  end

  test "names a native that often holds a normal scheduler, once", %{app: app} do
    assert {"done", output, 0} = Consumer.run(app, @calls)
    [before, later] = String.split(output, "after two")
    refute before =~ "scheduler"

    assert [_, _] = String.split(later, "[warning] Consumer.spin/1 has held")
    assert [_, _] = String.split(later, "[warning] Consumer.spin_over/2 has held")
    assert later =~ "schedule: :dirty_cpu"
    for name <- ~w(spin_dirty spin_in_thread add), do: refute(later =~ "Consumer.#{name}/")
  end

  test "says nothing in production, or if it is turned off", %{app: app} do
    assert {"done", output, 0} = Consumer.run(app, @calls, [{"MIX_ENV", "prod"}])
    refute output =~ "scheduler"

    Consumer.write!(app, "config/config.exs", """
    import Config
    config :hemoplague, warn_slow: false
    """)

    assert {"done", output, 0} = Consumer.run(app, @calls)
    refute output =~ "scheduler"
  end

  test "is not part of a precompiled library", %{app: app} do
    Consumer.write!(app, "lib/consumer.ex", """
    defmodule Consumer do
      use Hemoplague, source: "native", precompiled: "http://localhost/none"
    end
    """)

    assert {_, 0} = Consumer.mix(app, ["hemoplague.precompile", "--output", "out"])
    assert [file] = Path.wildcard(Path.join(app, "out/*.nif"))
    refute :erlang.binary_to_term(File.read!(file)).so =~ "has held"
  end
end

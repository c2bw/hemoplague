defmodule Hemoplague.Test.Limits do
  use Hemoplague, source: "test/native/limits.blood", discover: true

  native :spin, max_steps: 100_000
  native :spin_dirty, function: "spin", max_steps: 100_000, schedule: :dirty_cpu
  native :spin_in_thread, function: "spin", max_steps: 100_000, schedule: :thread
  native :spin_freely, function: "spin", schedule: :dirty_cpu
  native :deep, max_steps: 5_000
  native :cut, max_steps: 100_000
  native :beside, max_steps: 100_000
  native :checked, max_steps: 100_000
  native :checked!, function: "checked", max_steps: 100_000, raise: true
  native :nothing, max_steps: 100_000
  native :add, max_steps: 100_000
  native :value, max_steps: 100_000
  native :finish, max_steps: 100_000
  native :report, max_steps: 100_000

  native :spin_over, schedule: {:dirty_cpu, above: 1_000}
  native :sizes, schedule: {:dirty_cpu, above: 1_000}
end

defmodule Hemoplague.Test.Nested do
  use Hemoplague, source: "test/native/nested.blood", discover: true

  native :weigh
  native :weigh_in_thread, function: "weigh", schedule: :thread
  native :large
  native :large_dirty, function: "large", schedule: :dirty_cpu
end

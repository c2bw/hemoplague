defmodule Hemoplague.Test.Slices do
  use Hemoplague, source: "test/native/slices.blood", discover: true

  native :part
  native :part_dirty, function: "part", schedule: :dirty_cpu
  native :part_in_thread, function: "part", schedule: :thread
end

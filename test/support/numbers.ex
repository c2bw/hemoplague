defmodule Hemoplague.Test.Numbers do
  use Hemoplague, source: "test/native/numbers.blood", discover: true
  native :dot
  native :dot_dirty, function: "dot", schedule: :dirty_cpu
  native :dot_in_thread, function: "dot", schedule: :thread
end

defmodule Hemoplague.Test.Values do
  use Hemoplague, source: "test/native/values.blood", discover: true

  native :same_dirty, function: "same", schedule: :dirty_cpu
  native :same_in_thread, function: "same", schedule: :thread
  native :same
end

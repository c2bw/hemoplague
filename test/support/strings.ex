defmodule Hemoplague.Test.Strings do
  use Hemoplague, source: "test/native/strings.blood", discover: true

  native :same
  native :same_limited, function: "same", max_steps: 1000
  native :same_dirty, function: "same", schedule: :dirty_cpu
  native :same_in_thread, function: "same", schedule: :thread
end

defmodule Hemoplague.Test.Nested do
  use Hemoplague, source: "test/native/nested.blood", discover: true

  native :weigh
  native :weigh_in_thread, function: "weigh", schedule: :thread
end

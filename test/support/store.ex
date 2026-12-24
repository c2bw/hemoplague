defmodule Hemoplague.Test.Store do
  use Hemoplague, source: "test/native/store.blood", discover: true

  native :spin, schedule: :dirty_cpu
  native :read_long, schedule: :dirty_cpu
  native :meet, schedule: :dirty_cpu
end

defmodule Hemoplague.Test.Readable do
  use Hemoplague, source: "test/native/readable.blood", discover: true
  native :at
  native :at_dirty, function: "at", schedule: :dirty_cpu
  native :at_in_thread, function: "at", schedule: :thread
end

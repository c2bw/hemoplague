defmodule Hemoplague.Test.Recursive do
  use Hemoplague,
    source: "test/native/recursive.blood",
    discover: true,
    untagged: ["recursive.Json"]

  native :same
  native :wide
  native :wide_dirty, function: "wide", schedule: :dirty_cpu
  native :same_dirty, function: "same", schedule: :dirty_cpu
  native :same_in_thread, function: "same", schedule: :thread
end

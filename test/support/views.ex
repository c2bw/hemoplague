defmodule Hemoplague.Test.Views do
  use Hemoplague, source: "test/native/views.blood"

  native :total, [{:list, :binary}], :u64
  native :sizes
  native :count
  native :at
  native :same
  native :zip
  native :buffer
  native :append
  native :starts_with
  native :tagged
  native :total_dirty, function: "total", schedule: :dirty_cpu
  native :total_in_thread, function: "total", schedule: :thread
end

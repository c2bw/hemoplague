defmodule Hemoplague.Test.NotFound do
  defexception [:key]

  @impl true
  def message(error), do: "#{error.key} was not found"
end

defmodule Hemoplague.Test.Vm do
  use Hemoplague,
    source: "test/native/vm.blood",
    discover: true,
    structs: %{"vm.NotFound" => Hemoplague.Test.NotFound},
    untagged: ["vm.Scalar", "vm.Guess"]

  native :find!, function: "find", raise: true
  native :check!, function: "check", raise: true
  native :total_in_thread, function: "total", schedule: :thread
  native :find_in_thread, function: "find", schedule: :thread
  native :find_in_thread!, function: "find", schedule: :thread, raise: true
  native :cell_term_in_thread, function: "cell_term", schedule: :thread
  native :count_in_thread, function: "count", schedule: :thread
  native :ratio_in_thread, function: "ratio", schedule: :thread
  native :send_from, schedule: :thread
  native :wait, schedule: :thread
  native :hold, schedule: :thread
  # Discovery binds what no `native` names.
  native :find
  native :check
  native :total
  native :cell_term
  native :count
  native :ratio
end

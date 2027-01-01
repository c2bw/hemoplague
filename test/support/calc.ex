defmodule Hemoplague.Test.Calc do
  use Hemoplague, source: "test/native/calc", namespace: "calc"

  native :answer, [], :i64
  native :add, [:i64, :i64], :i64
  native :add, [:i64, :i64, :i64], :i64, function: "add3"
  native :divide, [:i64, :i64], :i64
  native :multiply, [:f64, :f64], :f64
  native :divide_floats, [:f64, :f64], :f64
  native :even?, [:i64], :bool, function: "is_even"
  native :checked, [:u64], :u64
  native :reserve, [:u64], :u64
  native :heap, [:u64, :u64], :u64
  native :heap_dirty, [:u64, :u64], :u64, function: "heap", schedule: :dirty_cpu
  native :recurse, [:u64], :u64
  native :recurse_in_thread, [:u64], :u64, function: "recurse", schedule: :thread
  native :recurse_dirty, [:u64], :u64, function: "recurse", schedule: :dirty_cpu
end

defmodule Hemoplague.Test.Inline do
  use Hemoplague

  ~B"""
  /// Adds two integers.
  pub fn add(a: i64, b: i64) -> i64 { a + b }
  """

  ~B"pub fn twice(a: i64) -> i64 { add(a, a) }"

  ~B"""

  pub fn trap(xs: [u8]) -> u8 {
      xs[9]
  }
  """

  native :add
  native :double, function: "twice"
  native :trap
end

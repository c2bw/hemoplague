defmodule Hemoplague.Test.Shadow do
  # The namespace is the name of many a variable.
  use Hemoplague, untagged: ["x.Guess", "x.Outer"]

  ~B"""
  namespace x
  pub enum Tree { Leaf(i64), Node(Vec<Tree>) }
  pub enum Guess { Known(Tree), Unknown(beam.Term) }
  pub enum Outer { One(Tree), Two((Guess, i64)) }
  pub fn guess(move g: Guess) -> Guess { g }
  pub fn outer(x: Outer) -> i64 { match x { .One(_) => 1, .Two(pair) => pair.1 } }
  """
end

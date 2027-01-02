defmodule Hemoplague.RecursiveTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError
  alias Hemoplague.Job
  alias Hemoplague.Test.Recursive

  defp nest(0), do: {:number, 1}
  defp nest(n), do: {:neg, nest(n - 1)}

  test "a syntax tree goes both ways" do
    tree = {:call, %{name: "f", args: [{:add, {:number, 1}, {:name, "x"}}, {:neg, {:number, 2}}]}}
    assert Recursive.same(tree) == tree
    assert Recursive.same_dirty(tree) == tree
    assert Job.await(Recursive.same_in_thread(tree)) == tree
    assert Recursive.size(tree) == 6

    assert Recursive.parse(["+", "a", "+", "b", "c"]) ==
             {:ok, {:add, {:name, "a"}, {:add, {:name, "b"}, {:name, "c"}}}}

    assert Recursive.parse(["+", "a"]) == {:error, {:at, 2}}
  end

  test "structs, untagged enums and types that contain each other" do
    leaf = %{value: 1, left: nil, right: nil}
    tree = %{value: 2, left: leaf, right: %{leaf | right: leaf}}
    assert Recursive.tree(tree) == tree

    json = %{"a" => [1.0, "b", %{"c" => []}], "d" => true}
    assert Recursive.json(json) == json

    folder = %{name: "a", entries: [{:file, "b"}, {:folder, %{name: "c", entries: []}}]}
    assert Recursive.folder(folder) == folder
  end

  test "64 levels are the limit, in both directions" do
    for same <- [
          &Recursive.same/1,
          &Recursive.same_dirty/1,
          &Job.await(Recursive.same_in_thread(&1))
        ] do
      assert same.(nest(63)) == nest(63)

      assert_raise ArgumentError, ~r/^argument 1 of .* has too many levels: at most 64, /, fn ->
        same.(nest(64))
      end

      # The count starts again with each call.
      assert same.(nest(63)) == nest(63)
    end

    assert_raise ArgumentError, ~r/too many levels/, fn -> Recursive.same(nest(1_000_000)) end
    assert Recursive.nest(63) == nest(63)

    assert_raise ArgumentError, ~r/returned a value with too many levels/, fn ->
      Recursive.nest(64)
    end
  end

  test "a large type gets fewer levels, and never exhausts the stack" do
    empty = Map.new(1..40, &{:"f#{&1}", "x"}) |> Map.put(:next, nil)
    nest = &Enum.reduce(2..&1//1, empty, fn _, inner -> %{empty | next: inner} end)

    for same <- [&Recursive.wide/1, &Recursive.wide_dirty/1] do
      assert same.(nest.(8)) == nest.(8)

      for n <- 9..80 do
        value = nest.(n)

        try do
          assert same.(value) == value
        rescue
          error in ArgumentError -> assert error.message =~ "too many levels"
        end
      end
    end
  end

  test "width does not count" do
    assert Recursive.two(nest(63), nest(63)) == {nest(63), nest(63)}
    wide = {:call, %{name: "f", args: List.duplicate(nest(60), 200)}}
    assert Recursive.same(wide) == wide
    list = for _ <- 1..500, do: [1.0]
    assert Recursive.json(list) == list
  end

  test "an error says where" do
    tree = {:add, {:number, 1}, {:call, %{name: "f", args: [{:neg, :wrong}]}}}
    message = ~r/ at \.elem\(2\)\.elem\(1\)\.args\[0\]\.elem\(1\) must be one of \{:number, _\}/
    assert_raise ArgumentError, message, fn -> Recursive.same(tree) end

    assert_raise ArgumentError, ~r/must be one of a boolean, .*Json/, fn ->
      Recursive.json([[:a]])
    end
  end

  test "the types are in the documentation" do
    {:ok, specs} = Code.Typespec.fetch_specs(Recursive)
    {_, [spec]} = List.keyfind(specs, {:same, 1}, 0)
    text = Macro.to_string(Code.Typespec.spec_to_quoted(:same, spec))
    assert text =~ "{:neg, term()}"
  end

  test "types that could take forever to read, or hold resources, are refused" do
    error =
      compile_error(~s(untagged: ["native.Twice"]), ~S'''
      ~B"""
      namespace native
      pub enum Twice { One(Vec<Twice>), Other(Vec<Twice>) }
      pub fn depth(x: Twice) -> u64 { 1 }
      """
      native :depth
      ''')

    assert error.description =~
             "which is :untagged and contains itself in two variants of one kind"

    error =
      compile_error("[]", ~S'''
      ~B"""
      namespace native
      pub struct Cell { priv n: u64 }
      pub enum Chain { End, Link(Cell, Chain) }
      pub fn links(x: Chain) -> u64 { 1 }
      """
      native :links
      ''')

    assert error.description =~ "the recursive type" and error.description =~ "resource"
  end

  test "many types that contain each other" do
    web = {:v2, [{:v5, [:end, {:v8, [{:v11, [{:v1, [:end]}]}]}]}, :end]}
    assert Recursive.web(web) == web
    assert_raise ArgumentError, fn -> Recursive.web({:v2, [{:v5, [:wrong]}]}) end

    kept = Recursive.keep(:end)
    assert_raise Hemoplague.TrapError, fn -> Recursive.kept(kept, true) end
    assert Recursive.kept(kept, false)
  end

  test "the typespec of types that contain each other stays small" do
    names = for i <- 1..7, do: "t#{i}"

    variants =
      for name <- names,
          do: %{name: name, atom: String.to_atom(name), payload: {:positional, [{:enum, name}]}}

    types = Map.new(names, &{&1, %{kind: :enum, variants: variants}})
    spec = Hemoplague.Type.spec({:enum, "t1"}, types)
    assert Macro.to_string(spec) =~ "{:t7, term()}"
    assert :erts_debug.flat_size(spec) < 1000
  end

  test "an error about levels survives an enum inside of another one" do
    alias Hemoplague.Test.Shadow
    deep = Enum.reduce(1..70, {:leaf, 1}, fn _, tree -> {:node, [tree]} end)
    assert Shadow.guess(deep) == deep
    assert Shadow.outer({:leaf, 1}) == 1
    assert Shadow.outer({deep, 5}) == 5
    assert_raise ArgumentError, ~r/too many levels/, fn -> Shadow.outer(deep) end
    assert_raise ArgumentError, ~r/must be one of/, fn -> Shadow.outer({deep, :x}) end
  end

  test "describing many types that contain each other takes little work" do
    types =
      Map.new(0..59, fn i ->
        variants =
          for j <- 1..3, name = "t#{rem(i + j, 60)}" do
            %{name: name, atom: String.to_atom(name), payload: {:positional, [{:enum, name}]}}
          end

        {"t#{i}", %{kind: :enum, variants: variants}}
      end)

    {:reductions, before} = Process.info(self(), :reductions)
    assert Hemoplague.Type.describe({:enum, "t0"}, types) =~ "{:t1, _}"
    {:reductions, later} = Process.info(self(), :reductions)
    assert later - before < 200_000
  end
end

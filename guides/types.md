# Types

The types of a function come from its Blood signature.

| Blood | Elixir | In a declaration |
| --- | --- | --- |
| `i8` ... `i64`, `u8` ... `u64` | an integer within the range | `:i8` ... `:u64` |
| `f64`, `f32` | a float | `:f64`, `:f32` |
| `bool` | a boolean | `:bool` |
| `str` | a string of valid UTF-8 | `:string` |
| `Vec<u8>`, `[u8]` | a binary | `:binary` |
| `std.bigint.BigInt` | an integer of any size | `:integer` |
| `Vec<T>`, `[T]` | a list | `{:list, t}` |
| `[[u8]]` | a list of binaries, [not copied](#what-is-copied) | `{:list, :binary}` |
| `Map<K, V>` | a map | `{:map, k, v}` |
| `(A, B)` | a tuple | `{:tuple, [a, b]}` |
| `Option<T>` | `nil` or the value | `{:option, t}` |
| a struct with public fields | a map with atom keys, or an Elixir struct | `"namespace.Name"` |
| a struct without fields | an atom | `"namespace.Name"` |
| a struct with private fields | a [resource](#resources) | `"namespace.Name"` |
| an enum | an atom, or a tuple that starts with one | `"namespace.Name"` |
| a refined number, `u8 where self <= 100` | a number that fulfils the condition | `"namespace.Name"` |
| `Result<T, E>`, `fails { E }` | `{:ok, value}` or `{:error, reason}`, for results | `{:result, t, e}` |
| `()` | `:ok`, for results | `:ok` |
| `beam.Pid` | the pid of a process on the same node | `:pid` |
| `beam.Term` | any term | `:term` |
| `beam.Iodata` | iodata; a binary, for results | `:iodata` |

There are no conversions. An integer out of range, an integer for a float, `nil` for a boolean, a map with a key too many: each raises `ArgumentError`, before your Blood code runs.

## An example

```blood
// native/shapes.blood
namespace shapes

pub struct Point { x: f64, y: f64 }

pub enum Shape {
    Empty,
    Circle(Point, f64),
    Polygon { points: Vec<Point> },
}

pub enum Problem { NoArea, TooFewPoints { needed: u64 } }

/// The area of a shape.
pub fn area(shape: Shape) -> f64 fails { Problem } {
    match shape {
        .Empty => fail Problem.NoArea,
        .Circle(_, radius) => 3.0 * radius * radius,
        .Polygon { points } => {
            if points.len() < 3 { fail Problem.TooFewPoints { needed: 3 } }
            let twice = 0.0
            for i in 0..points.len() {
                let a = points[i]
                let b = points[(i + 1) % points.len()]
                twice += a.x * b.y - b.x * a.y
            }
            twice.abs() / 2.0
        }
    }
}

pub fn center(points: Vec<Point>) -> Option<Point> {
    if points.is_empty() { return .None }
    let x = 0.0
    let y = 0.0
    for p in points { x += p.x; y += p.y }
    let n = points.len().to_f64()
    .Some(Point { x: x / n, y: y / n })
}
```

```elixir
# lib/my_app/shapes.ex
defmodule MyApp.Point do
  defstruct [:x, :y]
end

defmodule MyApp.Shapes do
  use Hemoplague, source: "native/shapes.blood", structs: %{"shapes.Point" => MyApp.Point}
end
```

```elixir
iex> MyApp.Shapes.area({:circle, %MyApp.Point{x: 0.0, y: 0.0}, 2.0})
{:ok, 12.0}
iex> MyApp.Shapes.area(:empty)
{:error, :no_area}
iex> MyApp.Shapes.area({:polygon, %{points: []}})
{:error, {:too_few_points, %{needed: 3}}}
iex> MyApp.Shapes.center([%MyApp.Point{x: 0.0, y: 1.0}, %MyApp.Point{x: 2.0, y: 1.0}])
%MyApp.Point{x: 1.0, y: 1.0}
iex> MyApp.Shapes.center([])
nil
```

Names of variants become snake case: `TooFewPoints` is `:too_few_points`. Values without a name follow in a tuple, those with names are in a map. An enum with one variant is therefore a record: `enum User { User(str, u64) }` is `{:user, "ada", 36}`.

## Enums without tags

With the option `:untagged`, Elixir sees only the value of a variant. Each variant must have exactly one. The first that fits is taken.

```blood
// native/scalar.blood
namespace scalar

pub enum Scalar { Whole(i64), Real(f64), Text(str) }

pub fn show(x: Scalar) -> str {
    match x {
        .Whole(n) => "whole $n",
        .Real(_) => "real",
        .Text(s) => "text $s",
    }
}
```

```elixir
# lib/my_app/scalar.ex
defmodule MyApp.Scalar do
  use Hemoplague, source: "native/scalar.blood", untagged: ["scalar.Scalar"]
end
```

```elixir
iex> MyApp.Scalar.show(7)
"whole 7"
iex> MyApp.Scalar.show("x")
"text x"
```

## Types that contain themselves

A struct or an enum can contain itself, for example in a syntax tree. Blood needs no pointers for it.

```blood
// native/calc.blood
namespace calc

pub enum Expr { Number(i64), Negative(Expr), Sum(Vec<Expr>) }

pub fn eval(x: Expr) -> i64 {
    match x {
        .Number(n) => n,
        .Negative(inner) => 0 - eval(inner),
        .Sum(parts) => {
            let sum: i64 = 0
            for part in parts { sum += eval(part) }
            sum
        }
    }
}
```

```elixir
# lib/my_app/calc.ex
defmodule MyApp.Calc do
  use Hemoplague, source: "native/calc.blood"
end
```

```elixir
iex> MyApp.Calc.eval({:sum, [{:number, 5}, {:negative, {:number, 2}}]})
3
```

- A value has at most 64 levels of such types, as an argument and as a result. Deeper ones raise `ArgumentError`. Types with dozens of fields get fewer, so that they never exhaust the [stack](safety.md#what-is-not-recovered).
- The typespec has `term()` for the inner levels, and for other types that contain the first one again.
- Such a type cannot contain a resource. With the option `:untagged`, it can contain itself in only one variant for lists, one for maps and one for tuples.

## Raising errors

`raise: true` makes a native return the value alone and raise the error. If the error is an Elixir exception, it is raised as such.

```elixir
# lib/my_app/accounts.ex
defmodule MyApp.NoFunds do
  defexception [:missing]
  def message(error), do: "#{error.missing} missing"
end

defmodule MyApp.Accounts do
  use Hemoplague, structs: %{"accounts.NoFunds" => MyApp.NoFunds}

  ~B"""
  pub struct NoFunds { missing: u64 }

  pub fn withdraw(balance: u64, amount: u64) -> u64 fails { NoFunds } {
      if amount > balance { fail NoFunds { missing: amount - balance } }
      balance - amount
  }
  """

  native :withdraw
  native :withdraw!, function: "withdraw", raise: true
end
```

```elixir
iex> MyApp.Accounts.withdraw!(10, 4)
6
iex> MyApp.Accounts.withdraw(10, 15)
{:error, %MyApp.NoFunds{missing: 5}}
iex> MyApp.Accounts.withdraw!(10, 15)
** (MyApp.NoFunds) 5 missing
```

Any other error is raised as an `ErlangError` with the error in `original`.

## Terms and pids

The package `beam` joins the build when the source mentions it.

- `beam.Pid` can be compared, copied and used as the key of a map. Blood code can only get one from Elixir and never make one up.
- `beam.Term` is a copy of a term that Blood code can keep, for example in a resource, and give back. It cannot look inside. A reference in it, such as to a resource, does not keep that alive. A term takes about a microsecond each way, and more if it is large.
- `beam.Value` is a term that Blood code can look into, for data whose shape is not known in advance.

`beam.Value` is an enum. `match` on it, or build one as a result:

| Variant | Elixir |
| --- | --- |
| `Nil`, `Bool(bool)`, `Atom(str)` | atoms |
| `Int(i64)`, `BigInt(std.bigint.BigInt)`, `Float(f64)` | numbers. `BigInt` only holds what does not fit into 64 bits |
| `Text(str)`, `Bytes(Vec<u8>)` | binaries. `Text` if it is valid UTF-8 |
| `List(Vec<beam.Value>)`, `Tuple(Vec<beam.Value>)` | lists and tuples |
| `Map(Vec<(beam.Value, beam.Value)>)` | maps and structs, in no particular order |
| `Pid(beam.Pid)` | pids of this node |
| `Other(beam.Term)` | references, functions, ports, bit strings, improper lists |

```blood
// native/json.blood
namespace json

/// The sum of all integers, at any depth.
pub fn sum(value: beam.Value) -> i64 {
    let total: i64 = 0
    match value {
        .Int(n) => { total += n }
        .List(items) => { for i in 0..items.len() { total += sum(items[i]) } }
        .Map(entries) => { for i in 0..entries.len() { total += sum(entries[i].1) } }
        _ => {}
    }
    total
}

/// Finds a key that is a string or an atom.
pub fn name(value: beam.Value) -> Option<view beam.Value> { beam.Value.at(value, "name") }
```

```elixir
# lib/my_app/json.ex
defmodule MyApp.Json do
  use Hemoplague, source: "native/json.blood"
end
```

```elixir
iex> MyApp.Json.sum(%{"a" => 1, "b" => [2, %{"c" => 3}]})
6
iex> MyApp.Json.name(%{name: "Ada"})
"Ada"
```

- A value has at most 64 levels of lists, tuples and maps. Deeper ones raise `ArgumentError`, as an argument and as a result.
- `Atom` in a result must name an atom that exists, or the call raises `ArgumentError`. Atoms are never freed, so making them from data could fill the table of the VM.
- Of equal keys in a `Map`, the last one counts.
- Known shapes are faster and safer as structs and enums.

## Resources

A struct with at least one `priv` field does not leave Blood. Elixir gets a reference, and the value lives until the garbage collector finds that nobody has the reference any more.

```blood
// native/counter.blood
namespace counter

pub struct Counter { priv words: Map<str, u64> }

pub fn new() -> Counter { Counter { words: Map.new<str, u64>() } }

pub fn add(mut counter: Counter, word: str) -> u64 {
    let count = (counter.words.get(word) ?? 0) + 1
    counter.words.insert(word.clone(), count)
    count
}

pub fn counts(counter: Counter) -> view Map<str, u64> { counter.words }

pub fn finish(move counter: Counter) -> u64 { counter.words.len() }
```

```elixir
# lib/my_app/counter.ex
defmodule MyApp.Counter do
  use Hemoplague, source: "native/counter.blood"
end
```

```elixir
iex> counter = MyApp.Counter.new()
iex> MyApp.Counter.add(counter, "blood")
1
iex> MyApp.Counter.add(counter, "blood")
2
iex> MyApp.Counter.counts(counter)
%{"blood" => 2}
iex> MyApp.Counter.finish(counter)
1
iex> MyApp.Counter.finish(counter)
** (ArgumentError) MyApp.Counter.finish/1 was given a resource that is gone: an earlier call consumed it or trapped while using it
```

- A parameter reads a resource, `mut` changes it and `move` consumes it.
- Any process may use a resource. Calls that only read it run at the same time. One that changes or consumes it gets it alone. Those that have to wait do so on a dirty scheduler and never on a normal one.
- A reference works only with the module that made it, and in the same VM. After a change to the source, references from before the change are refused.
- Arguments and results can contain resources: in a `Vec`, `Option`, tuple, struct, enum, or the success of a `Result`. They cannot be in a `Map`, a message, an error, a view or an `:untagged` enum. A call gets the resources inside an argument alone, also if it only reads them, and `move` consumes them all.
- The number of resources is limited only by memory.
- Threads must be able to share what a resource contains. For state that readers change, use the types of `std.sync`, such as `std.sync.Atomic`.
- A [trap](safety.md#what-a-trap-costs) loses the resources that the call could change. Those that it only read can still be read, but no longer changed or consumed.

## What is copied

A parameter of type `[u8]` is a read-only view of the original binary, without a copy. It is the fastest way to pass data. A parameter of type `[[u8]]` does the same for a list of any length: each element is a view of its binary. Only the list itself is walked, which takes about 30 ns for each element.

```blood
// native/columns.blood
namespace columns

/// Adds up the bytes of each column, without a copy of any.
pub fn sums(columns: [[u8]]) -> Vec<u64> {
    let sums: Vec<u64> = []
    for column in columns {
        let sum: u64 = 0
        for byte in column { sum += byte.to_u64() }
        sums.push(sum)
    }
    sums
}
```

```elixir
# lib/my_app/columns.ex
defmodule MyApp.Columns do
  use Hemoplague, source: "native/columns.blood"
end
```

```elixir
iex> MyApp.Columns.sums([<<1, 2, 3>>, <<>>, <<250, 10>>])
[6, 0, 260]
```

`Vec<Vec<u8>>` copies each binary instead. Use it if your code changes them or keeps them in a resource. Views cannot be kept: the Blood compiler refuses a resource that contains one.

A parameter that is a slice of numbers, such as `[f64]` or `[i32]`, gets a list in one block of memory that Hemoplague fills before your code runs. Prefer it to `Vec<f64>`, unless your code changes or keeps the numbers: a list of a million floats arrives in 13 instead of 33 ms, and a trap does not leak it.

A parameter `str` is read where it is, too, after a check that it is valid UTF-8. `move text: str` gets a copy of its own.

All other terms are converted: `Vec<u8>`, lists, maps and so on are built in Blood's memory for the call and freed after it. Results are copied into the heap of the process, except for parts of an argument, see below. A function may return a view, such as `view str` or `[T]`, to save a copy in Blood.

### Parts of an argument

A `[u8]` or `view str` in a result that lies inside of a `[u8]` or `str` argument is not copied either. Elixir gets a part of the original binary, as from `binary_part/3`. This works at any place in a result, such as in a list, a tuple or a struct:

```blood
// native/lines.blood
namespace lines

pub fn split(text: [u8]) -> Vec<[u8]> {
    let lines: Vec<[u8]> = []
    let start: u64 = 0
    for i in 0..text.len() {
        if text[i] == 10 { lines.push(move text[start..i]); start = i + 1 }
    }
    lines.push(move text[start..text.len()])
    lines
}
```

```elixir
# lib/my_app/lines.ex
defmodule MyApp.Lines do
  use Hemoplague, source: "native/lines.blood"
end
```

```elixir
iex> MyApp.Lines.split("one\ntwo")
["one", "two"]
iex> [line, _] = MyApp.Lines.split(String.duplicate("x", 100) <> "\n" <> String.duplicate("y", 900))
iex> {byte_size(line), :binary.referenced_byte_size(line)}
{100, 1001}
```

A part keeps the whole binary in memory for as long as you hold it. If you keep a small part of a large binary for long, copy it with `:binary.copy/1`. Parts of up to 64 bytes are always copied, as that takes no more memory than a reference.

Parts of the binaries in a `[[u8]]`, and those in a message, are copied. So are parts of a `move text: str`, which is a copy itself.

## Floats

- An `f32` is rounded to the nearest one, as `<<value::float-32>>` does. A value that would round to infinity raises.
- Erlang floats cannot be NaN or infinite. A result that contains one raises `ArithmeticError`.

## Integers

Arithmetic in Blood is checked: an overflow is a trap, not a wrong number. Blood's integer *conversions* are not. `x.to_u8()` wraps silently when the value does not fit, so limit it first.

## Functions that Elixir cannot call

The build skips them and says why, or fails if a `native` names one:

- generic functions, and methods such as `Point.norm` (a `native` can bind a method by name),
- parameters or results that are functions, arrays of fixed size, generic structs, refined strings, or an `Option` in an `Option`,
- `mut` parameters other than resources: return the changed value,
- parameters with views inside other types, such as `Vec<view str>`: use `Vec<str>`. Only `[[u8]]` is possible,
- more than one type in `fails`: put them into one enum,
- `needs { ... }`: see [what Blood code cannot do](safety.md#what-blood-code-cannot-do).

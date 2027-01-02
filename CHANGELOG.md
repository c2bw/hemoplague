# Changelog

Until 1.0, minor versions may change the API. Such changes are listed here.

## 0.1.8 (2027-01-02)

- An argument with both a resource and a type that contains itself is no longer refused for having too many levels. Before, that could happen with any value, depending on the thread.
- The typespec of types that contain each other, such as those of a syntax tree, has `term()` where one of them is inside another. Before, it listed every way from one to another, which could make the compiler take very long.
- With `:target` or `HEMOPLAGUE_TARGET`, precompiled libraries are those for that system. Before, they were those for the system of the build.
- `HEMOPLAGUE_TARGET` can name the system of the build itself without a C compiler in `CC`, also on Linux with glibc.
- Precompiled libraries are downloaded through the HTTP proxy in `HTTPS_PROXY` or `HTTP_PROXY`, except from hosts in `NO_PROXY`. Other kinds of proxies, such as SOCKS, are refused with a message.
- A wrong argument is no longer reported as having too many levels because a variant of an `:untagged` enum before it had.
- A module no longer compiles if it declares a `native` and defines a function with the same name and arity. Before, the native replaced the function, often silently.
- A damaged store of Blood in the cache no longer makes every build fail. Hemoplague then starts with an empty one.
- After a trap, a resource that the call only read can still be read if another parameter has `move`, such as `move text: str`. Before, it was lost.
- A call that is refused for too many levels never loses the resources in its arguments. Before, that could happen with a very large type.
- `max_steps` works for functions whose result has a part of a `str` argument beside other values.
- Jobs can send values of types that contain themselves from a deep recursion. If a message has NaN or too many levels, the trap says so.
- Directories with names such as `[app]` or `{a,b}` work as the place of a project or as `:source`. Before, old libraries stayed in `_build` of such a project.
- Code in `~B` gets the namespace `match_native` in a module such as `MyApp.Match`, as Blood does not allow its keywords there. `mix hemoplague.new` does the same.
- Functions called `when`, `module_info` or `__info__` are skipped with a note. Before, the module did not compile.
- Wrong values for `:raise`, `:namespace` and `:structs` are reported with their place.
- `mix hemoplague.doctor` leaves nothing in the cache, and an empty `HEMOPLAGUE_CACHE` is the same as none.

## 0.1.7 (2027-01-01)

- A `[u8]` in a result that is a part of a `[u8]` argument is no longer copied, also in lists, tuples, structs and enums. Elixir gets a part of the original binary, as from `binary_part/3`. Such a part keeps the whole binary in memory: use `:binary.copy/1` if you hold a small one for long. Parts of up to 64 bytes are still copied.
- `native :parse, max_steps: 1_000_000` ends a call with a `Hemoplague.TrapError` after that many steps, also in an endless loop or a recursion that would exhaust the stack.
- `schedule: {:dirty_cpu, above: 10_000}` uses a dirty scheduler only for calls with large arguments.
- The `ArgumentError` for a wrong value inside of an argument says where it is, such as `argument 1 of MyApp.Geo.area/1 at .points[3].x must be a float (f64)`.
- Lists for parameters such as `[f64]` and `[i32]` arrive up to 2.5 times as fast, and a trap no longer leaks them.
- Hemoplague builds on Alpine Linux with the package `gcompat`.
- `mix hemoplague.precompile` on a Mac builds for macOS 15 and later, also on a newer system.
- Two builds of a project at once, which Mix 1.17 allows, no longer fail.
- After a trap in a call that only read a resource, other calls can still read it. Before, it was lost. Resources with parts that readers can change still are, see the safety guide.
- In development and tests, a native writes a warning to the log when it has held a normal scheduler for more than a millisecond in three calls. `config :hemoplague, warn_slow: false` turns this off.
- An integer in a result that is too large for Erlang raises an `ArithmeticError`. Before, it became `nil`.
- A module that defines a function with the name and arity of a native that Hemoplague found no longer compiles. Before, the native replaced the function silently.
- Fields and functions may have names that are keywords of Blood, such as `match`. Types may be called `Map`, `Vec`, `Option` or `Result`.
- A struct with a resource may have fields called `v0` or `v1`.
- A function with a refined string or an unusual default value no longer keeps the whole module from compiling.
- Structs and enums can contain themselves, such as syntax trees, up to 64 levels.
- A parameter `str` is no longer copied: 1 MB arrives in 0.02 instead of 0.8 ms. A `view str` in a result that is a part of it is not copied either.
- Lists of numbers in results, in `Vec` parameters and inside of other types are converted in up to half the time. A call with a boolean takes a quarter of the time.
- A rebuild of a module after a change takes a third less time, as Blood's store is kept in the cache of the user.
- An `@spec` in the module takes the place of the generated one.
- Errors in `.blood` files name their place in the message, and the line of the `native` or module for editors. Before, editors showed the line of the Blood file in the Elixir file.
- Functions that start with a capital letter are listed with the way to bind them.
- Downloads of precompiled libraries need certificates only for `https`, and say so if the system has none.
- `Hemoplague.Job.cancel/1` no longer raises after the module was loaded again.
- The safety guide says how to enlarge the stack of dirty schedulers.

## 0.1.6 (2027-01-01)

- Supports Blood 0.0.29 and 0.0.30 as well as 0.0.28, 0.0.27, 0.0.26, 0.0.25 and 0.0.23.
- Blood 0.0.30 needs Clang 18 or later, or Apple Clang 17, to build for arm64.
- `mix hemoplague.precompile` builds Linux libraries that run on every x86-64 or arm64 processor. Until now they needed AVX2 on x86-64, or the dot product instructions on arm64, and could crash the VM without them. **Authors of precompiled packages should publish them again.**
- `config :hemoplague, cpu: ...` chooses the processor to build for, as the environment variable `BLOOD_CPU` does. A change of either now rebuilds the library.
- A `package.blood` that lists its `deps` before its `name` no longer takes the name of a dependency.

## 0.1.5 (2026-12-30)

- Supports Blood 0.0.27 and 0.0.28 as well as 0.0.26, 0.0.25 and 0.0.23.

## 0.1.4 (2026-12-28)

- Supports Blood 0.0.26 as well as 0.0.25 and 0.0.23.
- Blood packages can use the types of `beam` with Blood 0.0.26, which refuses packages that are not in `deps`. Hemoplague adds `beam` itself, so leave it out of `package.blood`.

## 0.1.3 (2026-12-27)

- Supports Blood 0.0.25 as well as 0.0.23. Blood 0.0.24 is left out, as it refuses some valid code.
- 32-bit ARM Linux no longer takes precompiled libraries for arm64, which it cannot load. It gets the error that there is none for its system.

## 0.1.2 (2026-12-25)

- Supports Blood 0.0.23, and no longer 0.0.22.
- Builds leave nothing in the new workspace cache of Blood, which would keep about 80 MB for each module.
- Warnings that Blood prints before its answer, such as one about the permissions of its cache, no longer break a build.

## 0.1.1 (2026-12-24)

- Parameters of type `[[u8]]` take a list of binaries without copying them. Until now only a `[u8]` was borrowed, and `[[u8]]` was refused.
- The error for a resource that contains a borrowed view, such as `[u8]`, says so.

## 0.1.0 (2026-12-24)

First version, for Blood 0.0.22 on Linux and macOS on Apple silicon.

- `use Hemoplague` builds NIFs from Blood sources during `mix compile`, and binds every public function with its documentation and typespec. `native` selects, renames and schedules functions.
- `beam.Pid`, `beam.Term`, `beam.Iodata` and integers of any size.
- `beam.Value`, a term that Blood code can look into.
- Typed messages to processes through a Blood service.
- `schedule: :thread` and `Hemoplague.Job` for work in the background, with cancellation.
- `raise: true`, Elixir exceptions as Blood errors, and enums without tags.
- `mix hemoplague.new`.
- Cross-compilation with `:target`, also for Alpine Linux.
- `~B` for Blood code in an Elixir file.
- Blood packages with dependencies as sources.
- Precompiled libraries: the option `:precompiled` and `mix hemoplague.precompile`.
- Integers, floats, booleans, strings, binaries, lists, maps, tuples, structs, enums, refined numbers, `Option` and `Result`.
- `fails` arrives as `{:error, reason}`.
- Resources: Blood structs with private fields live behind a reference, also inside lists, tuples, structs and enums. Any number of calls can read one at the same time.
- Blood traps raise `Hemoplague.TrapError`.
- `schedule: :dirty_cpu`.
- `mix hemoplague.doctor`.

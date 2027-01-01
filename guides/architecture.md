# Architecture

What we found out about Blood 0.0.23, 0.0.25, 0.0.26, 0.0.27, 0.0.28, 0.0.29 and 0.0.30, and the design that follows from it. Everything here was checked against the compiler and its source, not only its documentation.

## How it works

```text
lib/my_app/native.ex          native/math.blood
        |                            |
        v                            v
  options, natives <---- blood show: signatures, docs, types
        |
        +----> bindings.blood: exports, and conversion of terms
        |                            |
        v                            v  blood build --emit staticlib
      nif.c                libblood.a and exports.h
        |                            |
        +-------------+--------------+
                      v  cc -shared
      _build/<env>/lib/<app>/ebin/<Module>-<digest>.so
```

| File | Responsibility |
| --- | --- |
| `lib/hemoplague.ex` | The macros: options, declarations, loading |
| `library.ex`, `signature.ex` | What the Blood compiler says about the source; parsing its signatures |
| `native.ex`, `type.ex` | One bound function; the table of types |
| `codegen.ex` | Bound functions to Blood and C text |
| `toolchain.ex` | Finding compilers and headers |
| `builder.ex` | Running them; the digest; installing the library |
| `precompiled.ex` | Finding, checking and packing libraries that were built elsewhere |
| `priv/include/hemoplague.h` | Decoding scalars and raising, in C |
| `priv/include/hemoplague_terms.h`, `priv/blood/terms.blood` | Both sides of the conversion of other terms; resources |

Only the two exception modules are used at runtime.

## Findings about Blood

| Question | Finding |
| --- | --- |
| C ABI | `@export("name")` on a non-generic function without `fails`. Integers, floats and `bool` have their C types. `[u8]` is `(const uint8_t *, size_t)`. Slices cannot be returned. |
| Artifacts | `--emit cdylib` and `--emit staticlib` both work, and `--emit-header` writes the prototypes. |
| Several libraries in one process | `--rt-prefix` renames the public runtime functions. Each library has a runtime of its own. |
| Initialization | None needed. Threads register themselves at their first allocation. Library builds install no signal handlers. |
| Shutdown | None offered. A destructor stays registered with every thread that allocated. |
| Traps | Each export is a `setjmp` boundary. A trap jumps to it, returns zero and leaves a code and a message for the thread. **Live heap memory leaks.** |
| Owned values behind handles | `std.hot.box_*`, a table of 65,536 slots per library. A lease that traps never frees its slot. |
| Sharing between threads | Values have no hidden reference counts and are never copied on write, so several threads can read one. `std.sync.Shared` counts its owners atomically. The compiler refuses types that are not `Shareable`. |
| Stack | Recursion is not checked. Converting nested terms overflows a dirty scheduler above 419 levels with Blood 0.0.23, 479 with 0.0.25, 515 with 0.0.26 and 502 with 0.0.27 to 0.0.30, and above 143 with `optimize: 0`. |
| Permissions | A package without `ffi` cannot use C, `std.Unsafe` or a system service. |
| Metadata | `blood show --json --sig --docs 'math.*'` lists signatures, fields, variants and docs. It takes about two seconds for any source, as the compiler analyses its standard library each time. |
| Reproducibility | The same input gives the same bytes, in any directory. |
| Cross-compilation | `--target` exists for Linux, macOS and others. Used for Linux. |

## Decisions

**Direct NIFs.** Traps are recoverable and the runtime tolerates threads it did not create, so nothing forces the code into a separate process.

**C talks to the NIF API, and generated Blood walks the types.** Only C touches `enif_*` functions and pointers, in two headers of fixed helpers. A function of scalars and `[u8]` is called directly, with its real C types. For other types, generated Blood code builds and reads the values, and calls the helpers for each term. Blood's layout of structs and enums is therefore never guessed in C, and the Blood compiler checks every conversion.

**Views in a list are read from a slot in C.** Blood accepts `[u8]` from C, but not `[[u8]]`. For the latter, C writes the address and size of one binary at a time to a slot of the thread, and generated Blood reads it as a `[u8]` through `std.ffi.Ptr`. This relies on the layout of a slice, which Blood documents for `[[u8]]` as that of `struct iovec`. C has to own the slot: Blood does not know that a raw address borrows, and frees a buffer of its own before it is read.

**Signatures come from the compiler.** We ask it once per change of a source and keep the answer in `_build`. Parsing Blood ourselves would mean to follow a language that changes with every release.

**Resources live in `Shared` cells.** Blood hides the pointers of its values, so something on its side must own them. One slot for each value would limit a library to 65,536 resources. Instead, a slot holds a `std.SlotMap` of `std.sync.Shared` cells, and the resource in the VM knows its key. A read takes a share of the cell, which costs an atomic increment, and then works without any table. A call with `mut` or `move` takes the value out and may put it back. No user code runs while a table is in use, so a trap cannot block one. A reader that traps leaks its share of the cell: the others can go on reading, but nobody can take the value out again, which the resource then remembers. There are 32 tables for each type to keep threads apart.

**A read/write lock in C for each resource.** Blood has no lock that we could wait for without blocking a scheduler. With ours, `enif_schedule_nif` moves the wait to a dirty scheduler. Compared to one call at a time, 24 processes that each copied 1,000 strings from one resource took 6 instead of 118 µs per call. Very short reads of one resource by many processes became slower, 2.8 instead of 1.9 µs, as they compete for the lock itself.

**Resources inside other types are found first.** Generated code checks the whole argument and lists its resources before any lock is taken. So a wrong element at the end of a list leaves the resources before it alone, and all locks are taken together, in order.

**A limit for the depth of terms.** `beam.Value` is converted by recursion. The limit of 64 levels needs less than half of the smallest stack. Types that contain themselves are, too, and a level of a large one can need 8 KB. So their converters also measure the stack, and stop at 128 KB.

**Blood's store is kept between builds.** The compiler keeps what it knows about a module there, about 4 MB, and a rebuild after a change takes 2.8 instead of 4.4 seconds. The stores are in the cache of the user, or in `HEMOPLAGUE_CACHE`, as Blood refuses them inside of a checkout. Those that no build used for 30 days are deleted. Blood before 0.0.26 needs 80 MB for each, so those are not kept.

**Generated Blood exports.** We could ask users to write `@export`. Generating it instead has three benefits: sources stay free of boilerplate; the Blood compiler checks each export against the real function, so a wrong type cannot become an ABI mismatch; and the exports live in a package of their own, so the user's package needs no `ffi` permission.

**A static library linked into one `.so`.** One file to load and ship, with no search paths. Only `nif_init` is visible.

**Never unloaded.** See [safety](safety.md#loading-and-unloading). The library is linked with `-z nodelete`. As the system would then keep giving out the old library for the same file, each build has its own file name.

**The name is the cache.** It contains a digest of the generated code, the sources, the options, the compilers and Erlang. A library with the right name is up to date. `__mix_recompile__?/0` makes Mix compare it at each `mix compile`.

**Libraries live in `ebin`.** Rustler and Zigler use `priv`, but Mix links `_build/.../priv` to the `priv` of the source tree when there is one, so builds of all environments would write to the same place in the checkout. `ebin` is always in the build directory: `mix clean` removes it, and releases copy it.

**No Mix compiler to add.** Building in the macro, as Rustler and Zigler do, needs no change to `mix.exs`.

**Services instead of callbacks.** Blood code asks for what it needs from the VM with `needs`, and the generated package implements it. So a message has a Blood type that the compiler checks, the user's code still has no C access, and its own tests can put a different layer in the place of the VM. A `beam.Pid` is a raw term, and a false one would crash the VM. Its constructor needs `std.Unsafe`, which Blood refuses to packages without `ffi`.

**Jobs have a thread each.** A pool would let a few long jobs keep all others waiting. The limit is 1,024 at a time in each library. Arguments are copied to an environment of the job, and large binaries are shared.

**Parts of an argument are found by their address.** A `[u8]` in a result that lies inside of a `[u8]` argument becomes a sub-binary of it. Hemoplague compares addresses in C when it makes a binary, so Blood code needs no annotation and no offsets, and the same address always means the same bytes. Only the environment of the call may refer to its arguments, so messages get copies. Parts of up to 64 bytes are copied, as a reference takes about as much memory and would keep the argument alive. Splitting 20 MB into lines of 100 bytes takes 25 instead of 46 ms, and a part of 64 MB less than 1 µs instead of 14 ms.

**C reads lists of numbers.** A parameter like `[f64]` crosses the C interface as a pointer and a length. C fills one block from the list and frees it when the call ends, also after a trap. This takes one call from Blood into C less for each element: 13 instead of 33 ms for a million floats.

**Other results are copied.** We tried binaries that point into Blood's memory. They were slower up to 1 MB and only about 20% faster from 4 MB, which was not worth a second kind of memory to manage.

**Calls report their time.** A call on a normal scheduler tells the VM how much of its time slice it used. Functions of plain numbers do not, as reading the clock would double their time. Outside of production they still do, for the [warning](safety.md#schedulers) about slow natives, so measure small functions with `MIX_ENV=prod`.

**Permissions are decided in the generated package.** If the source is a Blood package, its own manifest is used, with `beam` added to `deps` if the code uses it, as `blood pkg lock` would refuse a manifest that names it. It cannot widen anything, because the generated package depends on it with `caps: []` and without `allow_ffi`, and Blood checks that chain. Since 0.0.26 a package must list every package whose types it uses, so the generated one lists all that are in `package.lock`, also with `caps: []`.

**Inline code becomes a file.** It is padded with blank lines, so that line numbers fit the Elixir file, and named after it with `.blood` added.

**Precompiled libraries carry their signatures.** Without the Blood compiler nobody can ask about the source, so an artifact holds the answer beside the library. The digest of the source decides whether it may be used, which makes a stale one impossible instead of unlikely.

**macOS.** The linker has no `nodelete`, so the library opens itself once more when it loads and never closes that handle. The tests in CI load and call such libraries. They do not cover unloading on macOS, as that test reads `/proc`.

**Exact Blood versions.** The trap functions and the command line are not stable, and a wrong guess about either would be unsafe. So only versions that pass all tests are accepted.

## Not done yet

Running code in a separate process.

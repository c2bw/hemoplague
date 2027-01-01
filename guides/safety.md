# Safety

A NIF runs inside the VM. If it crashes, every process on that node is gone. This guide says what Hemoplague protects against, and what it does not.

## What is recovered

| Event | Result |
| --- | --- |
| Wrong type or value of an argument | `ArgumentError` with the place, such as `at .points[3].x`, before your code runs |
| Integer overflow, division by zero, index out of bounds, failed `assert`, `requires` or `ensures` | `Hemoplague.TrapError` |
| An allocation that the system refuses | `Hemoplague.TrapError` with the kind `:arena_out_of_memory` |
| NaN or infinity as a result | `ArithmeticError` |
| More than 1,024 jobs at a time in a library | `SystemLimitError` |
| The library is missing or does not load | `Hemoplague.LoadError` at the call |

Blood's runtime itself recovers from a trap. Each exported function is a boundary: a trap jumps to it and leaves a code and message for the calling thread. The library stays usable.

## What a trap costs

A trap is for bugs. Use `fails` for errors that you expect: it cleans up, costs nothing and arrives as `{:error, reason}`.

- **Memory leaks.** Blood does not free what the call had allocated when it trapped, including converted arguments. We measured this without the VM, too. A function of numbers, `[u8]` and lists of numbers such as `[f64]` that allocates nothing loses nothing. One that got 10 KB as a `Vec` loses more than 10 KB, every time.
- **Resources that the call could change are lost**, as they may be half changed. If a parameter with `mut` or `move` is a resource, or if resources are inside a list or another type, all resources of the call are gone. Later calls with them raise `ArgumentError`. The memory that they held leaks.
- **Resources that the call only read can still be read**, by any number of calls. Calls that want to change or consume them, or that get them inside a list or another type, raise `ArgumentError`, because the call that trapped never gives its share back. For the same reason the memory leaks once the last reference is gone. Build a new resource when you can. Calls that were reading at the same time finish normally.

  This needs a value that readers cannot change. Hemoplague knows that of numbers, `bool`, `char`, `str`, `Vec`, `Option`, `Map`, `Result`, `BigInt`, the types of `beam`, and your own structs and enums of these. A resource that contains anything else, at any depth, is lost after every trap: types of `std.sync`, functions, generic structs, and other types of the standard library such as `std.Set`.

## What is not recovered

These end the VM, and no `rescue` helps:

- **Exhausting the stack.** Blood does not check its depth. In our test, 100,000 nested calls of a small function crashed the VM, on normal and dirty schedulers. A dirty scheduler has a stack of only 320 KB by default. Do not recurse to a depth that depends on input; use a loop. A `beam.Value` from Elixir has at most 64 levels, so recursion over one is fine if each step needs little of the stack.

  If you cannot avoid deep recursion, give it more room. The flag `+sssdcpu 8192` of Erlang, in `vm.args` or `ELIXIR_ERL_OPTIONS`, raises the stack of each dirty CPU scheduler from 320 KB to 64 MB, and `schedule: :thread` has 8 MB without a flag. In our test, a small function that crashed a dirty scheduler at 20,000 nested calls then ran with 1,000,000 on the larger stack, and with 200,000 on a thread. This moves the limit and does not remove it.
- **Traps that Blood marks as fatal**, when its runtime finds its own state corrupt. The VM exits with status 101.
- **Bugs in the Blood compiler or runtime.** Both are pre-alpha.
- **The kernel's out-of-memory killer.** Linux often grants memory that it does not have, so a large allocation may succeed and kill the VM later.

An endless loop does not crash anything, but it occupies a scheduler thread forever. Killing the process that made the call does not stop it. Code that can run for long should ask `beam.Vm.cancelled()` in its loops and return.

For both problems, `native :parse, max_steps: 10_000_000` sets a limit. Blood counts the small operations of the call, and a `Hemoplague.TrapError` of the kind `:step_budget_exceeded` ends it when they are used up. With a limit that is low enough, a recursion ends before the stack does. Some 10 to 30 steps are one round of a short loop, so try the limit with your largest input. It costs a few percent of time, and [as much memory as any trap](#what-a-trap-costs).

If you cannot accept these risks, run the code in another OS process, for example behind a Port. Hemoplague does not do this for you yet.

## What Blood code cannot do

Your sources are compiled as a package without Blood's `ffi` permission. The Blood compiler refuses code in them that uses

- files, the network, the clock, the environment or processes,
- threads and tasks,
- C functions,
- `std.Unsafe` and raw pointers.

A native can only compute a result from its arguments and change the resources among them. This rests on the checks of the Blood compiler. It is a guard against mistakes, not a sandbox for hostile code.

## Memory

- A `[u8]` argument is borrowed for one call, and so are the binaries of a `[[u8]]`. No pointer to them is kept, and the Blood compiler refuses a resource that contains such a view.
- A result can be a part of a `[u8]` argument without a copy. It then keeps the whole binary in memory, as a part from `binary_part/3` does, see [types](types.md#parts-of-an-argument).
- All other arguments and results are copied, see [types](types.md#what-is-copied).
- A resource is freed by the process whose garbage collection finds the last reference gone, on its scheduler. Freeing a large structure takes time. A small reference can hold much memory that the garbage collector does not see, so consume large resources with `move` when you are done.
- Each scheduler thread keeps a block of scratch memory for later calls into the same library, and frees it when the thread exits.
- Memory that Blood allocates comes from `malloc`. It does not appear in `:erlang.memory/0`.

## Schedulers

A NIF on a normal scheduler blocks all other processes there until it returns. Keep such calls below a millisecond. Give everything else, including all work that grows with its input, `schedule: :dirty_cpu`.

A dirty call costs a few microseconds more, 4 instead of 0.4 for a small function on our machine. There are as many dirty CPU schedulers as processors, so long calls can still make each other wait. There is no `:dirty_io`, as Blood code cannot do I/O here.

If most calls are small, `schedule: {:dirty_cpu, above: 10_000}` saves them this time: only calls whose arguments have more bytes and elements than that move to a dirty scheduler. Measure to find the size that takes about a millisecond.

In development and tests, a native that has held a normal scheduler for more than a millisecond in three calls says so in the log, once. See `:warn_slow` in the configuration of `Hemoplague`.

`schedule: :thread` keeps schedulers free altogether. Each call gets a thread with a stack of 8 MB. The operating system then shares the processors between those threads and the VM, so many busy jobs slow down everything. A job that uses a resource keeps its lock until it ends. Stopping the VM does not wait for jobs.

## Concurrency and state

Natives may be called from any number of processes at once. The only global state of Hemoplague's own code that changes after loading is the number of running jobs. Blood's runtime keeps its state per thread, separately for each library, and the tables of resources.

Each resource has a read/write lock. Any number of calls that only read it run at the same time. A call that changes or consumes it (`mut`, `move`) gets it alone, and so does one that finds it inside another type, such as a list. Reading together is sound because a parameter without `mut` cannot change the value, and because Blood checks that a resource contains nothing that threads cannot share.

A call that has to wait moves to a dirty scheduler first. A waiting writer goes before later readers. Calls with several resources lock them in a fixed order and cannot deadlock. Long calls that change one resource occupy dirty schedulers with those that wait for it: put a process in front of a resource that is changed all the time.

## Loading and unloading

Blood needs no initialization, and Hemoplague never calls a shutdown function. The runtime registers a destructor with each thread that allocates, so unloading the library would crash the VM when such a thread exits. We reproduced this. Libraries are therefore linked so that the system never unloads them. A module can be reloaded or purged, but each *changed* version that you load stays in memory, about 0.3 MB, until the VM stops. This matters only for long development sessions and hot upgrades.

defmodule Hemoplague.TrapError do
  @moduledoc """
  Raised when Blood code traps, for example on an integer overflow.

  A trap ends one call, and the library stays usable. Memory that the call had allocated at that
  point is lost, and so are the resources that it could change. Resources that it only read can
  still be read. Use `fails` in Blood for errors that you expect.

  Fields:

    * `:kind` - what went wrong: `:integer_overflow`, `:division_by_zero`, `:bounds_check`,
      `:shift_out_of_bounds`, `:assertion_failed`, `:requires_violation`, `:ensures_violation`,
      `:arena_out_of_memory` and so on, or `:unknown` for a code that this version does not know
    * `:code` - Blood's number for the kind
    * `:function` - the native that was called, such as `"MyApp.Native.divide/2"`
    * `:detail` - Blood's own message, with the place in the source
  """

  defexception [:kind, :code, :function, :detail]

  @type t :: %__MODULE__{
          kind: atom(),
          code: pos_integer(),
          function: String.t(),
          detail: binary()
        }

  # Blood cuts its message at 1 KiB, which can split a character.
  @impl true
  def message(error) do
    detail = error.detail |> String.replace_invalid() |> String.replace_prefix("trap: ", "")
    "#{error.function} trapped: #{detail}"
  end
end

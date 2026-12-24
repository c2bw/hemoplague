defmodule Hemoplague.LoadError do
  @moduledoc """
  Raised when a native is called but its library could not be loaded.

  The message contains the reason from the VM, such as a missing file or symbol.
  """

  defexception [:module, :reason]

  @type t :: %__MODULE__{module: module(), reason: String.t()}

  @doc false
  def new(module, result) do
    reason =
      case result do
        {:error, {kind, text}} -> "#{kind}: #{text}"
        :ok -> "loading failed at first and works now. Try again"
      end

    %__MODULE__{module: module, reason: reason}
  end

  @impl true
  def message(error),
    do: "the native library of #{inspect(error.module)} could not be loaded. #{error.reason}"
end

defmodule Hemoplague.Job do
  @moduledoc """
  A native that runs on a thread of its own, because of `schedule: :thread`.

  The process that started the job gets one message when it ends, `{ref, {:ok, result}}` or
  `{ref, {:error, reason}}`. Receive it yourself, for example in `c:GenServer.handle_info/2`, or
  use `await/2` or `yield/2`.

  The reason is what the native would raise: an exception, or another term. A result such as
  `{:error, :not_found}` that the native would return is inside of `:ok`.

  Blood code cannot be interrupted. It can ask `beam.Vm.cancelled()` whether to go on, which is true
  after `cancel/1` and after the process that started the job has ended.
  """

  @enforce_keys [:module, :ref]
  defstruct @enforce_keys

  @type t :: %__MODULE__{module: module(), ref: reference()}

  @doc """
  Waits for the end of the job, and returns its result or raises its error.

  After `timeout` milliseconds, it cancels the job and exits, like `Task.await/2`.
  """
  @spec await(t(), timeout()) :: term()
  def await(%__MODULE__{} = job, timeout \\ 5000) do
    case yield(job, timeout) do
      {:ok, result} ->
        result

      {:error, %{__exception__: true} = exception} ->
        raise exception

      {:error, reason} ->
        :erlang.error(reason)

      nil ->
        cancel(job)
        exit({:timeout, {__MODULE__, :await, [job, timeout]}})
    end
  end

  @doc "Waits up to `timeout` milliseconds. Returns nil if the job still runs."
  @spec yield(t(), timeout()) :: {:ok, term()} | {:error, term()} | nil
  def yield(%__MODULE__{ref: ref}, timeout \\ 5000) do
    receive do
      {^ref, outcome} -> outcome
    after
      timeout -> nil
    end
  end

  @doc """
  Asks the job to end early.

  Returns at once. Its message still comes, whenever the Blood code ends.
  """
  @spec cancel(t()) :: :ok
  def cancel(%__MODULE__{module: module, ref: ref}) do
    module.__hemoplague_cancel__(ref)
  rescue
    # The module was loaded again, or is gone. Its old library ends the job as it likes.
    _ in [ArgumentError, UndefinedFunctionError, Hemoplague.LoadError] -> :ok
  end
end

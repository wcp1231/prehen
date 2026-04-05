defmodule Prehen.LLM.Gateway do
  @moduledoc false

  alias Prehen.LLM.FallbackPolicy

  @spec dispatch([map()], map(), keyword()) :: {:ok, map(), map()} | {:error, map() | term()}
  def dispatch(attempts, payload, opts \\ []) when is_list(attempts) and is_map(payload) do
    adapter = Keyword.fetch!(opts, :adapter)

    case attempts do
      [] -> {:error, :no_attempts}
      _ -> do_dispatch(attempts, payload, adapter, 0, [])
    end
  end

  defp do_dispatch([attempt | rest], payload, adapter, attempt_index, errors) do
    case invoke_adapter(adapter, attempt, payload) do
      {:ok, response} ->
        {:ok, response,
         %{attempt_index: attempt_index, attempt: attempt, errors: Enum.reverse(errors)}}

      {:error, reason} ->
        entry = %{attempt: attempt, attempt_index: attempt_index, reason: reason}

        if rest != [] and FallbackPolicy.retryable?(reason) do
          do_dispatch(rest, payload, adapter, attempt_index + 1, [entry | errors])
        else
          {:error,
           %{
             attempt: attempt,
             attempt_index: attempt_index,
             reason: reason,
             errors: Enum.reverse([entry | errors])
           }}
        end
    end
  end

  defp invoke_adapter(adapter, attempt, payload) when is_function(adapter, 2),
    do: adapter.(attempt, payload)

  defp invoke_adapter(adapter, attempt, _payload) when is_function(adapter, 1),
    do: adapter.(attempt)
end

defmodule Prehen.Providers.Adapter do
  @moduledoc false

  alias Prehen.LLM.Provider

  @callback chat_completion(Provider.t(), map(), map()) :: {:ok, map()} | {:error, term()}
end

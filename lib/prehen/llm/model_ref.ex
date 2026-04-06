defmodule Prehen.LLM.ModelRef do
  @moduledoc false

  @spec parse(term()) ::
          {:ok, {:provider_model, String.t(), String.t()} | {:route, String.t()}}
          | {:error, :invalid_model_ref}
  def parse(value) when is_binary(value) do
    case String.split(String.trim(value), "/") do
      [provider, model] when provider != "" and model != "" ->
        if provider == "prehen" do
          {:ok, {:route, model}}
        else
          {:ok, {:provider_model, provider, model}}
        end

      _other ->
        {:error, :invalid_model_ref}
    end
  end

  def parse(_value), do: {:error, :invalid_model_ref}
end

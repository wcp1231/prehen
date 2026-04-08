defmodule Prehen.RuntimeConfig do
  @moduledoc false

  alias Prehen.Agents.Wrappers.PiCodingAgent

  @spec build_implementation(String.t(), map()) ::
          {:ok, map()} | {:error, {:launch_config_invalid, term()}}
  def build_implementation("pi", attrs) when is_map(attrs) do
    cond do
      Map.has_key?(attrs, "args") and not is_nil(Map.get(attrs, "args")) ->
        {:error, {:launch_config_invalid, :unsupported_args}}

      Map.has_key?(attrs, :args) and not is_nil(Map.get(attrs, :args)) ->
        {:error, {:launch_config_invalid, :unsupported_args}}

      true ->
        {:ok,
         %{
           name: "pi_coding_agent",
           command: normalize_optional_string(Map.get(attrs, "command") || Map.get(attrs, :command)) ||
             "pi",
           args: [],
           env: normalize_env(Map.get(attrs, "env") || Map.get(attrs, :env)),
           wrapper: PiCodingAgent
         }}
    end
  end

  def build_implementation(runtime, _attrs) do
    {:error, {:launch_config_invalid, {:unsupported_runtime, runtime}}}
  end

  defp normalize_env(env) when is_map(env) do
    Map.new(env, fn {key, value} ->
      {to_string(key), to_string(value)}
    end)
  end

  defp normalize_env(_env), do: %{}

  defp normalize_optional_string(nil), do: nil

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(value) when is_atom(value), do: to_string(value)
  defp normalize_optional_string(_value), do: nil
end

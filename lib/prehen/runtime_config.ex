defmodule Prehen.RuntimeConfig do
  @moduledoc false

  alias Prehen.Agents.Wrappers.PiCodingAgent

  @spec build_implementation(String.t(), map()) ::
          {:ok, map()} | {:error, {:launch_config_invalid, term()}}
  def build_implementation("pi", attrs) when is_map(attrs) do
    with {:ok, command, env} <- normalize_user_runtime("pi", attrs) do
      {:ok,
       %{
         name: "pi_coding_agent",
         transport: :stdio,
         command: command,
         args: [],
         env: env,
         opts: %{},
         wrapper: PiCodingAgent
       }}
    end
  end

  def build_implementation(runtime, _attrs) do
    {:error, {:launch_config_invalid, {:unsupported_runtime, runtime}}}
  end

  @spec normalize_user_runtime(String.t(), map()) ::
          {:ok, String.t(), map()} | {:error, {:launch_config_invalid, term()}}
  def normalize_user_runtime("pi", attrs) when is_map(attrs) do
    with :ok <- reject_runtime_args(attrs),
         {:ok, command} <- command(attrs) do
      {:ok, command, normalize_env(Map.get(attrs, "env") || Map.get(attrs, :env))}
    end
  end

  def normalize_user_runtime(runtime, _attrs) do
    {:error, {:launch_config_invalid, {:unsupported_runtime, runtime}}}
  end

  defp normalize_env(env) when is_map(env) do
    Map.new(env, fn {key, value} ->
      {to_string(key), to_string(value)}
    end)
  end

  defp normalize_env(_env), do: %{}

  defp reject_runtime_args(attrs) do
    if runtime_args_present?(attrs) do
      {:error, {:launch_config_invalid, :unsupported_args}}
    else
      :ok
    end
  end

  defp command(attrs) do
    case normalize_optional_string(Map.get(attrs, "command") || Map.get(attrs, :command)) do
      nil -> {:error, {:launch_config_invalid, :missing_command}}
      command -> {:ok, command}
    end
  end

  defp runtime_args_present?(attrs) do
    Map.has_key?(attrs, "args") or Map.has_key?(attrs, :args)
  end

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

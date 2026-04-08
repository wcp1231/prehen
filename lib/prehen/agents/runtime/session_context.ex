defmodule Prehen.Agents.Runtime.SessionContext do
  @moduledoc false

  alias Prehen.Agents.SessionConfig

  @enforce_keys [:agent_id, :runtime_id, :session_id, :session_dir, :workspace]
  defstruct [
    :agent_id,
    :runtime_id,
    :session_id,
    :session_dir,
    :workspace,
    :model,
    :system_prompt,
    :mcp_url,
    :mcp_token,
    :auth
  ]

  @type t :: %__MODULE__{
          agent_id: String.t(),
          runtime_id: String.t(),
          session_id: String.t(),
          session_dir: String.t(),
          workspace: String.t(),
          model: String.t() | nil,
          system_prompt: String.t() | nil,
          mcp_url: String.t() | nil,
          mcp_token: String.t() | nil,
          auth: map() | nil
        }

  @spec new(map() | keyword()) :: {:ok, t()} | {:error, map()}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    with {:ok, agent_id} <- required_string(attrs, [:agent_id]),
         {:ok, runtime_id} <- required_string(attrs, [:runtime_id]),
         {:ok, session_id} <- required_string(attrs, [:session_id]),
         {:ok, session_dir} <- required_absolute_path(attrs, [:session_dir]),
         {:ok, workspace} <- required_absolute_path(attrs, [:workspace]) do
      {:ok,
       %__MODULE__{
         agent_id: agent_id,
         runtime_id: runtime_id,
         session_id: session_id,
         session_dir: session_dir,
         workspace: workspace,
         model: optional_string(attrs, [:model]),
         system_prompt: optional_string(attrs, [:system_prompt]),
         mcp_url: optional_string(attrs, [:mcp_url]),
         mcp_token: optional_string(attrs, [:mcp_token]),
         auth: optional_map(attrs, [:auth])
       }}
    end
  end

  def new(_attrs), do: {:error, %{reason: :capability_failed, detail: %{field: :session_context}}}

  @spec from_session_config(SessionConfig.t() | map()) :: {:ok, t()} | {:error, map()}
  def from_session_config(%SessionConfig{} = session_config) do
    new(%{
      agent_id: session_config.profile_name,
      runtime_id: session_config.runtime_id || implementation_name(session_config.implementation),
      session_id: session_config.session_id,
      session_dir: session_config.session_dir,
      workspace: session_config.workspace,
      model: session_config.model,
      system_prompt: session_config.system_prompt,
      mcp_url: Map.get(session_config, :mcp_url),
      mcp_token: Map.get(session_config, :mcp_token),
      auth: Map.get(session_config, :auth)
    })
  end

  def from_session_config(session_config) when is_map(session_config), do: new(session_config)

  defp required_string(attrs, keys) when is_list(keys) do
    case first_present(attrs, keys) do
      nil -> missing_error(List.first(keys))
      value -> {:ok, value}
    end
  end

  defp required_absolute_path(attrs, keys) when is_list(keys) do
    case first_present(attrs, keys) do
      nil ->
        missing_path_error(List.first(keys))

      value ->
        case Path.type(value) do
          :absolute -> {:ok, value}
          _ -> missing_path_error(List.first(keys))
        end
    end
  end

  defp optional_string(attrs, keys) when is_list(keys) do
    case first_present(attrs, keys) do
      nil -> nil
      value -> value
    end
  end

  defp optional_map(attrs, keys) when is_list(keys) do
    Enum.find_value(keys, fn key ->
      case fetch_attr(attrs, key) do
        value when is_map(value) -> value
        _ -> nil
      end
    end)
  end

  defp first_present(attrs, keys) do
    Enum.find_value(keys, fn key ->
      attrs
      |> fetch_attr(key)
      |> normalize_string_value()
    end)
  end

  defp fetch_attr(attrs, key) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end

  defp normalize_string_value(nil), do: nil

  defp normalize_string_value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_string_value(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_string_value(_value), do: nil

  defp implementation_name(%{name: name}), do: normalize_string_value(name)
  defp implementation_name(_implementation), do: nil

  defp missing_error(field),
    do: {:error, %{reason: :capability_failed, detail: %{field: field}}}

  defp missing_path_error(:workspace),
    do: {:error, %{reason: :capability_failed, detail: :missing_workspace}}

  defp missing_path_error(:session_dir),
    do: {:error, %{reason: :capability_failed, detail: :missing_session_dir}}

  defp missing_path_error(field),
    do: {:error, %{reason: :capability_failed, detail: %{field: field}}}
end

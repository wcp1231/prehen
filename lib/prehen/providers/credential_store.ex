defmodule Prehen.Providers.CredentialStore do
  @moduledoc false

  @spec put(String.t(), String.t(), map()) :: :ok | {:error, term()}
  def put(root, auth_ref, %{type: "api_key", api_key: api_key})
      when is_binary(root) and is_binary(auth_ref) and is_binary(api_key) and api_key != "" do
    path = credential_path(root, auth_ref)

    with :ok <- validate_auth_ref(auth_ref),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, Jason.encode!(%{type: "api_key", api_key: api_key})) do
      :ok
    end
  end

  def put(_root, _auth_ref, _credential), do: {:error, :invalid_credential}

  @spec fetch(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def fetch(root, auth_ref) when is_binary(root) and is_binary(auth_ref) do
    path = credential_path(root, auth_ref)

    with :ok <- validate_auth_ref(auth_ref),
         {:ok, body} <- File.read(path),
         {:ok, decoded} <- Jason.decode(body),
         {:ok, credential} <- normalize_credential(decoded) do
      {:ok, credential}
    else
      {:error, :enoent} -> {:error, :not_found}
      {:error, %Jason.DecodeError{}} -> {:error, :invalid_credentials}
      {:error, reason} -> {:error, reason}
    end
  end

  def fetch(_root, _auth_ref), do: {:error, :invalid_credentials}

  @spec status(String.t(), String.t()) :: :configured | :missing | :invalid
  def status(root, auth_ref) do
    case fetch(root, auth_ref) do
      {:ok, %{type: "api_key", api_key: api_key}} when is_binary(api_key) and api_key != "" ->
        :configured

      {:error, :not_found} ->
        :missing

      _ ->
        :invalid
    end
  end

  @spec ensure_root(String.t()) :: :ok | {:error, term()}
  def ensure_root(root) when is_binary(root), do: File.mkdir_p(Path.join(root, "providers"))
  def ensure_root(_root), do: {:error, :invalid_root}

  @spec delete(String.t(), String.t()) :: :ok | {:error, term()}
  def delete(root, auth_ref) when is_binary(root) and is_binary(auth_ref) do
    path = credential_path(root, auth_ref)

    with :ok <- validate_auth_ref(auth_ref) do
      case File.rm(path) do
        :ok ->
          maybe_remove_provider_dir(path)

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def delete(_root, _auth_ref), do: {:error, :invalid_auth_ref}

  defp credential_path(root, auth_ref) do
    Path.join([root, "providers", auth_ref, "credentials.json"])
  end

  defp maybe_remove_provider_dir(path) do
    provider_dir = Path.dirname(path)

    case File.ls(provider_dir) do
      {:ok, []} ->
        case File.rmdir(provider_dir) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, _reason} -> :ok
        end

      _other ->
        :ok
    end
  end

  defp normalize_credential(%{"type" => "api_key", "api_key" => api_key})
       when is_binary(api_key) and api_key != "" do
    {:ok, %{type: "api_key", api_key: api_key}}
  end

  defp normalize_credential(_decoded), do: {:error, :invalid_credentials}

  defp validate_auth_ref(auth_ref) when is_binary(auth_ref) do
    trimmed = String.trim(auth_ref)

    cond do
      trimmed == "" ->
        {:error, :invalid_auth_ref}

      trimmed != Path.basename(trimmed) ->
        {:error, :invalid_auth_ref}

      String.contains?(trimmed, "/") or String.contains?(trimmed, "\\") ->
        {:error, :invalid_auth_ref}

      true ->
        :ok
    end
  end
end

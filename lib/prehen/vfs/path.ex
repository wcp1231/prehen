defmodule Prehen.VFS.Path do
  @moduledoc false

  @spec resolve(String.t(), String.t()) :: {:ok, String.t()} | {:error, :invalid_path}
  def resolve(path, cwd) when is_binary(path) and is_binary(cwd) do
    candidate =
      if String.starts_with?(path, "/") do
        path
      else
        Path.join(cwd, path)
      end

    with {:ok, segments} <- normalize(candidate) do
      resolved = "/" <> Enum.join(segments, "/")

      if canonical?(resolved) do
        {:ok, resolved}
      else
        {:error, :invalid_path}
      end
    end
  end

  def resolve(_path, _cwd), do: {:error, :invalid_path}

  defp normalize(path) do
    path
    |> String.split("/", trim: true)
    |> Enum.reduce_while([], fn
      ".", acc ->
        {:cont, acc}

      "..", [] ->
        {:halt, {:error, :invalid_path}}

      "..", _acc ->
        {:halt, {:error, :invalid_path}}

      segment, acc when segment != "" ->
        {:cont, [segment | acc]}
    end)
    |> case do
      {:error, :invalid_path} -> {:error, :invalid_path}
      segments -> {:ok, Enum.reverse(segments)}
    end
  end

  defp canonical?(path) do
    path == "/workspace" or path == "/tmp" or String.starts_with?(path, "/workspace/") or
      String.starts_with?(path, "/tmp/") or String.starts_with?(path, "/mounts/")
  end
end

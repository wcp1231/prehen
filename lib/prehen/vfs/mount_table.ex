defmodule Prehen.VFS.MountTable do
  @moduledoc false

  alias Prehen.Agents.Profile
  alias Prehen.VFS.Layout
  alias Prehen.VFS.Mount
  alias Prehen.VFS.Path

  defstruct [:cwd, :home, :tmp_dir, :mounts, :layout]

  @type t :: %__MODULE__{
          cwd: String.t(),
          home: String.t(),
          tmp_dir: String.t(),
          mounts: map(),
          layout: Layout.t()
        }

  @spec empty() :: t()
  def empty do
    layout = Layout.build(nil)

    %__MODULE__{
      cwd: layout.cwd,
      home: layout.home,
      tmp_dir: layout.tmp_dir,
      mounts: %{},
      layout: layout
    }
  end

  @spec build(map() | struct(), map()) :: {:ok, t()} | {:error, term()}
  def build(profile, global_mounts) when is_map(global_mounts) do
    layout = Layout.build(Profile.id(profile))

    with {:ok, mounts} <- resolve_mounts(profile, global_mounts, layout) do
      {:ok,
       %__MODULE__{
         cwd: layout.cwd,
         home: layout.home,
         tmp_dir: layout.tmp_dir,
         mounts: mounts,
         layout: layout
       }}
    end
  end

  def build(_profile, _global_mounts), do: {:error, :invalid_mount_table}

  @spec resolve_path(t(), String.t()) :: {:ok, Mount.t(), String.t()} | {:error, term()}
  def resolve_path(%__MODULE__{} = table, input_path) when is_binary(input_path) do
    with {:ok, path} <- Path.resolve(input_path, table.cwd),
         {:ok, mount} <- find_mount(table, path) do
      {:ok, mount, mount_suffix(mount.target, path)}
    end
  end

  def resolve_path(_table, _input_path), do: {:error, :invalid_path}

  defp resolve_mounts(profile, global_mounts, layout) do
    workspace_dir = profile_workspace_dir(profile) || layout.cwd

    with {:ok, profile_mounts} <- resolve_profile_mounts(profile, global_mounts) do
      profile_id = Profile.id(profile) || "default"

      {:ok,
       %{
         layout.cwd => Mount.workspace(profile_id, workspace_dir),
         layout.tmp_dir => Mount.tmp(profile_id)
       }
       |> Map.merge(profile_mounts)}
    end
  end

  defp resolve_profile_mounts(profile, global_mounts) do
    Enum.reduce_while(profile_mounts(profile), {:ok, %{}}, fn mount, {:ok, acc} ->
      case Mount.from_entry(mount, global_mounts) do
        {:ok, %Mount{target: target} = resolved_mount} when is_binary(target) and target != "" ->
          if valid_profile_target?(target) do
            {:cont, {:ok, Map.put(acc, target, resolved_mount)}}
          else
            {:halt, {:error, :invalid_mount_target}}
          end

        {:ok, %Mount{target: _target}} ->
          {:halt, {:error, :invalid_mount_target}}

        {:ok, %Mount{}} ->
          {:halt, {:error, :invalid_mount}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, mounts} -> {:ok, mounts}
      {:error, _reason} = error -> error
    end
  end

  defp valid_profile_target?(target) when is_binary(target) do
    String.starts_with?(target, "/mounts/") and target != "/mounts/"
  end

  defp valid_profile_target?(_target), do: false

  defp profile_mounts(%{mounts: mounts}) when is_list(mounts), do: mounts
  defp profile_mounts(%{metadata: %{mounts: mounts}}) when is_list(mounts), do: mounts
  defp profile_mounts(%{"mounts" => mounts}) when is_list(mounts), do: mounts
  defp profile_mounts(%{"metadata" => %{"mounts" => mounts}}) when is_list(mounts), do: mounts
  defp profile_mounts(_profile), do: []

  defp profile_workspace_dir(%{workspace_dir: workspace_dir}) when is_binary(workspace_dir),
    do: workspace_dir

  defp profile_workspace_dir(%{"workspace_dir" => workspace_dir}) when is_binary(workspace_dir),
    do: workspace_dir

  defp profile_workspace_dir(_profile), do: nil

  defp find_mount(%__MODULE__{mounts: mounts}, path) do
    mounts
    |> Enum.sort_by(fn {target, _mount} -> String.length(target) end, :desc)
    |> Enum.find_value({:error, :not_found}, fn {target, mount} ->
      if path == target or String.starts_with?(path, target <> "/") do
        {:ok, mount}
      end
    end)
  end

  defp mount_suffix(target, path) do
    suffix = String.replace_prefix(path, target, "")
    String.trim_leading(suffix, "/")
  end
end

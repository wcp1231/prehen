defmodule Prehen.VFS.Mount do
  @moduledoc false

  defstruct [:id, :type, :target, :source, :access]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          type: atom() | nil,
          target: String.t() | nil,
          source: String.t() | nil,
          access: atom() | nil
        }

  @spec from_entry(map(), map() | nil) :: {:ok, t()} | {:error, term()}
  def from_entry(entry, global_mounts \\ %{}) when is_map(entry) and is_map(global_mounts) do
    case mount_ref(entry) do
      nil ->
        {:ok, normalize_mount(entry)}

      ref ->
        case Map.get(global_mounts, ref) do
          nil -> {:error, {:missing_mount_ref, ref}}
          referenced when is_map(referenced) ->
            referenced_mount = normalize_mount(referenced)
            {:ok, %{referenced_mount | target: mount_attr(entry, :target)}}

          _other ->
            {:error, :invalid_mount}
        end
    end
  end

  @spec workspace(String.t(), String.t()) :: t()
  def workspace(profile_id, workspace_dir) do
    %__MODULE__{
      id: "workspace:#{profile_id}",
      type: :local,
      target: "/workspace",
      source: workspace_dir,
      access: :read_write
    }
  end

  @spec tmp(String.t()) :: t()
  def tmp(profile_id) do
    %__MODULE__{
      id: "tmp:#{profile_id}",
      type: :local,
      target: "/tmp",
      source: Path.join(System.tmp_dir!(), "prehen_sessions/#{profile_id}"),
      access: :read_write
    }
  end

  defp mount_ref(%{ref: ref}) when is_binary(ref), do: ref
  defp mount_ref(%{"ref" => ref}) when is_binary(ref), do: ref
  defp mount_ref(_mount), do: nil

  defp normalize_mount(mount) when is_map(mount) do
    %__MODULE__{
      id: mount_attr(mount, :id),
      type: mount_type(mount),
      target: mount_attr(mount, :target),
      source: mount_attr(mount, :source),
      access: mount_access(mount)
    }
  end

  defp mount_attr(mount, key) do
    value =
      case Map.fetch(mount, key) do
        {:ok, value} -> value
        :error -> Map.get(mount, Atom.to_string(key))
      end

    normalize_string(value)
  end

  defp mount_type(mount) do
    mount
    |> mount_attr(:type)
    |> normalize_atom()
  end

  defp mount_access(mount) do
    mount
    |> mount_attr(:access)
    |> normalize_atom()
  end

  defp normalize_atom(nil), do: nil
  defp normalize_atom(value) when is_atom(value), do: value
  defp normalize_atom(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      trimmed -> String.to_atom(trimmed)
    end
  end

  defp normalize_atom(value), do: value |> to_string() |> normalize_atom()

  defp normalize_string(nil), do: nil
  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(value) when is_atom(value), do: to_string(value)
  defp normalize_string(value), do: to_string(value)
end

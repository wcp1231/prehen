defmodule Prehen.VFS.Mount do
  @moduledoc false

  alias Prehen.VFS.Path, as: VFSPath

  @valid_types %{"local" => :local}
  @valid_access %{"read_only" => :read_only, "read_write" => :read_write}

  defstruct [:id, :type, :target, :source, :access]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          type: atom() | nil,
          target: String.t() | nil,
          source: String.t() | nil,
          access: atom() | nil
        }

  @spec from_entry(map(), map() | nil) :: {:ok, t()} | {:error, term()}
  def from_entry(entry, global_mounts \\ %{})

  def from_entry(entry, global_mounts) when is_map(entry) and is_map(global_mounts) do
    case mount_ref(entry) do
      nil ->
        case normalize_mount(entry) do
          %__MODULE__{id: nil} -> {:error, :invalid_mount}
          mount -> {:ok, mount}
        end

      ref ->
        case Map.get(global_mounts, ref) do
          nil ->
            {:error, {:missing_mount_ref, ref}}

          referenced when is_map(referenced) ->
            referenced_mount = normalize_mount(referenced)

            {:ok,
             %{
               referenced_mount
               | id: referenced_mount.id || ref,
                 target: mount_target(entry)
             }}

          _other ->
            {:error, :invalid_mount}
        end
    end
  end

  def from_entry(_entry, _global_mounts), do: {:error, :invalid_mount}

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
      target: mount_target(mount),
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
    |> parse_enum(@valid_types)
  end

  defp mount_access(mount) do
    mount
    |> mount_attr(:access)
    |> parse_enum(@valid_access)
  end

  defp mount_target(mount) do
    case mount_attr(mount, :target) do
      nil ->
        nil

      target when is_binary(target) ->
        if String.starts_with?(target, "/") do
          case VFSPath.resolve(target, "/") do
            {:ok, canonical_target} -> canonical_target
            {:error, :invalid_path} -> nil
          end
        end
    end
  end

  defp parse_enum(nil, _allowed), do: nil

  defp parse_enum(value, allowed) when is_atom(value) do
    if value in Map.values(allowed), do: value, else: nil
  end

  defp parse_enum(value, allowed) when is_binary(value) do
    Map.get(allowed, String.trim(value))
  end

  defp parse_enum(_value, _allowed), do: nil

  defp normalize_string(nil), do: nil

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(value) when is_atom(value), do: to_string(value)
  defp normalize_string(_value), do: nil
end

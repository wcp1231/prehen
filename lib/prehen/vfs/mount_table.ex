defmodule Prehen.VFS.MountTable do
  @moduledoc false

  alias Prehen.Agents.Profile
  alias Prehen.VFS.Layout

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

  defp resolve_mounts(profile, global_mounts, layout) do
    workspace_dir = profile_workspace_dir(profile) || layout.cwd

    profile_mounts =
      profile_mounts(profile)
      |> Enum.reduce(%{}, fn mount, acc ->
        case resolve_mount(mount, global_mounts) do
          {:ok, resolved_mount} ->
            mount_target = Map.get(resolved_mount, :target)
            Map.put(acc, mount_target, resolved_mount)

          {:error, _reason} ->
            acc
        end
      end)

    mounts =
      %{
        layout.cwd => %{
          type: "workspace",
          source: workspace_dir,
          target: layout.cwd,
          access: "read_write"
        },
        layout.tmp_dir => %{
          type: "tmp",
          source: System.tmp_dir!(),
          target: layout.tmp_dir,
          access: "read_write"
        }
      }
      |> Map.merge(profile_mounts)

    {:ok, mounts}
  end

  defp resolve_mount(%{} = mount, global_mounts) do
    case mount_ref(mount) do
      nil ->
        {:ok, normalize_mount(mount)}

      ref ->
        case Map.get(global_mounts, ref) do
          nil ->
            {:error, {:missing_mount_ref, ref}}

          referenced ->
            {:ok, normalize_mount(Map.merge(referenced, mount))}
        end
    end
  end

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

  defp mount_ref(%{ref: ref}) when is_binary(ref), do: ref
  defp mount_ref(%{"ref" => ref}) when is_binary(ref), do: ref
  defp mount_ref(_mount), do: nil

  defp normalize_mount(mount) when is_map(mount) do
    [
      {:id, mount_attr(mount, :id)},
      {:ref, mount_attr(mount, :ref)},
      {:type, mount_attr(mount, :type)},
      {:source, mount_attr(mount, :source)},
      {:target, mount_attr(mount, :target)},
      {:access, mount_attr(mount, :access)}
    ]
    |> Enum.reduce(%{}, fn
      {_key, nil}, acc -> acc
      {key, value}, acc -> Map.put(acc, key, value)
    end)
  end

  defp mount_attr(mount, key) do
    case Map.fetch(mount, key) do
      {:ok, value} -> normalize_string(value)
      :error -> normalize_string(Map.get(mount, Atom.to_string(key)))
    end
  end

  defp normalize_string(nil), do: nil
  defp normalize_string(value) when is_binary(value), do: value
  defp normalize_string(value) when is_atom(value), do: to_string(value)
  defp normalize_string(value), do: to_string(value)
end

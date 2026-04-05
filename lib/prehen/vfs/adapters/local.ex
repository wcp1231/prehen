defmodule Prehen.VFS.Adapters.Local do
  @moduledoc false

  @behaviour Prehen.VFS.Adapter

  @impl true
  def list(%{mount: mount, relative_path: relative_path}, _args) do
    with {:ok, path} <- resolve_local_path(mount.source, relative_path),
         {:ok, entries} <- File.ls(path) do
      {:ok,
       %{
         entries:
           entries
           |> Enum.sort()
           |> Enum.map(fn name ->
             entry_path = Path.join(path, name)

             %{
               "name" => name,
               "kind" => if(contained_dir?(mount.source, entry_path), do: "dir", else: "file")
             }
           end)
       }}
    end
  end

  @impl true
  def find(%{mount: mount, relative_path: relative_path}, %{"pattern" => pattern})
      when is_binary(pattern) do
    with {:ok, path} <- resolve_local_path(mount.source, relative_path),
         :ok <- validate_find_pattern(pattern) do
      paths =
        path
        |> Path.join(pattern)
        |> Path.wildcard()
        |> Enum.filter(&contained_regular_file?(mount.source, &1))
        |> Enum.sort()
        |> Enum.map(&to_virtual_path(mount, &1))

      {:ok, %{paths: paths}}
    end
  end

  def find(_request, _args), do: {:error, :invalid_args}

  @impl true
  def grep(%{mount: mount, relative_path: relative_path}, %{"pattern" => pattern})
      when is_binary(pattern) do
    with {:ok, path} <- resolve_local_path(mount.source, relative_path) do
      matches =
        path
        |> grep_files(mount.source)
        |> Enum.flat_map(fn file ->
          case File.read(file) do
            {:ok, content} ->
              content
              |> String.split("\n")
              |> Enum.with_index(1)
              |> Enum.filter(fn {line, _line_number} -> String.contains?(line, pattern) end)
              |> Enum.map(fn {_line, line_number} ->
                %{"path" => to_virtual_path(mount, file), "line" => line_number}
              end)

            {:error, _reason} ->
              []
          end
        end)

      {:ok, %{matches: matches}}
    end
  end

  def grep(_request, _args), do: {:error, :invalid_args}

  @impl true
  def read_text(%{mount: mount, relative_path: relative_path}, _args) do
    with {:ok, path} <- resolve_local_path(mount.source, relative_path),
         {:ok, content} <- File.read(path) do
      {:ok, %{path: virtual_path(relative_path, mount.target), content: content}}
    end
  end

  @impl true
  def write_text(%{mount: mount, relative_path: relative_path}, %{"content" => content})
      when is_binary(content) do
    with {:ok, path} <- resolve_local_path(mount.source, relative_path),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, content) do
      {:ok, %{path: virtual_path(relative_path, mount.target), bytes_written: byte_size(content)}}
    end
  end

  def write_text(_request, _args), do: {:error, :invalid_args}

  @impl true
  def edit_text(
        %{mount: mount, relative_path: relative_path},
        %{"oldText" => old_text, "newText" => new_text}
      )
      when is_binary(old_text) and old_text != "" and is_binary(new_text) do
    with {:ok, path} <- resolve_local_path(mount.source, relative_path),
         {:ok, original} <- File.read(path),
         {:ok, updated} <- replace_first_match(original, old_text, new_text),
         :ok <- File.write(path, updated) do
      {:ok,
       %{
         path: virtual_path(relative_path, mount.target),
         bytes_written: byte_size(updated),
         replaced: true
       }}
    end
  end

  def edit_text(_request, %{"oldText" => _old_text, "newText" => _new_text}),
    do: {:error, :invalid_args}

  def edit_text(%{mount: mount, relative_path: relative_path}, %{"newText" => new_text})
      when is_binary(new_text) do
    with {:ok, path} <- resolve_local_path(mount.source, relative_path),
         :ok <- File.write(path, new_text) do
      {:ok,
       %{
         path: virtual_path(relative_path, mount.target),
         bytes_written: byte_size(new_text),
         replaced: false
       }}
    end
  end

  def edit_text(_request, _args), do: {:error, :invalid_args}

  defp grep_files(path, source_root) do
    cond do
      contained_regular_file?(source_root, path) ->
        [path]

      contained_dir?(source_root, path) ->
        path
        |> Path.join("**/*")
        |> Path.wildcard()
        |> Enum.filter(&contained_regular_file?(source_root, &1))

      true ->
        []
    end
  end

  defp resolve_local_path(source_root, ""), do: ensure_contained_path(source_root, source_root)

  defp resolve_local_path(source_root, relative_path) do
    source_root
    |> Path.expand()
    |> then(&Path.expand(relative_path, &1))
    |> then(&ensure_contained_path(source_root, &1))
  end

  defp to_virtual_path(mount, full_path) do
    full_path
    |> Path.relative_to(mount.source)
    |> virtual_path(mount.target)
  end

  defp virtual_path("", target), do: target
  defp virtual_path(relative_path, target), do: Path.join(target, relative_path)

  defp contained_regular_file?(source_root, path) do
    File.regular?(path) and contained_path?(source_root, path)
  end

  defp contained_dir?(source_root, path) do
    File.dir?(path) and contained_path?(source_root, path)
  end

  defp contained_path?(source_root, path) do
    source_root = Path.expand(source_root)

    with {:ok, real_source_root} <- realpath(source_root),
         {:ok, real_path} <- realpath(path) do
      within_root?(real_source_root, real_path)
    else
      _ -> false
    end
  end

  defp ensure_contained_path(source_root, path) do
    source_root = Path.expand(source_root)

    with :ok <- ensure_within_root(source_root, path),
         :ok <- ensure_physical_containment(source_root, path) do
      {:ok, path}
    end
  end

  defp ensure_within_root(source_root, path) do
    if within_root?(source_root, path), do: :ok, else: {:error, :invalid_path}
  end

  defp ensure_physical_containment(source_root, path) do
    with {:ok, real_source_root} <- realpath(source_root) do
      case realpath(path) do
        {:ok, real_path} ->
          if within_root?(real_source_root, real_path), do: :ok, else: {:error, :invalid_path}

        {:error, reason} when reason in [:enoent, :enotdir] ->
          :ok

        {:error, _reason} ->
          :ok
      end
    end
  end

  defp validate_find_pattern(pattern) do
    if String.starts_with?(pattern, "/") or Enum.member?(Path.split(pattern), "..") do
      {:error, :invalid_path}
    else
      :ok
    end
  end

  defp within_root?(source_root, path) do
    normalized_root = normalize_path(source_root)
    normalized_path = normalize_path(path)

    normalized_root == "/" or
      normalized_path == normalized_root or
      String.starts_with?(normalized_path, normalized_root <> "/")
  end

  defp realpath(path) do
    path
    |> Path.expand()
    |> Path.split()
    |> resolve_realpath(0)
  end

  defp resolve_realpath(_parts, symlink_depth) when symlink_depth > 40, do: {:error, :eloop}

  defp resolve_realpath(["/" | rest], symlink_depth) do
    resolve_realpath(rest, "/", symlink_depth)
  end

  defp resolve_realpath(parts, symlink_depth) do
    resolve_realpath(parts, "", symlink_depth)
  end

  defp resolve_realpath([], current_path, _symlink_depth), do: {:ok, current_path}

  defp resolve_realpath([segment | rest], current_path, symlink_depth) do
    candidate_path = join_path(current_path, segment)

    case File.lstat(candidate_path) do
      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, link_target} <- File.read_link(candidate_path) do
          link_target
          |> Path.expand(Path.dirname(candidate_path))
          |> Path.split()
          |> Kernel.++(rest)
          |> resolve_realpath(symlink_depth + 1)
        end

      {:ok, _stat} ->
        resolve_realpath(rest, candidate_path, symlink_depth)

      {:error, reason} when reason in [:enoent, :enotdir] ->
        {:ok, Enum.reduce(rest, candidate_path, &join_path(&2, &1))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp join_path("/", segment), do: Path.join("/", segment)
  defp join_path("", segment), do: segment
  defp join_path(current_path, segment), do: Path.join(current_path, segment)

  defp normalize_path("/"), do: "/"
  defp normalize_path(path), do: String.trim_trailing(path, "/")

  defp replace_first_match(original, old_text, new_text) do
    case String.split(original, old_text, parts: 2) do
      [before, after_part] -> {:ok, before <> new_text <> after_part}
      _ -> {:error, :not_found}
    end
  end
end

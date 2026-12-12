defmodule ClaudeNotify.PathSafety do
  @moduledoc """
  Helpers for validating file paths from external inputs.
  """

  require Logger

  @doc """
  Returns a sanitized transcript path within configured allowlisted roots, or nil.
  """
  def sanitize_transcript_path(path) when is_binary(path) do
    trimmed = String.trim(path)

    cond do
      trimmed == "" ->
        nil

      String.contains?(trimmed, <<0>>) ->
        Logger.warning("PathSafety: rejecting transcript path with null byte")
        nil

      Path.type(trimmed) != :absolute ->
        Logger.warning("PathSafety: rejecting non-absolute transcript path: #{inspect(trimmed)}")
        nil

      true ->
        expanded = Path.expand(trimmed)
        resolved = resolve_path(expanded)

        if allowed_path?(resolved) do
          resolved
        else
          Logger.warning("PathSafety: rejecting transcript path outside allowlist: #{resolved}")
          nil
        end
    end
  end

  def sanitize_transcript_path(_), do: nil

  # Walk components, including ancestor links such as /tmp on macOS.
  # Resolve relative targets from their physical parent and bound link cycles.
  def physical_path(path) do
    [root | rest] = Path.split(Path.expand(path))
    walk(root, rest, 40)
  end

  defp walk(parent, [], _), do: parent
  defp walk(_, _, 0), do: nil
  defp walk(parent, [".." | rest], depth), do: walk(Path.dirname(parent), rest, depth)
  defp walk(parent, ["." | rest], depth), do: walk(parent, rest, depth)

  defp walk(parent, [part | rest], depth) do
    path = Path.join(parent, part)

    case File.read_link(path) do
      {:ok, target} ->
        case Path.split(target) do
          ["/" | parts] -> walk("/", parts ++ rest, depth - 1)
          parts -> walk(parent, parts ++ rest, depth - 1)
        end

      {:error, :einval} ->
        walk(path, rest, depth)

      {:error, :enoent} ->
        Path.join([path | rest])

      _ ->
        nil
    end
  end

  defp resolve_path(path), do: physical_path(path)
  defp allowed_path?(nil), do: false

  defp allowed_path?(path) do
    roots = Application.get_env(:claude_notify, :transcript_allowed_roots, ["/tmp"])

    Enum.any?(roots, fn root ->
      expanded_root = physical_path(root)

      is_binary(expanded_root) and
        (path == expanded_root or String.starts_with?(path, expanded_root <> "/"))
    end)
  end
end

defmodule ClaudeNotify.TerminalOutput do
  @moduledoc """
  Separates terminal chat from Claude Code's background task and idle events.
  """

  def verbose?, do: Application.get_env(:claude_notify, :terminal_verbose, false)
  def diffs?, do: Application.get_env(:claude_notify, :terminal_diffs, false)

  # UserPromptSubmit is capped at 500 characters, so the closing tag may be missing.
  def task_notification?(%{"prompt" => text} = params) when is_binary(text) do
    params["engine"] != "codex" and task_envelope?(text)
  end

  def task_notification?(_), do: false

  def idle_notification?(%{"engine" => "codex"}), do: false
  def idle_notification?(%{"notification_type" => "idle_prompt"}), do: true

  def idle_notification?(params) do
    params["notification_type"] in [nil, ""] and
      legacy_idle?(params["message"])
  end

  # Filter previously captured system events on read without deleting saved chat.
  def history(%{engine: "claude", history: entries}) do
    Enum.reject(entries, fn
      %{role: :user, text: text} -> task_envelope?(text)
      %{role: :question, text: text} -> legacy_idle?(text)
      _ -> false
    end)
  end

  def history(session), do: Map.get(session, :history, [])

  defp task_envelope?(text), do: Regex.match?(~r/^\s*<task-notification>\s*<task-id>/, text)

  defp legacy_idle?(text) when is_binary(text) do
    String.trim(text) in ["Claude is waiting for your input", "Claude is waiting for your input."]
  end

  defp legacy_idle?(_), do: false

  # Older versions persisted idle reminders as actionable permission requests.
  def restore_session(%{engine: "claude", status: :waiting_input} = session) do
    case List.last(session.history) do
      %{role: :question, text: text} ->
        if legacy_idle?(text),
          do: Map.merge(session, %{status: :idle, pending_question_message_id: nil}),
          else: session

      _ ->
        session
    end
  end

  def restore_session(session), do: session
end

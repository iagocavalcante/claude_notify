defmodule ClaudeNotify.ChildEnvironment do
  @moduledoc "Builds an explicit environment for programs launched in a project."
  @common ~w(HOME PATH USER LOGNAME SHELL TERM LANG LC_ALL LC_CTYPE TMPDIR TZ
    XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME MIX_HOME HEX_HOME ASDF_DIR
    MISE_DATA_DIR MISE_CONFIG_DIR NVM_DIR BUN_INSTALL)
  @engine ~w(ANTHROPIC_API_KEY OPENAI_API_KEY CODEX_HOME CLAUDE_CONFIG_DIR
    CLAUDE_CODE_OAUTH_TOKEN SSH_AUTH_SOCK)

  def preview_process(executable, options) do
    python = System.find_executable("python3") || raise "python3 is required for previews"
    wrapper = Application.app_dir(:claude_notify, "priv/preview_process.py")
    {args, options} = Keyword.pop!(options, :args)

    Port.open({:spawn_executable, python}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:args, ["-I", wrapper, executable | args]} | options
    ])
  end

  def port(extra, type) do
    allowed = if type == :engine, do: @common ++ @engine, else: @common

    clear =
      for key <- Map.keys(System.get_env()) -- (allowed ++ Enum.map(extra, &elem(&1, 0))),
          do: {String.to_charlist(key), false}

    additions = for {k, v} <- extra, do: {String.to_charlist(k), String.to_charlist(v)}
    clear ++ additions
  end
end

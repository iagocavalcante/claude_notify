defmodule ClaudeNotify.Publication do
  @moduledoc "Builds and revalidates a public PR without copying session content."
  alias ClaudeNotify.WorkspaceStore

  def prepare(job, runner, store, fields \\ %{}) do
    with {:ok, target} <- target(job, runner),
         target = Map.merge(target, Map.take(fields, [:title, :body])),
         token = Base.url_encode64(:crypto.strong_rand_bytes(15), padding: false),
         :ok <-
           WorkspaceStore.put(store, {:publication, token}, %{
             last_job_id: job.id,
             text: digest(target),
             title: target.title,
             body: target.body,
             expires_at: System.system_time(:second) + 300
           }) do
      {:ok, token,
       """
       Review PR before publishing
       #{target.repo} · #{job.branch} → #{target.base}
       #{target.sha}

       Title: #{target.title}
       #{target.body}

       To edit, reply with a title on the first line and the description below it.
       """}
    end
  end

  def consume(store, token) do
    with {:ok, %{expires_at: deadline} = intent} <-
           WorkspaceStore.take(store, {:publication, token}),
         true <- deadline > System.system_time(:second) do
      {:ok, intent}
    else
      _ -> {:error, :expired}
    end
  end

  def publish(job, runner, intent) do
    with {:ok, target} <- target(job, runner),
         target = Map.merge(target, Map.take(intent, [:title, :body])),
         true <- job.id == intent.last_job_id and digest(target) == intent.text,
         {_, 0} <-
           runner.("git", ["push", target.remote, "#{target.sha}:refs/heads/#{job.branch}"],
             cwd: job.worktree_path
           ) do
      args = [
        "pr",
        "create",
        "--repo",
        target.repo,
        "--base",
        target.base,
        "--head",
        job.branch,
        "--title",
        target.title,
        "--body",
        target.body
      ]

      case runner.("gh", args, cwd: job.worktree_path) do
        {output, 0} -> {:ok, output |> String.trim() |> String.split("\n") |> List.last()}
        _ -> {:error, :after_push}
      end
    else
      false -> {:error, :changed}
      _ -> {:error, :unavailable}
    end
  end

  defp digest(target), do: :crypto.hash(:sha256, :erlang.term_to_binary(target))

  defp target(job, runner) do
    cmd = fn tool, args ->
      case runner.(tool, args, cwd: job.worktree_path) do
        {out, 0} -> String.trim(out)
        _ -> nil
      end
    end

    with :completed <- job.status,
         true <- File.dir?(job.worktree_path),
         branch when is_binary(branch) and branch == job.branch <-
           cmd.("git", ["branch", "--show-current"]),
         sha when is_binary(sha) <- cmd.("git", ["rev-parse", "--verify", "HEAD"]),
         true <- Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, sha),
         remote when is_binary(remote) <- cmd.("git", ["remote", "get-url", "--push", "origin"]),
         [_, repo] <-
           Regex.run(
             ~r{\A(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([\w.-]+/[\w.-]+?)(?:\.git)?\z},
             remote
           ),
         base when is_binary(base) and base != "" and base != branch <-
           cmd.("gh", [
             "repo",
             "view",
             repo,
             "--json",
             "defaultBranchRef",
             "--jq",
             ".defaultBranchRef.name"
           ]) do
      {:ok,
       %{
         sha: sha,
         branch: branch,
         remote: remote,
         repo: repo,
         base: base,
         title: "Changes from job ##{job.id}",
         body: "Prepared with Claude Notify."
       }}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end
end

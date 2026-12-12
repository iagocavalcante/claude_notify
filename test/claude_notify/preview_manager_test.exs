defmodule ClaudeNotify.PreviewManagerTest do
  use ExUnit.Case, async: false

  alias ClaudeNotify.PreviewManager

  @moduletag :tmp_dir

  defmodule FakeCloudflare do
    def configured?(_config), do: true

    def provision(config, hostname, local_url, name) do
      send(config.test_pid, {:provision, hostname, local_url, name})

      {:ok,
       %{
         tunnel_id: "tunnel-id",
         tunnel_token: "secret-token",
         dns_record_id: "dns-id",
         access_app_id: "app-id",
         access_policy_id: "policy-id"
       }}
    end

    def cleanup(config, resources) do
      send(config.test_pid, {:cleanup, Map.get(resources, :tunnel_id)})
      :ok
    end
  end

  test "starts, lists, reuses, and removes an OTP-protected preview", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "public"))
    File.write!(Path.join(dir, "public/index.html"), "preview")
    cloudflared = fake_cloudflared(dir)
    name = :"preview_manager_#{System.unique_integer([:positive])}"

    manager =
      start_supervised!(
        {PreviewManager,
         name: name,
         path: nil,
         client: FakeCloudflare,
         config: %{
           test_pid: self(),
           domain: "example.com",
           cloudflared_path: cloudflared,
           ttl_seconds: 60,
           port_start: 42_100,
           port_end: 42_199
         }}
      )

    job = %{id: 42, project: "website", worktree_path: dir}

    assert {:ok, preview} = PreviewManager.start_preview(manager, job)
    assert preview.job_id == 42
    assert preview.provider == :cloudflare
    assert preview.access == :otp
    assert preview.url =~ ~r|^https://preview-42-[a-f0-9]{6}\.example\.com$|
    assert preview.local_port in 42_100..42_199
    assert_receive {:provision, hostname, local_url, _name}
    assert hostname == preview.hostname
    assert local_url == "http://127.0.0.1:#{preview.local_port}"

    assert %{status: 200, body: "preview"} = Req.get!(local_url)
    File.mkdir_p!(Path.join(dir, "public/child"))
    File.write!(Path.join(dir, "private.txt"), "fixture")
    File.write!(Path.join(dir, "public/.hidden"), "fixture")
    File.ln_s!(Path.join(dir, "private.txt"), Path.join(dir, "public/child/index.html"))
    File.ln_s!(dir, Path.join(dir, "public/linked"))

    for path <- ["/child/", "/child/index.html", "/linked/private.txt", "/.hidden"] do
      assert %{status: 404} = Req.get!(local_url <> path, retry: false)
    end

    assert [listed] = PreviewManager.list(manager)
    assert listed.id == preview.id

    assert {:ok, same} = PreviewManager.start_preview(manager, job)
    assert same.id == preview.id
    refute_receive {:provision, _, _, _}, 50

    assert {:ok, stopped} = PreviewManager.stop_preview(manager, preview.id)
    assert stopped.id == preview.id
    assert_receive {:cleanup, "tunnel-id"}
    assert PreviewManager.list(manager) == []
    assert_port_closed(preview.local_port, 100)
  end

  defmodule FakeTailscale do
    def configured?(_config), do: true

    def provision(config, _hostname, local_url, _name) do
      send(config.test_pid, {:tailscale_provision, config.https_port, local_url})

      {:ok,
       %{
         hostname: "devbox.example.ts.net",
         url: "https://devbox.example.ts.net:#{config.https_port}",
         tailscale_mode: :serve,
         tailscale_https_port: config.https_port,
         tailscale_remote_port: config[:remote_port]
       }}
    end

    def cleanup(config, resources) do
      send(config.test_pid, {:tailscale_cleanup, resources.tailscale_https_port})
      :ok
    end
  end

  test "starts a tailnet-only preview through the selected provider", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "public"))
    File.write!(Path.join(dir, "public/index.html"), "preview")
    name = :"preview_manager_#{System.unique_integer([:positive])}"

    manager =
      start_supervised!(
        {PreviewManager,
         name: name,
         path: nil,
         clients: %{cloudflare: FakeCloudflare, tailscale: FakeTailscale},
         config: %{
           default_provider: :tailscale,
           ttl_seconds: 60,
           port_start: 42_200,
           port_end: 42_299,
           cloudflare: %{test_pid: self()},
           tailscale: %{
             test_pid: self(),
             mode: :serve,
             https_port_start: 44_300,
             https_port_end: 44_399
           }
         }}
      )

    job = %{id: 43, project: "website", worktree_path: dir}
    assert {:ok, preview} = PreviewManager.start_preview(manager, job, :tailscale)
    assert preview.provider == :tailscale
    assert preview.access == :tailnet
    assert preview.url == "https://devbox.example.ts.net:44300"
    assert_receive {:tailscale_provision, 44_300, _local_url}

    assert {:ok, _} = PreviewManager.stop_preview(manager, preview.id)
    assert_receive {:tailscale_cleanup, 44_300}
  end

  test "rejects a job whose worktree no longer exists", %{tmp_dir: dir} do
    name = :"preview_manager_#{System.unique_integer([:positive])}"

    manager =
      start_supervised!(
        {PreviewManager,
         name: name,
         path: nil,
         client: FakeCloudflare,
         config: %{test_pid: self(), domain: "example.com"}}
      )

    job = %{id: 7, project: "gone", worktree_path: Path.join(dir, "missing")}
    assert PreviewManager.start_preview(manager, job) == {:error, :worktree_missing}
  end

  defmodule SlowProvider do
    def configured?(%{test_pid: owner}) do
      send(owner, {:provider, self()})

      receive do
        :go -> true
      after
        5_000 -> false
      end
    end

    def cleanup(_, _), do: {:error, :offline}
  end

  test "a slow provider does not block reads, and cleanup errors survive restart", %{tmp_dir: dir} do
    path = Path.join(dir, "preview.dat")

    opts = [
      name: :preview_failure_test,
      path: path,
      client: SlowProvider,
      config: %{test_pid: self()}
    ]

    {:ok, manager} = PreviewManager.start_link(opts)
    job = %{id: 10, project: "test", worktree_path: dir}
    task = Task.async(fn -> PreviewManager.start_preview(manager, job, :cloudflare) end)
    assert_receive {:provider, worker}, 2000
    assert [%{status: :starting}] = PreviewManager.list(manager)
    send(worker, :go)
    assert {:error, :preview_command_not_found} = Task.await(task)

    preview = %PreviewManager.Preview{
      id: 7,
      job_id: 10,
      provider: :cloudflare,
      tunnel_id: "test",
      access: :otp,
      worktree_path: dir
    }

    :sys.replace_state(manager, fn state -> %{state | previews: %{7 => preview}} end)
    task = Task.async(fn -> PreviewManager.stop_preview(manager, 7) end)
    assert_receive {:provider, worker}, 2000
    send(worker, :go)
    assert {:error, :cleanup_pending} = Task.await(task)
    assert [%{status: :cleanup_pending}] = PreviewManager.list(manager)
    GenServer.stop(manager)
    {:ok, manager} = PreviewManager.start_link(opts)
    assert [%{id: 7, status: :cleanup_pending}] = PreviewManager.list(manager)
    assert_receive {:provider, worker}, 2000
    send(worker, :go)
    GenServer.stop(manager)
  end

  test "public access cannot silently satisfy a private request", %{tmp_dir: dir} do
    manager =
      start_supervised!(
        {PreviewManager,
         name: :preview_conflict,
         clients: %{tailscale: FakeTailscale, cloudflare: FakeCloudflare},
         config: %{cloudflare: %{test_pid: self()}, tailscale: %{mode: :funnel, test_pid: self()}}}
      )

    job = %{id: 9, project: "example", worktree_path: dir}
    assert {:error, :confirm_public} = PreviewManager.start_preview(manager, job, :tailscale)

    p = %PreviewManager.Preview{
      id: 2,
      job_id: 9,
      access: :public,
      provider: :tailscale,
      worktree_path: dir
    }

    :sys.replace_state(manager, fn s -> %{s | previews: %{2 => p}} end)
    assert {:error, :preview_conflict} = PreviewManager.start_preview(manager, job, :cloudflare)
  end

  defp assert_port_closed(_, 0), do: flunk("preview origin still running")

  defp assert_port_closed(port, attempts) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 300) do
      {:error, :econnrefused} ->
        :ok

      {:error, :econnreset} ->
        Process.sleep(50)
        assert_port_closed(port, attempts - 1)

      {:ok, socket} ->
        :gen_tcp.close(socket)
        Process.sleep(50)
        assert_port_closed(port, attempts - 1)
    end
  end

  defp fake_cloudflared(dir) do
    path = Path.join(dir, "cloudflared-fixture")
    File.write!(path, "#!/usr/bin/env bash\nexec sleep 30\n")
    File.chmod!(path, 0o755)
    path
  end
end

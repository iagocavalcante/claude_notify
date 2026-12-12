defmodule ClaudeNotify.ReliabilityTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias ClaudeNotify.{
    Delivery,
    EventHandler,
    EventInbox,
    JobStore,
    JobReconciler,
    ProjectRegistry,
    ProjectScope,
    Router,
    SessionStore,
    PreviewCommand,
    Publication
  }

  @moduletag :tmp_dir

  setup do
    SessionStore.clear()
    original = Req.default_options()
    on_exit(fn -> Req.default_options(original) end)
    owner = self()

    Req.default_options(
      plug: fn conn ->
        {:ok, data, conn} = read_body(conn)
        body = Jason.decode!(data)
        mid = System.unique_integer([:positive])
        send(owner, {:sent, mid, body["text"]})
        Req.Test.json(conn, %{"ok" => true, "result" => %{"message_id" => mid}})
      end
    )

    :ok
  end

  test "quiet Codex preserves earlier finals and ignores unread commentary", %{tmp_dir: dir} do
    path = Path.join(dir, "log.jsonl")
    original = Application.get_env(:claude_notify, :transcript_allowed_roots)
    Application.put_env(:claude_notify, :transcript_allowed_roots, [dir])
    on_exit(fn -> Application.put_env(:claude_notify, :transcript_allowed_roots, original) end)

    event = %{
      "session_id" => "one",
      "engine" => "codex",
      "transcript_path" => dir <> "/./log.jsonl"
    }

    File.write!(path, "")
    SessionStore.register_prompt("one", "start", dir, event)

    line = fn phase, text ->
      Jason.encode!(%{
        type: "response_item",
        payload: %{
          type: "message",
          role: "assistant",
          phase: phase,
          content: [%{type: "output_text", text: text}]
        }
      }) <> "\n"
    end

    File.write!(path, line.("final_answer", "done"))
    EventHandler.handle_event(Map.put(event, "event", "tool_use"))
    refute_received {:sent, _, _}
    File.write!(path, line.("commentary", "working"), [:append])
    EventHandler.handle_event(Map.put(event, "event", "stop"))
    assert_received {:sent, _, answer}
    assert answer =~ "done"
    refute answer =~ "working"
    SessionStore.register_prompt("one", "next", dir, event)
    File.write!(path, line.("commentary", "still working"), [:append])
    EventHandler.handle_event(Map.put(event, "event", "stop"))
    refute_received {:sent, _, _}
    assert List.last(SessionStore.history("one")).text == "still working"
  end

  test "a late stop cannot close a newer turn" do
    SessionStore.register_prompt("order", "a", "/tmp", %{"turn_id" => "a"})
    SessionStore.register_prompt("order", "b", "/tmp", %{"turn_id" => "b"})
    assert :stale == SessionStore.stop_turn("order", 1, "normal")

    EventHandler.handle_event(%{
      "event" => "stop",
      "session_id" => "order",
      "turn_id" => "a",
      "assistant_response" => "old"
    })

    assert SessionStore.get_session("order").status == :active
    refute_received {:sent, _, _}
  end

  test "multipart failures resume only the unconfirmed part and route both replies" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Req.default_options(
      plug: fn conn ->
        n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})

        if n == 2 do
          conn |> put_status(503) |> Req.Test.json(%{"ok" => false})
        else
          Req.Test.json(conn, %{"ok" => true, "result" => %{"message_id" => n}})
        end
      end
    )

    stop = %{
      "event" => "stop",
      "session_id" => "long",
      "assistant_response" => String.duplicate("a", 5100)
    }

    EventHandler.handle_event(stop)
    assert SessionStore.get_session("long").delivery == :retry
    assert SessionStore.lookup_session_by_message(1) == "long"

    :sys.replace_state(SessionStore, fn state ->
      [item] = state.outbox
      %{state | outbox: [%{item | status: :pending}]}
    end)

    Delivery.drain("long")
    EventHandler.handle_event(stop)
    assert Agent.get(counter, & &1) == 3
    assert SessionStore.lookup_session_by_message(3) == "long"
    assert SessionStore.get_session("long").delivery == :delivered
  end

  test "invalid session snapshots are protected through subsequent writes and restarts", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "sessions.dat")
    File.write!(path, "truncated")

    for _ <- 1..2 do
      {:ok, store} = SessionStore.start_link(name: nil, path: path)
      refute SessionStore.ready?(store)
      GenServer.call(store, {:register_prompt, "a", "synthetic", dir, %{}})
      GenServer.stop(store)
      assert File.read!(path) == "truncated"
    end
  end

  test "a held catalog scan does not block status or reads" do
    parent = self()

    server =
      start_supervised!(
        {ProjectScope,
         name: :held_registry,
         async: true,
         loader: fn ->
           send(parent, {:waiting, self()})

           receive do
             :continue -> %ProjectRegistry{}
           end
         end}
      )

    assert_receive {:waiting, worker}, 2000
    assert ProjectScope.status(server) == :warming
    assert %ProjectRegistry{} = GenServer.call(server, :registry)
    send(worker, :continue)
    assert %ProjectRegistry{} = ProjectScope.await_registry(server)
    assert :ready == ProjectScope.status(server)
  end

  test "recovery only touches inherited jobs, and turn keys admit once", %{tmp_dir: dir} do
    store = start_supervised!({JobStore, name: :test_boot_store, path: Path.join(dir, "jobs")})

    start = fn key ->
      attrs = %{engine: "codex", project: "example", prompt: "test", turn_key: key}
      {:ok, job} = JobStore.create(store, attrs)
      {:ok, ^job} = JobStore.create(store, attrs)
      {:ok, running} = JobStore.update_status(store, job.id, :running, %{})
      running
    end

    old = start.("old")
    fresh = start.("fresh")

    JobReconciler.run(
      job_store: store,
      inherited: [old],
      project_registry: %ProjectRegistry{},
      telegram: __MODULE__
    )

    assert JobStore.get(store, old.id).status == :failed
    assert JobStore.get(store, fresh.id).status == :running
  end

  def send_message(_), do: :ok

  test "durable inbox serializes a session, deduplicates and restores unprocessed work", %{
    tmp_dir: dir
  } do
    owner = self()
    path = Path.join(dir, "events")
    first = %{"session_id" => "a", "event" => "prompt", "event_id" => "one"}
    last = %{"session_id" => "a", "event" => "stop", "event_id" => "two"}

    handler = fn p ->
      send(owner, {:received, p, self()})

      receive do
        :release -> :ok
      end
    end

    {:ok, server} = EventInbox.start_link(name: nil, path: path, limit: 1, handler: handler)
    assert :ok = EventInbox.enqueue(server, first)
    assert_receive {:received, ^first, pid}, 2000
    assert :ok = EventInbox.enqueue(server, last)
    assert :ok = EventInbox.enqueue(server, last)
    refute_received {:received, ^last, _}
    send(pid, :release)
    assert_receive {:received, ^last, second}, 2000
    GenServer.stop(server)
    send(second, :release)
    {:ok, restored} = EventInbox.start_link(name: nil, path: path, limit: 1, handler: handler)
    assert_receive {:received, ^last, replayed}, 2000
    assert :ok = EventInbox.enqueue(restored, first)
    assert length(:sys.get_state(restored).pending) == 1
    send(replayed, :release)
    GenServer.stop(restored)
  end

  test "PR confirmation is invalidated by a new SHA", %{tmp_dir: dir} do
    store = start_supervised!({ClaudeNotify.WorkspaceStore, name: :review_store, path: nil})
    job = %{status: :completed, id: 8, branch: "task", worktree_path: dir}

    runner = fn sha ->
      fn
        "git", ["branch" | _], _ -> {"task", 0}
        "git", ["rev-parse" | _], _ -> {String.duplicate(sha, 40), 0}
        "git", ["remote" | _], _ -> {"https://github.com/example/task.git", 0}
        "gh", ["repo" | _], _ -> {"main", 0}
        _, _, _ -> flunk("no publication before reviewing the new revision")
      end
    end

    assert {:ok, token, _} = Publication.prepare(job, runner.("a"), store)
    assert {:ok, intent} = Publication.consume(store, token)
    assert {:error, :changed} = Publication.publish(job, runner.("b"), intent)
    assert {:error, :expired} = Publication.consume(store, token)
  end

  test "static preview refuses project root, symlinked assets root and non-Phoenix Mix", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "mix.exs"), "defmodule Example do end")
    File.write!(Path.join(dir, "index.html"), "private")
    File.ln_s!(dir, Path.join(dir, "public"))
    assert {:error, :preview_command_not_found} = PreviewCommand.resolve(dir, 41000)
  end

  test "web lists only public fields, supports conditional reads and requires a separate key" do
    SessionStore.register_prompt("raw-private-id", "never-list-this", "/tmp/private/example", %{
      "tty_path" => "/dev/ttys006"
    })

    EventHandler.handle_event(%{
      "session_id" => "raw-private-id",
      "event" => "stop",
      "assistant_response" => "private answer"
    })

    get = fn path, headers ->
      Enum.reduce(headers, conn(:get, path), fn {k, v}, c -> put_req_header(c, k, v) end)
      |> Router.call(Router.init([]))
    end

    assert get.("/", []).resp_body =~ "Claude Notify"
    assert get.("/app.css", []).status == 200
    assert get.("/app.js", []).status == 200
    assert get.("/ready", []).status == 200
    assert get.("/api/v1/sessions", []).status == 401
    assert get.("/api/v1/jobs", [{"authorization", "Bearer test-webhook-secret"}]).status == 401
    auth = [{"authorization", "Bearer " <> Application.fetch_env!(:claude_notify, :web_token)}]
    page = get.("/api/v1/sessions?limit=1", auth)
    assert page.status == 200

    for private <- ["never-list-this", "raw-private-id", "private answer", "/tmp/", "ttys006"] do
      refute page.resp_body =~ private
    end

    [row] = Jason.decode!(page.resp_body)["items"]
    assert get.("/api/v1/sessions/" <> row["id"], auth).resp_body =~ "private answer"
    [tag] = get_resp_header(page, "etag")
    assert get.("/api/v1/sessions?limit=1", [{"if-none-match", tag} | auth]).status == 304
    assert get.("/api/v1/jobs", auth).status == 200
    assert get.("/api/v1/previews", auth).status == 200
  end
end

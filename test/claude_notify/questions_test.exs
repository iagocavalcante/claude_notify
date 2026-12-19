defmodule ClaudeNotify.QuestionsTest do
  use ExUnit.Case, async: false
  alias ClaudeNotify.{Questions, Router, TelegramPoller}
  import Plug.Test
  import Plug.Conn

  setup do
    previous = Req.default_options()
    parent = self()

    Req.default_options(
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {Path.basename(conn.request_path), Jason.decode!(body)})
        Req.Test.json(conn, %{ok: true, result: %{message_id: 721}})
      end
    )

    on_exit(fn -> Req.default_options(previous) end)
  end

  defp click(action, chat \\ "test-chat-id") do
    TelegramPoller.handle_update(
      %{
        "callback_query" => %{
          "id" => "cb",
          "data" => "ask:" <> action,
          "message" => %{"chat" => %{"id" => chat}, "message_id" => 721}
        }
      },
      %{}
    )
  end

  defp request do
    q = %{question: "Pick", options: [%{label: "A"}, %{label: "B"}, %{label: "C"}]}

    body =
      Jason.encode!(%{
        session_id: "example",
        questions: [q, Map.merge(q, %{question: "Many", multiSelect: true})]
      })

    ts = to_string(System.system_time(:second))
    key = Application.fetch_env!(:claude_notify, :webhook_secret)

    signature =
      :crypto.mac(:hmac, :sha256, key, ts <> "./api/questions." <> body)
      |> Base.encode16(case: :lower)

    task =
      Task.async(fn ->
        conn(:post, "/api/questions", body)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-claude-notify-timestamp", ts)
        |> put_req_header("x-claude-notify-signature", signature)
        |> Router.call(Router.init([]))
      end)

    assert_receive {"sendMessage", _}, 2000
    :ok = wait_for_message(100)
    task
  end

  defp wait_for_message(0), do: flunk("no question")

  defp wait_for_message(n) do
    if Registry.lookup(ClaudeNotify.QuestionRegistry, {:message, 721}) == [] do
      Process.sleep(5)
      wait_for_message(n - 1)
    else
      :ok
    end
  end

  setup do
    ClaudeNotify.ReplayCache.clear()
    :ok
  end

  test "only explicit, current choices reach the signed hook" do
    task = request()

    assert Questions.handling?(%{
             "session_id" => "example",
             "message" => "Claude needs your permission"
           })

    click("0:1", "other")
    assert_receive {"answerCallbackQuery", %{"text" => "Unauthorized"}}
    click("0:next")
    assert_receive {"answerCallbackQuery", %{"text" => "Use the latest buttons"}}

    for action <- ~w(0:1 1:2 2:next 3:1 4:2 5:3 6:2 7:back 8:next) do
      click(action)
      assert_receive {"editMessageText", _}, 1000
    end

    click("8:next")
    assert_receive {"answerCallbackQuery", %{"text" => "Use the latest buttons"}}
    click("9:next")
    assert %Plug.Conn{status: 200, resp_body: result} = Task.await(task)
    assert Jason.decode!(result) == %{"Pick" => "B", "Many" => "A, C"}
    click("9:next")
    assert_receive {"answerCallbackQuery", %{"text" => "Question expired"}}
  end

  test "local handoff leaves the request undecided" do
    task = request()
    click("0:local")
    assert %Plug.Conn{status: 204} = Task.await(task)
  end
end

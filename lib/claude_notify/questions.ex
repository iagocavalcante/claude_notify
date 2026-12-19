defmodule ClaudeNotify.Questions do
  alias ClaudeNotify.{MessageFormatter, QuestionRegistry, Telegram, TranscriptReader}

  def handling?(%{"session_id" => id, "message" => "Claude needs your permission"}),
    do: Registry.lookup(QuestionRegistry, {:session, id}) != []

  def handling?(_), do: false

  def dismiss(id) do
    for {pid, _} <- Registry.lookup(QuestionRegistry, {:session, id}),
        do: send(pid, :dismiss_questions)
  end

  def answer(mid, action, callback) do
    case Registry.lookup(QuestionRegistry, {:message, mid}) do
      [{pid, _}] -> send(pid, {:answer, mid, action, callback})
      [] -> Telegram.answer_callback_query(callback, "Question expired")
    end
  end

  def ask(%{"session_id" => id, "questions" => qs})
      when is_binary(id) and byte_size(id) in 1..256 and is_list(qs) and length(qs) in 1..4 do
    with true <- Enum.all?(qs, &valid?/1),
         true <- Enum.uniq_by(qs, & &1["question"]) == qs,
         {:ok, _} <- Registry.register(QuestionRegistry, {:session, id}, nil) do
      try do
        page = %{id: id, qs: qs, index: 0, selected: %{}, revision: 0}
        {text, buttons} = render(page)

        case Telegram.send_with_button_rows_retry(text, Enum.chunk_every(buttons, 2)) do
          {:ok, %{"result" => %{"message_id" => mid}}} ->
            {:ok, _} = Registry.register(QuestionRegistry, {:message, mid}, nil)

            try do
              wait(mid, page, System.monotonic_time(:millisecond) + :timer.minutes(15))
            after
              Registry.unregister(QuestionRegistry, {:message, mid})
              Telegram.edit_message_reply_markup(mid, [])
            end

          _ ->
            :dismissed
        end
      after
        Registry.unregister(QuestionRegistry, {:session, id})
      end
    else
      _ -> {:error, :invalid_questions}
    end
  end

  def ask(_), do: {:error, :invalid_questions}

  defp valid?(q) do
    TranscriptReader.valid_question?(q) and q["multiSelect"] in [true, false, nil] and
      Enum.all?(q["options"], &is_binary(Map.get(&1, "description", "")))
  end

  defp render(%{index: i, qs: qs, revision: rev} = page) do
    q = Enum.at(qs, i)
    selected = Map.get(page.selected, i, [])
    prefix = "ask:#{rev}:"
    options = Enum.with_index(q["options"], 1)
    mode = if q["multiSelect"], do: "Select one or more", else: "Select one"

    details =
      Enum.map_join(options, "\n", fn {o, n} ->
        detail = if o["description"] in [nil, ""], do: "", else: " — " <> o["description"]
        "#{n}. #{o["label"]}#{detail}"
      end)

    text =
      "Claude · #{String.slice(page.id, 0, 8)} · #{i + 1}/#{length(qs)}\n#{q["question"]}\n\n#{details}\n\n#{mode}"

    choices =
      Enum.map(options, fn {o, n} ->
        mark = if n in selected, do: "✅ ", else: ""
        ["#{mark}#{n}. #{String.slice(o["label"], 0, 35)}", prefix <> to_string(n)]
      end)

    back = if i > 0, do: [["← Back", prefix <> "back"]], else: []
    label = if i + 1 == length(qs), do: "Submit", else: "Next →"
    next = if selected == [], do: [], else: [[label, prefix <> "next"]]

    {MessageFormatter.escape_full(text),
     choices ++ back ++ next ++ [["Use terminal", prefix <> "local"]]}
  end

  defp wait(mid, page, deadline) do
    receive do
      :dismiss_questions ->
        :dismissed

      {:answer, ^mid, action, callback} ->
        {_, buttons} = render(page)

        if Enum.any?(buttons, fn [_, data] -> data == "ask:" <> action end) do
          Telegram.answer_callback_query(callback)

          case change(page, List.last(String.split(action, ":"))) do
            :dismissed ->
              :dismissed

            {:ok, answers} ->
              {:ok, answers}

            updated ->
              updated = %{updated | revision: page.revision + 1}
              {text, buttons} = render(updated)

              case Telegram.edit_message_text_with_buttons_with_retry(mid, text, buttons) do
                {:ok, _} -> wait(mid, updated, deadline)
                _ -> wait(mid, page, deadline)
              end
          end
        else
          Telegram.answer_callback_query(callback, "Use the latest buttons")
          wait(mid, page, deadline)
        end
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> :dismissed
    end
  end

  defp change(_, "local"), do: :dismissed
  defp change(page, "back"), do: %{page | index: page.index - 1}

  defp change(%{index: i, qs: qs} = page, "next") when i + 1 < length(qs),
    do: %{page | index: i + 1}

  defp change(page, "next") do
    answers =
      page.qs
      |> Enum.with_index()
      |> Map.new(fn {q, i} ->
        labels =
          Enum.map_join(page.selected[i], ", ", fn n -> Enum.at(q["options"], n - 1)["label"] end)

        {q["question"], labels}
      end)

    {:ok, answers}
  end

  defp change(%{index: i} = page, value) do
    n = String.to_integer(value)
    current = Map.get(page.selected, i, [])

    selected =
      cond do
        Enum.at(page.qs, i)["multiSelect"] != true -> [n]
        n in current -> List.delete(current, n)
        true -> Enum.sort([n | current])
      end

    %{page | selected: Map.put(page.selected, i, selected)}
  end
end

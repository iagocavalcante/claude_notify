"use strict";
const $ = (id) => document.getElementById(id);
const labels = {
  active: "Em atividade",
  idle: "Ociosa",
  waiting_input: "Aguarda resposta",
  awaiting_input: "Aguarda resposta",
  queued: "Na fila",
  running: "Em execução",
  completed: "Concluída",
  failed: "Falhou",
  discarded: "Descartada",
  starting: "Iniciando",
  cleanup_pending: "Remoção pendente",
  cancelling: "Cancelando",
  pending: "Envio pendente",
  retry: "Nova tentativa",
  delivered: "Entregue",
  uncertain: "Entrega incerta",
  sending: "Enviando",
  otp: "Privado · OTP",
  public: "Público",
  tailnet: "Rede privada",
  claude: "Claude Code",
  codex: "Codex",
};
const empty = {
  sessions:
    "Nenhuma sessão aberta. Inicie o Claude Code ou o Codex no terminal.",
  jobs: "Nenhuma tarefa registrada. Use /new no Telegram para escolher um projeto.",
  previews:
    "Nenhum preview ativo. Abra uma tarefa no Telegram e escolha Preview.",
};
const el = (tag, text, className) => {
  const node = document.createElement(tag);
  if (text != null) node.textContent = text;
  if (className) node.className = className;
  return node;
};
const when = (seconds) =>
  seconds
    ? new Date(seconds * 1000).toLocaleString("pt-BR", {
        day: "2-digit",
        month: "short",
        hour: "2-digit",
        minute: "2-digit",
      })
    : "—";
let key = "",
  kind = "sessions",
  page = 1,
  etag = "",
  generation = 0,
  loading = false;
function lock(message = "") {
  generation++;
  key = "";
  etag = "";
  page = 1;
  loading = false;
  $("desk").hidden = $("exit").hidden = true;
  $("rows").replaceChildren();
  $("gate").hidden = false;
  $("key").value = "";
  $("notice").textContent = message;
  $("key").focus();
}
async function request(path, tag) {
  const headers = { Authorization: "Bearer " + key };
  if (tag) headers["If-None-Match"] = tag;
  const response = await fetch("/api/v1/" + path, {
    headers,
    cache: "no-store",
    signal: AbortSignal.timeout(10000),
  });
  if (response.status === 401) throw new Error("denied");
  if (!response.ok && response.status !== 304) throw new Error("unavailable");
  return response;
}
async function detail(item, area) {
  area.replaceChildren(el("p", "Carregando respostas…"));
  try {
    const data = await (await request("sessions/" + item.id)).json();
    area.replaceChildren();
    if (!data.turns.length)
      area.append(el("p", "Ainda não há respostas finais registradas."));
    for (const t of data.turns) {
      area.append(
        el(
          "h3",
          ["Turno " + t.number, when(t.at), labels[t.delivery]]
            .filter(Boolean)
            .join(" · "),
        ),
        el("p", t.answer),
      );
    }
    if (data.progress.length) {
      const more = el("details");
      more.append(el("summary", "Ver progresso recente"));
      for (const note of data.progress) more.append(el("p", note.text));
      area.append(more);
    }
  } catch {
    area.replaceChildren(
      el(
        "p",
        "Não foi possível ler a sessão. Feche e abra o detalhe para tentar de novo.",
      ),
    );
  }
}
function row(item, opened) {
  const article = el("article"),
    session = kind === "sessions",
    preview = kind === "previews";
  const line = el(session ? "summary" : "div", null, session ? "" : "row");
  const name = el("div", item.project, "name");
  const subtitle = preview
    ? [item.provider, labels[item.access], "Tarefa " + item.job]
    : [
        labels[item.engine] || item.engine,
        session ? "Sessão " + item.id.slice(0, 6) : "Tarefa " + item.id,
        session ? labels[item.delivery] : null,
      ];
  name.append(el("small", subtitle.filter(Boolean).join(" · ")));
  const status =
    preview && item.status === "active" ? "Disponível" : labels[item.status];
  line.append(
    name,
    el("span", status || item.status, "status"),
    el("time", preview ? "Expira " + when(item.expires) : when(item.activity)),
  );
  if (item.attention) article.className = "attention";
  if (session) {
    const fold = el("details"),
      area = el("div", null, "turns");
    fold.dataset.session = item.id;
    fold.append(line, area);
    fold.addEventListener("toggle", () => {
      if (fold.open) detail(item, area);
      else area.replaceChildren();
    });
    fold.open = opened.has(item.id);
    article.append(fold);
  } else {
    if (item.url) {
      const link = el("a", "Abrir ↗");
      link.href = item.url;
      link.target = "_blank";
      link.rel = "noopener noreferrer";
      line.append(link);
    }
    article.append(line);
  }
  return article;
}
function render(data) {
  const box = $("rows");
  const opened = new Set(
    [...box.querySelectorAll("details[open]")].map((n) => n.dataset.session),
  );
  const focus = document.activeElement?.parentElement?.dataset.session;
  const groups = new Map();
  for (const item of data.items) {
    const title = item.attention
      ? "Precisa de atenção"
      : kind === "sessions"
        ? item.project
        : kind === "previews"
          ? "Acesso temporário"
          : ["running", "queued"].includes(item.status)
            ? "Em andamento"
            : "Histórico";
    if (!groups.has(title)) groups.set(title, []);
    groups.get(title).push(item);
  }
  box.replaceChildren();
  if (!data.total) box.append(el("p", empty[kind], "empty"));
  for (const [title, items] of [...groups].sort(
    ([a], [b]) =>
      Number(b === "Precisa de atenção") - Number(a === "Precisa de atenção"),
  )) {
    box.append(
      el("h2", title, title === "Precisa de atenção" ? "attention" : ""),
    );
    items.forEach((item) => box.append(row(item, opened)));
  }
  if (focus)
    box
      .querySelector('details[data-session="' + focus + '"] > summary')
      ?.focus({ preventScroll: true });
  $("catalog").hidden = data.ready && data.catalog === "ready";
  $("catalog").textContent = !data.ready
    ? "Sessões indisponíveis. Verifique o arquivo de recuperação."
    : data.catalog === "warming"
      ? "Atualizando a lista de projetos…"
      : "Catálogo desatualizado. Nova tentativa automática.";
  const pages = Math.ceil(data.total / data.limit);
  $("pager").hidden = pages <= 1;
  $("pages").textContent = page + " de " + pages;
  $("previous").disabled = page === 1;
  $("next").disabled = page >= pages;
}
async function refresh(force = false) {
  if (!key || (loading && !force)) return;
  const current = ++generation;
  loading = true;
  try {
    const response = await request(kind + "?page=" + page, force ? "" : etag);
    const data = response.status === 304 ? null : await response.json();
    if (current !== generation) return;
    if (data && page > 1 && !data.items.length) {
      page--;
      return refresh(true);
    }
    if (data) {
      render(data);
      etag = response.headers.get("etag");
    }
    $("gate").hidden = true;
    $("desk").hidden = $("exit").hidden = false;
    $("key").value = "";
    $("notice").textContent = "";
    $("fresh").textContent =
      "Verificado às " + new Date().toLocaleTimeString("pt-BR");
  } catch (error) {
    if (current !== generation) return;
    if (error.message === "denied")
      lock("Chave inválida. Confira o arquivo de acesso local.");
    else
      $("notice").textContent =
        "Sem conexão. Os dados podem estar desatualizados. Tente novamente.";
  } finally {
    if (current === generation) loading = false;
  }
}
$("login").onsubmit = (e) => {
  e.preventDefault();
  key = $("key").value.trim();
  refresh(true);
};
$("exit").onclick = () => lock();
$("refresh").onclick = () => refresh(true);
function change(next, number) {
  kind = next;
  page = number;
  etag = "";
  document
    .querySelectorAll("[data-kind]")
    .forEach((b) =>
      b.setAttribute("aria-pressed", String(b.dataset.kind === kind)),
    );
  $("rows").replaceChildren(el("p", "Carregando…", "empty"));
  $("pager").hidden = true;
  refresh(true);
}
document
  .querySelectorAll("[data-kind]")
  .forEach((b) => (b.onclick = () => change(b.dataset.kind, 1)));
$("previous").onclick = () => change(kind, page - 1);
$("next").onclick = () => change(kind, page + 1);
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) refresh();
});
window.addEventListener("pagehide", () => lock());
setInterval(() => {
  if (!document.hidden) refresh();
}, 8000);

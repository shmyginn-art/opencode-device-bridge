#!/usr/bin/env node
// MCP-мост между устройствами: оборачивает HTTP API удалённого OpenCode.
// Инструменты: remote_sessions, remote_send, remote_messages.
// Конфигурация через env: REMOTE_OPENCODE_URL, REMOTE_OPENCODE_PASSWORD.
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

const BASE = (process.env.REMOTE_OPENCODE_URL || "").replace(/\/+$/, "");
const PASSWORD = process.env.REMOTE_OPENCODE_PASSWORD || "";
const AUTH = "Basic " + Buffer.from(`opencode:${PASSWORD}`).toString("base64");

if (!BASE || !PASSWORD) {
  console.error("device-bridge: нужны REMOTE_OPENCODE_URL и REMOTE_OPENCODE_PASSWORD");
  process.exit(1);
}
if (!/^https?:\/\/[^@\s]+$/i.test(BASE)) {
  console.error("device-bridge: REMOTE_OPENCODE_URL должен быть http(s):// без userinfo");
  process.exit(1);
}
function isPrivateHost(u) {
  try {
    const h = new URL(u).hostname.replace(/^\[|\]$/g, "");
    if (h === "localhost" || h === "::1") return true;
    if (/^127\./.test(h) || /^10\./.test(h) || /^192\.168\./.test(h)) return true;
    if (/^172\.(1[6-9]|2\d|3[01])\./.test(h)) return true;
    if (/^2[56]\./.test(h)) return true; // VPN-диапазоны Radmin/Hamachi
    return false;
  } catch { return false; }
}
if (/^http:\/\//i.test(BASE) && !isPrivateHost(BASE)) {
  console.error("device-bridge: ВНИМАНИЕ - basic-auth по HTTP на не-приватный адрес передаётся без шифрования");
}

async function api(method, path, body, timeoutMs = 60000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  let res, text;
  try {
    res = await fetch(`${BASE}${path}`, {
      method,
      headers: {
        Authorization: AUTH,
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      redirect: "error",
      signal: ctrl.signal,
    });
    text = await res.text();
  } catch (e) {
    if (e && e.name === "AbortError") {
      const err = new Error(`${method} ${path}: таймаут (${timeoutMs} мс)`);
      err.name = "AbortError";
      throw err;
    }
    // прокидываем причину сетевой ошибки (ECONNREFUSED и т.п.) для диагностики
    const cause = e && e.cause && e.cause.message ? ` (${e.cause.message})` : "";
    throw new Error(`${method} ${path}: ${e.message}${cause}`);
  } finally {
    clearTimeout(timer);
  }
  if (!res.ok) {
    // не пробрасываем тело ответа целиком - там могут быть данные сессии
    let detail = "";
    try {
      const j = JSON.parse(text);
      const d = j.message || (j.error && j.error.message) || "";
      if (typeof d === "string") detail = d;
    } catch { }
    throw new Error(`HTTP ${res.status}${detail ? ": " + detail.slice(0, 200) : ""}`);
  }
  return text ? JSON.parse(text) : null;
}

function textOf(msg) {
  if (msg.type !== "assistant") return null;
  const t = (msg.content || [])
    .filter((p) => p.type === "text")
    .map((p) => p.text)
    .join("\n");
  return t.trim() ? t : null;
}

// ID сессии подставляется в URL - допускаем только безопасные символы.
function checkSid(id) {
  if (typeof id !== "string" || !/^[A-Za-z0-9_-]+$/.test(id)) {
    throw new Error(`Некорректный ID сессии: ${id}`);
  }
  return encodeURIComponent(id);
}

const server = new McpServer({ name: "device-bridge", version: "1.0.0" });

server.tool(
  "remote_sessions",
  "Список сессий на удалённом OpenCode (id, заголовок).",
  { limit: z.number().int().positive().max(100).optional().describe("Сколько последних сессий показать (по умолчанию 10)") },
  async ({ limit }) => {
    const n = limit ?? 10;
    const r = await api("GET", `/api/session?limit=${n}&order=desc`);
    const list = (r?.data || []).slice(0, n);
    const text = list.map((s) => `${s.id}  ${s.title ?? ""}`).join("\n") || "(нет сессий)";
    return { content: [{ type: "text", text }] };
  }
);

server.tool(
  "remote_send",
  "Отправить задачу агенту на удалённом OpenCode и вернуть его ответ. Если session не указан — создаётся новая сессия.",
  {
    prompt: z.string().trim().min(1).max(200000).describe("Текст задачи"),
    session: z.string().optional().describe("ID существующей сессии (ses_...)"),
    title: z.string().max(200).optional().describe("Заголовок новой сессии"),
    wait: z.boolean().optional().describe("Ждать ответа агента (по умолчанию true)"),
    timeout_sec: z.number().int().positive().max(3600).optional().describe("Сколько ждать ответа (по умолчанию 300)"),
  },
  async ({ prompt, session, title, wait, timeout_sec }) => {
    const lines = [];
    let sid = session;
    if (!sid) {
      const s = await api("POST", "/api/session", { title: title ?? prompt.slice(0, 60) });
      if (!s || !s.data || !s.data.id) throw new Error("Сервер не вернул созданную сессию");
      sid = s.data.id;
      lines.push(`session: ${sid}`);
    }
    const sidPath = checkSid(sid);
    const deadline = Date.now() + Math.min((timeout_sec ?? 300) * 1000, 3600 * 1000);
    // запоминаем самое новое assistant-сообщение ДО отправки, чтобы не вернуть старый ответ
    const beforeResp = await api("GET", `/api/session/${sidPath}/message?limit=5&order=desc&type=assistant`);
    const beforeId = (beforeResp?.data || []).length ? beforeResp.data[0].id : null;
    await api("POST", `/api/session/${sidPath}/prompt`, wait === false ? { text: prompt, resume: false } : { text: prompt }, Math.max(1000, Math.min(60000, deadline - Date.now())));
    if (wait === false) {
      lines.push("задача поставлена в очередь (resume:false)");
    } else {
      let waitFailed = false;
      try {
        await api("POST", `/api/experimental/session/${sidPath}/wait`, undefined, Math.max(1000, deadline - Date.now()));
      } catch (e) {
        if (e && /HTTP (401|403)/.test(e.message)) throw e;
        waitFailed = true;
        if (e && /HTTP 404/.test(e.message)) lines.push("(wait недоступен (404) - опрашиваю сообщения)");
        else lines.push(e && e.name === "AbortError" ? "(ожидание прервано по таймауту)" : `(wait error: ${e.message})`);
      }
      // ждём появления НОВОГО финального assistant-сообщения: промежуточные шаги с tool-calls пропускаем.
      // Минимум одно чтение выполняется всегда, даже если wait съел весь дедлайн.
      let finalMsg = null;
      let fallback = null;
      let lastErr = null;
      do {
        const remain = Math.max(1000, Math.min(60000, deadline - Date.now()));
        try {
          const r = await api("GET", `/api/session/${sidPath}/message?limit=10&order=desc&type=assistant`, undefined, remain);
          lastErr = null;
          for (const m of r?.data || []) {
            if (m.id === beforeId) break;
            if (!fallback && textOf(m)) fallback = m;
            if (m.finish && m.finish !== "tool-calls") { finalMsg = m; break; }
          }
        } catch (e) {
          if (e && /HTTP (401|403)/.test(e.message)) throw e;
          lastErr = e; // временная ошибка - повторяем до дедлайна, но запомним причину
        }
        if (finalMsg || Date.now() >= deadline) break;
        await new Promise((res) => setTimeout(res, 1500));
      } while (true);
      const last = finalMsg || fallback;
      if (!last) {
        const base = waitFailed ? "(нет нового ответа после ошибки ожидания)" : "(нет нового текстового ответа)";
        lines.push(lastErr ? `${base} - последняя ошибка опроса: ${lastErr.message}` : base);
      } else if (last.finish === "error" && last.error) {
        lines.push(`(агент завершился с ошибкой: ${JSON.stringify(last.error).slice(0, 300)})`);
      } else {
        lines.push(textOf(last) || "(последний ответ без текста)");
      }
    }
    return { content: [{ type: "text", text: lines.join("\n") }] };
  }
);

server.tool(
  "remote_messages",
  "Последние сообщения сессии на удалённом OpenCode.",
  {
    session: z.string().describe("ID сессии (ses_...)"),
    tail: z.number().int().positive().max(100).optional().describe("Сколько последних сообщений (по умолчанию 5)"),
  },
  async ({ session, tail }) => {
    const n = tail ?? 5;
    const r = await api("GET", `/api/session/${checkSid(session)}/message?limit=${n}&order=desc`);
    // API отдаёт сообщения новыми первыми - разворачиваем в хронологию
    const msgs = [...(r?.data || [])].slice(0, n).reverse();
    const out = [];
    for (const m of msgs) {
      if (m.type === "user") {
        const t = m.text || ((m.content || []).filter((p) => p.type === "text").map((p) => p.text).join("\n"));
        out.push(`[user] ${t}`);
      }
      else {
        const t = textOf(m);
        if (t) out.push(`[assistant] ${t}`);
      }
    }
    return { content: [{ type: "text", text: out.join("\n\n") || "(пусто)" }] };
  }
);

const transport = new StdioServerTransport();
await server.connect(transport);

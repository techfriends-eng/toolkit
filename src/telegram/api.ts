import { splitTelegram, splitTelegramHtml } from "./text.ts";

/**
 * Минимальный клиент Bot API: один `call` и `sendMessage` с темами и нарезкой.
 * Токен и fetch передаются при создании, поэтому клиент тестируется без сети
 * и не держит глобального состояния (handbook standards/04-code-style.md).
 */

const API = "https://api.telegram.org";

export type TelegramClient = {
  call<T = unknown>(method: string, params?: Record<string, unknown>): Promise<T>;
  sendMessage(msg: SendMessage): Promise<{ messageIds: number[] }>;
};

export type SendMessage = {
  chatId: string | number;
  text: string;
  /** Тема супергруппы. Не задана или 0 — сообщение уходит в General. */
  threadId?: number | null;
  parseMode?: "HTML" | "MarkdownV2" | null;
  /** Кнопки вешаются только на последний кусок длинного сообщения. */
  replyMarkup?: unknown;
  disablePreview?: boolean;
  /**
   * Продолжить длинное сообщение после сбоя: `messageIds` из ошибки прошлого вызова с тем же текстом. Столько первых
   * кусков пропускается, и в ответе их номера стоят первыми.
   */
  sentIds?: readonly number[];
};

export class TelegramError extends Error {
  // Поля объявлены явно: parameter properties (`constructor(readonly x)`) node --experimental-strip-types
  // не поддерживает. handbook gotchas/typescript-node.md#strip-types
  readonly method: string;
  readonly code: number | undefined;
  /** Код 429: сколько секунд просит подождать Telegram. */
  readonly retryAfter: number | undefined;
  /** Куски длинного `sendMessage`, ушедшие до сбоя: повтор целиком прислал бы их дублями. */
  readonly messageIds: number[] = [];
  constructor(method: string, code: number | undefined, description: string, retryAfter?: number) {
    super(`Telegram ${method}: ${description}`);
    this.method = method;
    this.code = code;
    this.retryAfter = retryAfter;
  }
}

/**
 * Номера кусков, ушедших до сбоя `sendMessage`: они есть и у сетевой ошибки, не только у `TelegramError`. Таймаут и
 * 5xx — случай неясный: последний кусок мог дойти без ответа, и продолжение с `sentIds` пришлёт его ещё раз.
 */
export function sentMessageIds(err: unknown): number[] {
  const ids = (err as { messageIds?: unknown } | null | undefined)?.messageIds;
  return Array.isArray(ids) ? (ids as number[]) : [];
}

export function createTelegram(opts: {
  token: string;
  fetch?: typeof fetch;
  timeoutMs?: number;
  /**
   * Сколько один `call` или весь `sendMessage` ждёт по 429 в сумме, мс (60 000). Telegram такой вызов не выполнил, поэтому повтор дубля не даёт,
   * а без него длинное сообщение обрывалось на середине. Просит дольше или 0 — сразу TelegramError с `retryAfter`.
   */
  maxFloodWaitMs?: number;
  /** Пауза; подменяется в тестах. */
  sleep?: (ms: number) => Promise<void>;
}): TelegramClient {
  const doFetch = opts.fetch ?? fetch;
  const timeoutMs = opts.timeoutMs ?? 20_000;
  const maxFloodWaitMs = opts.maxFloodWaitMs ?? 60_000;
  const sleep = opts.sleep ?? ((ms: number) => new Promise<void>((done) => setTimeout(done, ms)));

  const call = <T>(method: string, params: Record<string, unknown> = {}): Promise<T> =>
    callWithin<T>(method, params, { left: maxFloodWaitMs });

  /** `budget` общий у кусков одного сообщения: иначе каждый ждал бы свой предел. */
  async function callWithin<T>(
    method: string,
    params: Record<string, unknown>,
    budget: { left: number },
  ): Promise<T> {
    for (;;) {
      try {
        return await callOnce<T>(method, params);
      } catch (err) {
        const wait = err instanceof TelegramError ? (err.retryAfter ?? 0) * 1000 : 0;
        if (wait <= 0 || wait > budget.left) throw err;
        budget.left -= wait;
        await sleep(wait);
      }
    }
  }

  async function callOnce<T>(method: string, params: Record<string, unknown>): Promise<T> {
    const res = await doFetch(`${API}/bot${opts.token}/${method}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(params),
      signal: AbortSignal.timeout(timeoutMs),
    });
    const body = await res.text();
    let json: {
      ok: boolean;
      result?: T;
      error_code?: number;
      description?: string;
      parameters?: { retry_after?: unknown };
    } | null;
    try {
      json = JSON.parse(body);
    } catch {
      // 502 прокси приходит страницей HTML: код нужен вызывающему, чтобы отличить сбой от отказа.
      throw new TelegramError(method, res.status, `HTTP ${res.status}, ответ не JSON`);
    }
    if (!json?.ok) {
      const after = json?.error_code === 429 ? json.parameters?.retry_after : undefined;
      throw new TelegramError(
        method,
        json?.error_code,
        json?.description ?? `HTTP ${res.status}`,
        // Дробное или не число — ответ испорчен: доли секунды почти не тратят запас ожидания, и повторы шли бы без конца.
        typeof after === "number" && Number.isInteger(after) && after > 0 ? after : undefined,
      );
    }
    return json.result as T;
  }

  async function sendMessage(msg: SendMessage): Promise<{ messageIds: number[] }> {
    const parseMode = msg.parseMode === undefined ? "HTML" : msg.parseMode;
    const chunks = parseMode === "HTML" ? splitTelegramHtml(msg.text) : splitTelegram(msg.text);
    const messageIds: number[] = [...(msg.sentIds ?? [])];
    const budget = { left: maxFloodWaitMs };
    for (const [i, chunk] of chunks.entries()) {
      if (i < messageIds.length) continue;
      const params: Record<string, unknown> = {
        chat_id: msg.chatId,
        text: chunk,
        disable_web_page_preview: msg.disablePreview ?? true,
      };
      // General не принимает message_thread_id — поле только для заданной темы.
      // handbook gotchas/telegram.md#general-topic
      if (msg.threadId) params.message_thread_id = msg.threadId;
      if (parseMode) params.parse_mode = parseMode;
      if (msg.replyMarkup && i === chunks.length - 1) params.reply_markup = msg.replyMarkup;
      try {
        const sent = await callWithin<{ message_id: number }>("sendMessage", params, budget);
        messageIds.push(sent.message_id);
      } catch (err) {
        throw err instanceof Error ? Object.assign(err, { messageIds }) : err;
      }
    }
    return { messageIds };
  }

  return { call, sendMessage };
}

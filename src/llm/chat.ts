/**
 * Вызов OpenAI-совместимого chat completions (xAI, OpenRouter) с повторами и подключаемым кэшем.
 *
 * - Повтор только на 429, 5xx и сетевых сбоях, с нарастающей паузой: случайный отказ провайдера
 *   не должен ронять задачу (handbook gotchas/llm.md#retries). 4xx кроме 429 не повторяются.
 * - Кэш — снаружи (`get`/`set`): где его хранить, решает проект. Ключ строит `buildCacheKey`
 *   с версией промпта (gotchas/llm.md#cache-key).
 * - Окончательный отказ — `null`, а не исключение: у вызывающего всегда есть запасной путь
 *   (шаблон, простая подпись). Фиктивный текст вместо ответа модели не подставляется.
 * - Исключение — коды из `throwOn`: `ChatHttpError` с кодом и текстом провайдера. Нужно, когда отказ не
 *   случайный и запасной путь бессмыслен: 402 OpenRouter — кончился баланс, 401/403 — ключ. Без `throwOn`
 *   поведение прежнее, код и начало тела ответа видны в логе.
 * - Пустой ответ — тоже `null`, но он оплачен (рассуждение съело maxTokens). Расход отдаёт `onEmpty`.
 */

export type ChatCache = {
  get(key: string): Promise<string | null>;
  set(key: string, value: string): Promise<void>;
};

/**
 * Часть сообщения пользователя в формате OpenAI/OpenRouter. `video_url` со ссылкой на YouTube
 * OpenRouter передаёт Gemini (Google AI Studio): видео читает Google, а не вызывающий.
 */
export type ChatContentPart =
  | { type: "text"; text: string }
  | { type: "image_url"; image_url: { url: string } }
  | { type: "video_url"; video_url: { url: string } };

export type ChatRequest = {
  model: string;
  system: string;
  /** Текст или части сообщения (текст, картинка, видео). */
  user: string | ChatContentPart[];
  maxTokens: number;
  /** Ключ кэша; без него кэш не используется. */
  cacheKey?: string;
  headers?: Record<string, string>;
  timeoutMs?: number;
  /** Дополнительные поля тела запроса провайдера, например `reasoning` и `usage` у OpenRouter. */
  body?: Record<string, unknown>;
};

/** Ответ с расходом: нужен, когда вызов оплачивается и журналируется (конвейеры генерации). */
export type ChatResult = {
  text: string;
  /** Модель из ответа провайдера (у OpenRouter с fallback может отличаться от запрошенной). */
  model: string;
  /** `length` — ответ обрезан по maxTokens, текст неполный, но оплачен. `cache` — взят из кэша. */
  finishReason: string;
  usage: {
    promptTokens: number;
    completionTokens: number;
    reasoningTokens: number;
    costUsd: number;
  };
};

export type ChatClient = {
  complete(req: ChatRequest): Promise<string | null>;
  completeDetailed(req: ChatRequest): Promise<ChatResult | null>;
};

type Payload = {
  model?: string;
  /** OpenRouter: сбой провайдера после начала ответа приходит с HTTP 200, код — внутри. */
  error?: { code?: unknown; message?: unknown };
  choices?: { message?: { content?: unknown }; finish_reason?: string }[];
  usage?: {
    prompt_tokens?: number;
    completion_tokens?: number;
    cost?: number;
    cost_in_usd_ticks?: number;
    cost_in_nano_usd?: number;
    completion_tokens_details?: { reasoning_tokens?: number };
  };
};

/** Отказ провайдера с кодом из `throwOn`. `body` — текст ответа, обрезанный до 500 символов. */
export class ChatHttpError extends Error {
  readonly status: number;
  readonly body: string;
  constructor(status: number, body: string) {
    super(`HTTP ${status}${body ? `: ${body}` : ""}`);
    this.name = "ChatHttpError";
    this.status = status;
    this.body = body;
  }
}

/** Текст ошибки провайдера: `error.message` из JSON OpenRouter/OpenAI, иначе тело как есть. */
export function providerMessage(body: string): string {
  try {
    const msg = (JSON.parse(body) as { error?: { message?: unknown } }).error?.message;
    if (typeof msg === "string" && msg) return msg;
  } catch {
    // не JSON — отдаём как есть
  }
  return body.trim();
}

const BODY_LIMIT = 500;

const NO_USAGE = { promptTokens: 0, completionTokens: 0, reasoningTokens: 0, costUsd: 0 };

/**
 * Стоимость запроса в $: OpenRouter — `usage.cost`, xAI — `cost_in_usd_ticks` (1e10 тиков в долларе) или
 * `cost_in_nano_usd`. Нет ни одного поля — 0: токены в журнале останутся, $ досчитается по прайсу.
 */
export function usageCostUsd(u: NonNullable<Payload["usage"]>): number {
  if (typeof u.cost === "number") return u.cost;
  if (typeof u.cost_in_usd_ticks === "number") return u.cost_in_usd_ticks / 1e10;
  if (typeof u.cost_in_nano_usd === "number") return u.cost_in_nano_usd / 1e9;
  return 0;
}

const RETRYABLE = (status: number) => status === 429 || status >= 500;

export function createChat(opts: {
  /** Например `https://api.x.ai/v1` или `https://openrouter.ai/api/v1`. */
  baseUrl: string;
  apiKey: string;
  cache?: ChatCache;
  /** Всего попыток, по умолчанию 3. */
  attempts?: number;
  /** Пауза перед n-й повторной попыткой: backoffMs × n. По умолчанию 15 с. */
  backoffMs?: number;
  fetch?: typeof fetch;
  sleep?: (ms: number) => Promise<void>;
  log?: (line: string) => void;
  /**
   * Коды, на которых вызов бросает `ChatHttpError` вместо `null`, например `[401, 402, 403]`.
   * Повторов на них нет. По умолчанию пусто — прежнее поведение.
   */
  throwOn?: readonly number[];
  /**
   * Модель ответила пустым текстом: вызов вернёт `null`, но токены оплачены. Сюда приходит расход (`text` пустой),
   * его пишут в журнал с `ok: false`. Сбой обработчика вызов не роняет.
   */
  onEmpty?: (res: ChatResult, req: ChatRequest) => void | Promise<void>;
}): ChatClient {
  const doFetch = opts.fetch ?? fetch;
  const attempts = opts.attempts ?? 3;
  const backoffMs = opts.backoffMs ?? 15_000;
  const sleep = opts.sleep ?? ((ms: number) => new Promise((r) => setTimeout(r, ms)));
  const log = opts.log ?? ((line: string) => console.info(`[llm] ${line}`));
  const throwOn = new Set(opts.throwOn ?? []);
  const url = `${opts.baseUrl.replace(/\/+$/, "")}/chat/completions`;

  async function readCache(key: string | undefined): Promise<string | null> {
    if (!key || !opts.cache) return null;
    try {
      return await opts.cache.get(key);
    } catch (err) {
      // Кэш — ускорение, а не условие работы: его сбой не должен ронять вызов.
      log(`cache read skipped: ${(err as Error).message}`);
      return null;
    }
  }

  async function writeCache(key: string | undefined, value: string): Promise<void> {
    if (!key || !opts.cache) return;
    try {
      await opts.cache.set(key, value);
    } catch (err) {
      log(`cache write skipped: ${(err as Error).message}`);
    }
  }

  async function callOnce(
    req: ChatRequest,
  ): Promise<{ result: ChatResult | null; retry: boolean; error?: ChatHttpError }> {
    let res: Response;
    try {
      res = await doFetch(url, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${opts.apiKey}`,
          ...(req.headers ?? {}),
        },
        body: JSON.stringify({
          ...(req.body ?? {}),
          model: req.model,
          max_tokens: req.maxTokens,
          messages: [
            { role: "system", content: req.system },
            { role: "user", content: req.user },
          ],
        }),
        signal: AbortSignal.timeout(req.timeoutMs ?? 45_000),
      });
    } catch (err) {
      log(`network error: ${(err as Error).message}`);
      return { result: null, retry: true };
    }
    if (!res.ok) {
      const body = providerMessage(await res.text().catch(() => "")).slice(0, BODY_LIMIT);
      log(`HTTP ${res.status}${body ? `: ${body}` : ""}`);
      if (throwOn.has(res.status)) {
        return { result: null, retry: false, error: new ChatHttpError(res.status, body) };
      }
      return { result: null, retry: RETRYABLE(res.status) };
    }
    let payload: Payload;
    try {
      payload = ((await res.json()) ?? {}) as Payload;
    } catch (err) {
      // Обрыв или таймаут на теле, HTML вместо JSON: тот же случайный сбой, что и до заголовков.
      log(`bad response body: ${(err as Error).message}`);
      return { result: null, retry: true };
    }
    const choice = payload.choices?.[0];
    const content = choice?.message?.content;
    // Часть провайдеров отдаёт текст массивом частей `[{ type: "text", text }]`.
    const parts = Array.isArray(content) ? (content as { text?: unknown }[]) : [];
    const joined = parts.map((p) => (typeof p?.text === "string" ? p.text : "")).join("");
    const text = (typeof content === "string" ? content : joined).trim();
    if (!text && payload.error) {
      const status = Number(payload.error.code) || 502;
      const body = String(payload.error.message ?? "").slice(0, BODY_LIMIT);
      log(`HTTP 200, error ${status}${body ? `: ${body}` : ""}`);
      if (throwOn.has(status)) {
        return { result: null, retry: false, error: new ChatHttpError(status, body) };
      }
      return { result: null, retry: RETRYABLE(status) };
    }
    const u = payload.usage ?? {};
    const result: ChatResult = {
      text,
      model: payload.model || req.model,
      finishReason: choice?.finish_reason ?? "stop",
      usage: {
        promptTokens: u.prompt_tokens ?? 0,
        completionTokens: u.completion_tokens ?? 0,
        reasoningTokens: u.completion_tokens_details?.reasoning_tokens ?? 0,
        costUsd: usageCostUsd(u),
      },
    };
    if (text) return { result, retry: false };
    log(
      `empty answer: finish=${result.finishReason} tokens=${result.usage.completionTokens} cost=$${result.usage.costUsd}`,
    );
    try {
      await opts.onEmpty?.(result, req);
    } catch (err) {
      log(`onEmpty failed: ${(err as Error).message}`);
    }
    return { result: null, retry: false };
  }

  async function run(req: ChatRequest): Promise<ChatResult | null> {
    if (!opts.apiKey) return null;
    const cached = await readCache(req.cacheKey);
    if (cached) {
      log(`cache hit ${req.cacheKey?.slice(0, 8)}`);
      return { text: cached, model: req.model, finishReason: "cache", usage: NO_USAGE };
    }
    for (let attempt = 1; attempt <= attempts; attempt++) {
      const { result, retry, error } = await callOnce(req);
      if (error) throw error;
      if (result) {
        // Обрезанный ответ в кэш не кладём: следующий вызов должен получить полный.
        if (result.finishReason !== "length") await writeCache(req.cacheKey, result.text);
        return result;
      }
      if (!retry || attempt === attempts) return null;
      await sleep(backoffMs * attempt);
    }
    return null;
  }

  return {
    async complete(req) {
      return (await run(req))?.text ?? null;
    },
    completeDetailed: run,
  };
}

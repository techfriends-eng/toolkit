import { readFile } from "node:fs/promises";
import { decodeEntities } from "../ingest/entities.ts";

/**
 * Клиент WordPress REST API. Адрес сайта, тип записи и таймаут — параметры клиента, креды —
 * параметр каждого вызова: у чтения, публикации и медиатеки разные технические пользователи
 * (handbook gotchas/wordpress.md#publish-user). Перенесено из stack-radar `src/lib/wp/client.ts`.
 */

export type WpCredentials = {
  username: string;
  /** Application Password. Пробелы внутри значимы — WordPress выдаёт его группами. */
  appPassword: string;
};

export type WpEntry = {
  id: number;
  link: string;
  slug: string;
  status: string;
};

export type WpMedia = {
  id: number;
  sourceUrl: string;
};

export type CreateEntryInput = {
  title: string;
  slug: string;
  contentHtml: string;
  excerpt?: string;
  categories?: number[];
  /** Метки (id), см. `ensureTags`. */
  tags?: number[];
  featuredMedia?: number;
  status: "draft" | "publish";
  /** Поля Yoast и прочие meta. Работают, только если тип записи отдаёт `meta` в REST. */
  meta?: Record<string, string>;
};

export type UpdateEntryInput = {
  /** Не задан — заголовок записи остаётся как есть (правка только тела, например ссылок). */
  title?: string;
  contentHtml: string;
  excerpt?: string;
  /** Обложка. Не задана — обложка записи остаётся как есть. */
  featuredMedia?: number;
  /** Метки (id). Заданы — заменяют метки записи целиком, `[]` снимает все. */
  tags?: number[];
  meta?: Record<string, string>;
};

export class WpError extends Error {
  readonly status: number;
  readonly body: string;

  constructor(message: string, status: number, body: string) {
    super(`${message} (HTTP ${status}): ${body.slice(0, 500)}`);
    this.name = "WpError";
    this.status = status;
    this.body = body;
  }
}

export type WpClient = ReturnType<typeof createWp>;

export function createWp(opts: {
  baseUrl: string;
  /** REST base типа записи: `posts`, `encyclopedia` и т. п. */
  postType?: string;
  timeoutMs?: number;
  fetch?: typeof fetch;
}) {
  const base = opts.baseUrl.replace(/\/+$/, "");
  const type = opts.postType ?? "posts";
  const timeoutMs = opts.timeoutMs ?? 20_000;
  const doFetch = opts.fetch ?? fetch;

  function authHeader(creds: WpCredentials): string {
    const raw = `${creds.username}:${creds.appPassword}`;
    return `Basic ${Buffer.from(raw, "utf8").toString("base64")}`;
  }

  async function wpFetch(
    path: string,
    creds: WpCredentials | null,
    init: RequestInit = {},
  ): Promise<{ status: number; text: string }> {
    const res = await doFetch(`${base}/wp-json/wp/v2/${path.replace(/^\/+/, "")}`, {
      ...init,
      // За 301 и 302 (http→https, www) fetch повторяет POST как GET: WordPress отдаёт прежнюю запись с кодом 200,
      // и несостоявшаяся правка выглядит успехом. Запись по редиректу не ходит: код 3xx станет WpError.
      ...(init.method === "POST" || init.method === "DELETE" ? { redirect: "manual" } : {}),
      headers: {
        Accept: "application/json",
        ...(creds ? { Authorization: authHeader(creds) } : {}),
        ...(init.headers ?? {}),
      },
      signal: AbortSignal.timeout(timeoutMs),
    });
    return { status: res.status, text: await res.text() };
  }

  function parseJson(text: string, what: string, status: number): unknown {
    try {
      return JSON.parse(text);
    } catch {
      throw new WpError(`${what}: ответ не JSON`, status, text);
    }
  }

  function toEntry(raw: Record<string, unknown>): WpEntry {
    return {
      id: Number(raw.id),
      link: String(raw.link ?? ""),
      slug: String(raw.slug ?? ""),
      status: String(raw.status ?? ""),
    };
  }

  function firstEntry(text: string, what: string, status: number): WpEntry | null {
    const rows = parseJson(text, what, status);
    // Объект вместо списка — не «записи нет»: по такому ответу вызывающий создал бы дубль.
    if (!Array.isArray(rows)) throw new WpError(`${what}: ответ не список`, status, text);
    if (rows.length === 0) return null;
    return toEntry(rows[0] as Record<string, unknown>);
  }

  async function writeEntry(
    path: string,
    payload: Record<string, unknown>,
    creds: WpCredentials,
    what: string,
    okStatuses: number[],
  ): Promise<WpEntry> {
    const { status, text } = await wpFetch(path, creds, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    if (!okStatuses.includes(status)) throw new WpError(what, status, text);
    const raw = parseJson(text, what, status) as Record<string, unknown>;
    if (!raw?.id) throw new WpError(`${what}: нет id в ответе`, status, text);
    return toEntry(raw);
  }

  return {
    /**
     * Запись с ТОЧНО таким slug в любом статусе. Авторизованно и с `status=any&context=edit`:
     * неавторизованный запрос видит только `publish`, и без этой проверки WordPress на занятый
     * slug молча создаёт дубль с `-2`.
     */
    async findEntry(slug: string, creds: WpCredentials): Promise<WpEntry | null> {
      const q = `${type}?slug=${encodeURIComponent(slug)}&status=any&context=edit&_fields=id,link,slug,status`;
      const { status, text } = await wpFetch(q, creds);
      if (status !== 200) throw new WpError("findEntry", status, text);
      return firstEntry(text, "findEntry", status);
    },

    /** Создаёт запись. Адрес берётся из `link` ответа: формулы по slug врут (рубрика, тип). */
    createEntry(input: CreateEntryInput, creds: WpCredentials): Promise<WpEntry> {
      const payload: Record<string, unknown> = {
        title: input.title,
        slug: input.slug,
        content: input.contentHtml,
        status: input.status,
      };
      if (input.categories) payload.categories = input.categories;
      if (input.tags?.length) payload.tags = input.tags;
      if (input.excerpt) payload.excerpt = input.excerpt;
      if (input.featuredMedia) payload.featured_media = input.featuredMedia;
      if (input.meta && Object.keys(input.meta).length > 0) payload.meta = input.meta;
      return writeEntry(type, payload, creds, "createEntry", [200, 201]);
    },

    /** Частичное обновление: тело и, если заданы, заголовок, excerpt, meta. Slug, статус и обложку не трогает. */
    updateEntry(id: number, input: UpdateEntryInput, creds: WpCredentials): Promise<WpEntry> {
      const payload: Record<string, unknown> = { content: input.contentHtml };
      if (input.title !== undefined) payload.title = input.title;
      if (input.tags) payload.tags = input.tags;
      if (input.excerpt) payload.excerpt = input.excerpt;
      if (input.featuredMedia) payload.featured_media = input.featuredMedia;
      if (input.meta && Object.keys(input.meta).length > 0) payload.meta = input.meta;
      return writeEntry(`${type}/${id}`, payload, creds, "updateEntry", [200]);
    },

    /**
     * В корзину: DELETE без `force`, запись восстанавливается из админки. Ответ — запись со статусом
     * `trash`; другой статус — ошибка, а не тихий успех. Тип без корзины WordPress отклоняет с 501.
     */
    async trashEntry(id: number, creds: WpCredentials): Promise<WpEntry> {
      const { status, text } = await wpFetch(`${type}/${id}`, creds, { method: "DELETE" });
      if (status !== 200) throw new WpError("trashEntry", status, text);
      const entry = toEntry(parseJson(text, "trashEntry", status) as Record<string, unknown>);
      if (entry.status !== "trash") {
        throw new WpError("trashEntry: запись не в корзине", status, text);
      }
      return entry;
    },

    /** Статус записи — защитная проверка перед публикацией: тронутую руками запись не публикуем. */
    async getEntryStatus(id: number, creds: WpCredentials): Promise<WpEntry> {
      const { status, text } = await wpFetch(
        `${type}/${id}?context=edit&_fields=id,link,slug,status`,
        creds,
      );
      if (status !== 200) throw new WpError("getEntryStatus", status, text);
      return toEntry(parseJson(text, "getEntryStatus", status) as Record<string, unknown>);
    },

    /**
     * draft → publish; если статус не сменился — ошибка, а не тихий успех. С `dateGmt` в будущем
     * WordPress ставит запись в расписание (`future`), в прошлом — публикует задним числом.
     */
    async publishEntry(
      id: number,
      creds: WpCredentials,
      opts: { dateGmt?: string } = {},
    ): Promise<WpEntry> {
      const payload: Record<string, unknown> = { status: "publish" };
      if (opts.dateGmt) payload.date_gmt = opts.dateGmt;
      const entry = await writeEntry(`${type}/${id}`, payload, creds, "publishEntry", [200]);
      const ok = opts.dateGmt ? ["publish", "future"] : ["publish"];
      if (!ok.includes(entry.status)) {
        throw new WpError("publishEntry: статус не сменился", 200, JSON.stringify(entry));
      }
      return entry;
    },

    /** Исходный HTML записи (`content.raw`, нужен `context=edit`) — для отпечатка «автор правил». */
    async rawContent(id: number, creds: WpCredentials): Promise<string> {
      const { status, text } = await wpFetch(`${type}/${id}?context=edit&_fields=content`, creds);
      if (status !== 200) throw new WpError("rawContent", status, text);
      const raw = (parseJson(text, "rawContent", status) as { content?: { raw?: unknown } }).content
        ?.raw;
      if (typeof raw !== "string") throw new WpError("rawContent: нет content.raw", status, text);
      return raw;
    },

    /** Сколько записей в статусе — из заголовка `X-WP-Total`, тело не качаем (`per_page=1`, HEAD). */
    async countEntries(status: string, creds: WpCredentials): Promise<number> {
      const res = await doFetch(
        `${base}/wp-json/wp/v2/${type}?status=${encodeURIComponent(status)}&per_page=1`,
        {
          method: "HEAD",
          headers: { Accept: "application/json", Authorization: authHeader(creds) },
          signal: AbortSignal.timeout(timeoutMs),
        },
      );
      const total = Number(res.headers.get("x-wp-total"));
      if (res.status !== 200 || !Number.isInteger(total)) {
        throw new WpError("countEntries", res.status, "");
      }
      return total;
    },

    /**
     * `date_gmt` записей в статусах publish и future начиная с `afterIso` — для раскладки дат
     * публикации. Постранично по 100, пока страница полная.
     */
    async entryDates(afterIso: string, creds: WpCredentials): Promise<string[]> {
      const dates: string[] = [];
      for (let page = 1; ; page++) {
        const q =
          `${type}?status=publish,future&context=edit&per_page=100&page=${page}` +
          `&after=${encodeURIComponent(afterIso)}&_fields=date_gmt`;
        const { status, text } = await wpFetch(q, creds);
        const rows = parseJson(text, "entryDates", status);
        // Записей ровно 100, 200…: страницы за последней у WordPress нет, он отвечает 400.
        if (page > 1 && (rows as { code?: string })?.code === "rest_post_invalid_page_number")
          return dates;
        if (status !== 200 || !Array.isArray(rows)) throw new WpError("entryDates", status, text);
        for (const r of rows as { date_gmt?: string }[]) if (r.date_gmt) dates.push(r.date_gmt);
        if (rows.length < 100) return dates;
      }
    },

    /**
     * Рубрики по тексту (заголовок, ключевые слова): корневая `rootId` всегда первой, за ней до `max`
     * рубрик, чья ссылка подходит под `linkPattern`, а название встречается в тексте отдельным
     * словом (без учёта регистра и знаков). Публичный запрос, постранично; любая страница не прочитана — только корневая.
     * Читаются первые 50 страниц (5000 рубрик), остальные в подборе не участвуют.
     */
    async matchCategories(
      text: string,
      opts: { rootId: number; linkPattern: RegExp; max?: number },
    ): Promise<number[]> {
      // WordPress отдаёт имя экранированным: «R&amp;D» дало бы слово amp. Текст раскрывается так же: он бывает и HTML.
      const norm = (t: string) =>
        ` ${decodeEntities(t)
          .toLowerCase()
          .replace(/[^a-z0-9а-яё]+/g, " ")} `;
      // С флагом g test() помнит позицию и пропускает рубрики.
      const link = new RegExp(opts.linkPattern.source, opts.linkPattern.flags.replace(/[gy]/g, ""));
      const rows: { id: number; name: string; link?: string }[] = [];
      try {
        // Предел страниц: сервер или кэш, который не смотрит на page, отдавал бы полную страницу вечно.
        for (let page = 1; page <= 50; page++) {
          const q = `categories?per_page=100&page=${page}&orderby=id&_fields=id,name,link`;
          const res = await wpFetch(q, null);
          const parsed = JSON.parse(res.text) as unknown;
          // Рубрик ровно 100, 200…: за последней страницей WordPress отвечает 400.
          const code = (parsed as { code?: string } | null)?.code;
          if (page > 1 && code === "rest_post_invalid_page_number") break;
          if (res.status !== 200 || !Array.isArray(parsed)) return [opts.rootId];
          rows.push(...(parsed as typeof rows));
          if (parsed.length < 100) break;
        }
      } catch {
        return [opts.rootId];
      }
      const t = norm(text);
      const hits = rows
        .filter((c) => c.id !== opts.rootId && link.test(c.link ?? ""))
        .filter((c) => {
          const n = norm(String(c.name)).trim();
          return n !== "" && t.includes(` ${n} `);
        })
        .map((c) => Number(c.id));
      return [opts.rootId, ...[...new Set(hits)].slice(0, opts.max ?? 4)];
    },

    /**
     * Картинка в медиатеку. `alt_text` — в том же multipart-запросе: отдельный PATCH требует
     * `edit_posts`, а у пользователя медиатеки сознательно только `upload_files` (403 rest_cannot_edit).
     */
    async uploadMedia(
      input: { filePath: string; filename: string; altText: string; contentType?: string },
      creds: WpCredentials,
    ): Promise<WpMedia> {
      const bytes = await readFile(input.filePath);
      const form = new FormData();
      form.append(
        "file",
        new Blob([bytes], { type: input.contentType ?? "image/jpeg" }),
        input.filename,
      );
      form.append("alt_text", input.altText);
      const { status, text } = await wpFetch("media", creds, { method: "POST", body: form });
      if (status !== 200 && status !== 201) throw new WpError("uploadMedia", status, text);
      const raw = parseJson(text, "uploadMedia", status) as Record<string, unknown>;
      if (!raw?.id) throw new WpError("uploadMedia: нет id в ответе", status, text);
      return { id: Number(raw.id), sourceUrl: String(raw.source_url ?? "") };
    },

    /**
     * id меток по именам: существующая метка (имя без учёта регистра) берётся, недостающая
     * создаётся. Порядок id совпадает с порядком имён, повторы и пустые имена отбрасываются.
     */
    async ensureTags(names: string[], creds: WpCredentials): Promise<number[]> {
      const ids: number[] = [];
      const seen = new Set<string>();
      for (const raw of names) {
        const name = raw.trim();
        const key = name.toLowerCase();
        if (!name || seen.has(key)) continue;
        seen.add(key);
        const q = `tags?search=${encodeURIComponent(name)}&per_page=100&_fields=id,name`;
        const found = await wpFetch(q, creds);
        if (found.status !== 200) throw new WpError("ensureTags", found.status, found.text);
        const rows = parseJson(found.text, "ensureTags", found.status) as {
          id: number;
          name: string;
        }[];
        // WordPress отдаёт имя экранированным (&amp;): сравниваем после раскодирования.
        const decode = (t: string) =>
          t
            .replace(/&amp;/g, "&")
            .replace(/&#0?39;/g, "'")
            .replace(/&quot;/g, '"');
        const hit = rows.find((r) => decode(String(r.name)).toLowerCase() === key);
        if (hit) {
          ids.push(Number(hit.id));
          continue;
        }
        const made = await wpFetch("tags", creds, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ name }),
        });
        const body = parseJson(made.text, "ensureTags", made.status) as {
          id?: number;
          code?: string;
          data?: { term_id?: number };
        };
        if ((made.status === 200 || made.status === 201) && body.id) ids.push(Number(body.id));
        else if (body.code === "term_exists" && body.data?.term_id) ids.push(body.data.term_id);
        else throw new WpError("ensureTags", made.status, made.text);
      }
      return ids;
    },

    /**
     * Ключи `meta`, которые тип записи принимает через REST (схема OPTIONS). Поля Yoast видны здесь,
     * только если на сайте есть mu-плагин с `register_post_meta`: иначе WordPress молча
     * выбросит их из запроса.
     */
    async restMetaKeys(): Promise<string[]> {
      const { status, text } = await wpFetch(type, null, { method: "OPTIONS" });
      if (status !== 200) throw new WpError("restMetaKeys", status, text);
      const raw = parseJson(text, "restMetaKeys", status) as {
        schema?: { properties?: { meta?: { properties?: Record<string, unknown> } } };
      };
      return Object.keys(raw.schema?.properties?.meta?.properties ?? {}).sort();
    },

    /** Опубликована ли запись — без кредов, публичный REST видит только `publish`. */
    async lookupPublished(slug: string): Promise<WpEntry | null> {
      const { status, text } = await wpFetch(
        `${type}?slug=${encodeURIComponent(slug)}&_fields=id,link,slug,status`,
        null,
      );
      if (status !== 200) throw new WpError("lookupPublished", status, text);
      return firstEntry(text, "lookupPublished", status);
    },
  };
}

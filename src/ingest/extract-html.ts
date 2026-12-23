import { fetch, type Dispatcher, type Response } from "undici";
import { stripHtml } from "./parse-feed.ts";
import { createPublicAgent } from "./public-agent.ts";

const publicAgent = createPublicAgent();

const FETCH_HEADERS = {
  "User-Agent": "Mozilla/5.0 (compatible; StackRadar/1.0; article-archive; +https://grok.com)",
  Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
};

export function sanitizePgText(value: string, max = 160_000): string {
  return value.replaceAll("\u0000", "").replace(/\r\n/g, "\n").slice(0, max);
}

/**
 * Текст страницы или ленты. Внутренние адреса (localhost, частные сети, Tailscale, метаданные облака) не открываются,
 * в том числе по редиректу и через DNS: ошибка «внутренний адрес запрещён». `dispatcher` — для тестов.
 */
export async function fetchText(
  url: string,
  timeoutMs = 15000,
  maxBytes = 800_000,
  dispatcher: Dispatcher = publicAgent,
): Promise<string> {
  let response: Response;
  try {
    response = await fetch(url, {
      headers: FETCH_HEADERS,
      signal: AbortSignal.timeout(timeoutMs),
      redirect: "follow",
      dispatcher,
    });
  } catch (error) {
    const status = (error as { status?: number })?.status;
    // У fetch текст всегда «fetch failed», настоящая причина лежит в cause.
    // У хоста с несколькими адресами это AggregateError без текста, причины по адресам — в errors.
    const cause = (error as { cause?: unknown })?.cause;
    const message = [error, cause, ...(cause instanceof AggregateError ? cause.errors : [])]
      .filter((e) => e instanceof Error && e.message)
      .map((e) => (e as Error).message)
      .join(": ");
    throw new Error(status ? `HTTP ${status} ${url}` : `fetch ${url}: ${message || String(error)}`);
  }
  if (!response.ok) {
    throw new Error(`HTTP ${response.status} ${url}`);
  }
  const buf = new Uint8Array(await response.arrayBuffer());
  const slice = buf.byteLength > maxBytes ? buf.slice(0, maxBytes) : buf;
  return sanitizePgText(new TextDecoder("utf-8", { fatal: false }).decode(slice), maxBytes);
}

function pickMain(html: string): string {
  const article = html.match(/<article\b[^>]*>[\s\S]*?<\/article>/i);
  if (article) return article[0];
  const main = html.match(/<main\b[^>]*>[\s\S]*?<\/main>/i);
  if (main) return main[0];
  const role = html.match(/<[^>]+role=["']main["'][^>]*>[\s\S]*?<\/[a-z0-9]+>/i);
  if (role) return role[0];
  return html
    .replace(/<header\b[\s\S]*?<\/header>/gi, " ")
    .replace(/<nav\b[\s\S]*?<\/nav>/gi, " ")
    .replace(/<footer\b[\s\S]*?<\/footer>/gi, " ")
    .replace(/<aside\b[\s\S]*?<\/aside>/gi, " ");
}

/** maxChars: лимит текста. По умолчанию 24 000 знаков, это около 3500 слов русского текста. */
export function htmlToArticleText(html: string, maxChars = 24_000): string {
  const cleaned = html
    .replace(/<script[\s\S]*?<\/script>/gi, " ")
    .replace(/<style[\s\S]*?<\/style>/gi, " ")
    .replace(/<noscript[\s\S]*?<\/noscript>/gi, " ");
  return sanitizePgText(stripHtml(pickMain(cleaned)), maxChars);
}

export async function downloadArticle(
  url: string,
  timeoutMs = 15000,
): Promise<{ text: string; wordCount: number; html: string }> {
  const html = await fetchText(url, timeoutMs, 800_000);
  const text = htmlToArticleText(html);
  const wordCount = text ? text.split(/\s+/).filter(Boolean).length : 0;
  return { text, wordCount, html: sanitizePgText(html, 160_000) };
}

import { decodeEntities } from "./entities.ts";
import { publishedAtFromUrl } from "./freshness.ts";

export type FeedItem = {
  title: string;
  url: string;
  summary: string;
  body: string;
  publishedAt: string | null;
  author: string;
};

type Span = { start: number; end: number; open: RegExpExecArray; attrs: string; inner: string };

/**
 * Пары «открывающий … ближайший закрывающий», как у `open[\s\S]*?close`, но за один проход: закрывающего дальше нет —
 * поиск окончен. Ленивое выражение на испорченной ленте ищет его заново от каждого открывающего (200 КБ — секунды).
 * `tagEnd` — открывающий тег тянется до «>»: `[^>]*` внутри `open` дал бы тот же перебор.
 */
function spans(text: string, open: string, close: string, tagEnd = false): Span[] {
  const openRe = new RegExp(open, "gi");
  const closeRe = new RegExp(close, "gi");
  const out: Span[] = [];
  let match: RegExpExecArray | null;
  while ((match = openRe.exec(text))) {
    const attrsAt = openRe.lastIndex;
    const gt = tagEnd ? text.indexOf(">", attrsAt) : attrsAt;
    if (gt < 0) break;
    const innerAt = tagEnd ? gt + 1 : gt;
    closeRe.lastIndex = innerAt;
    const closing = closeRe.exec(text);
    if (!closing) break;
    const end = closeRe.lastIndex;
    out.push({
      start: match.index,
      end,
      open: match,
      attrs: text.slice(attrsAt, gt),
      inner: text.slice(innerAt, closing.index),
    });
    openRe.lastIndex = end;
  }
  return out;
}

function dropElement(html: string, tag: string): string {
  let out = "";
  let at = 0;
  for (const { start, end } of spans(html, `<${tag}`, `</${tag}>`)) {
    out += `${html.slice(at, start)} `;
    at = end;
  }
  return out + html.slice(at);
}

/** Часть до последнего «>»: дальше тегов нет, а каждый «<» искал бы конец до конца текста. */
const tagged = (html: string) => html.slice(0, html.lastIndexOf(">") + 1);

function dropTags(html: string): string {
  const head = tagged(html);
  return head.replace(/<[^>]+>/g, " ") + html.slice(head.length);
}

export function stripHtml(html: string): string {
  const text = ["script", "style", "noscript"].reduce(dropElement, html);
  return decodeEntities(dropTags(text).replace(/\s+/g, " ").trim());
}

type Element = { text: string; type: string; cdata: boolean };

function elements(block: string, tag: string): Element[] {
  return spans(block, `<${tag}(?=[\\s>])`, `</${tag}>`, true).map(({ attrs, inner }) => {
    const type = attrs.match(/\stype\s*=\s*["']([\w/+-]+)["']/i)?.[1].toLowerCase() ?? "";
    // «]]>» внутри текста лента режет на две секции CDATA подряд: берём все.
    const cdata = spans(inner, "<!\\[CDATA\\[", "\\]\\]>");
    const text = cdata.length > 0 ? cdata.map((section) => section.inner).join("") : inner;
    return { text, type, cdata: cdata.length > 0 };
  });
}

function firstElement(block: string, tags: string[]): Element | null {
  for (const tag of tags) {
    const [first] = elements(block, tag);
    if (first?.text) return first;
  }
  return null;
}

function firstText(block: string, tags: string[]): string {
  return stripHtml(firstElement(block, tags)?.text ?? "").trim();
}

const oneLine = (text: string) => text.replace(/\s+/g, " ").trim();

/** Признаки разметки в раскрытом тексте; `a < b и c > d` под них не подходит. */
const MARKUP = /<\/[a-z][a-z0-9]*\s*>|<(?:br|hr|p|img)\b[^<>]*>/i;
const PAIRED_TAG = /<(a|b|i|em|strong|code|span|sub|sup)(?:\s[^<>]*)?>([^<>]*)<\/\1>/g;

/**
 * Текст элемента ленты. Внутри CDATA и рядом с настоящими тегами — обычный HTML. Без них разметка приходит
 * сущностями (`&lt;p&gt;`), и по самой ленте её не отличить от слов автора (`a &lt; b`, `List&lt;T&gt;`): теги
 * снимаются, только если type="html" или текст похож на разметку. Для заголовка разметка — это пара тегов.
 */
function plainText(el: Element | null, isTitle = false): string {
  if (!el) return "";
  if (el.cdata || /<[a-z!/]/i.test(el.text)) return stripHtml(el.text);
  let text = decodeEntities(el.text);
  if (el.type === "text") return oneLine(text);
  if (el.type === "html" || (!isTitle && MARKUP.test(text))) return stripHtml(text);
  if (isTitle) {
    // Вложенность глубже трёх в заголовке — мусор; без предела проходов чужая лента заняла бы процесс.
    text = text.slice(0, 2000);
    for (let i = 0; i < 3; i++) text = text.replace(PAIRED_TAG, "$2");
  }
  // Второй слой: ленты часто кодируют готовый HTML ещё раз (`&amp;#8217;`, `&amp;nbsp;`).
  return oneLine(decodeEntities(text));
}

function atomHref(block: string): string {
  // Ссылка на статью — rel="alternate" или без rel; self, edit, replies, enclosure ведут не на неё.
  for (const [tag] of tagged(block).matchAll(/<link\b[^>]*>/gi)) {
    const rel = tag.match(/\brel=["']([^"']*)["']/i)?.[1] ?? "alternate";
    const href = tag.match(/\bhref=(?:"([^"]+)"|'([^']+)')/i);
    if (href && rel.toLowerCase() === "alternate") return decodeEntities(href[1] ?? href[2]).trim();
  }
  return firstText(block, ["link", "id"]);
}

function parseDate(raw: string): string | null {
  if (!raw) return null;
  const asRss = Date.parse(raw);
  if (!Number.isNaN(asRss)) return new Date(asRss).toISOString();
  const iso = raw.match(
    /\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?/,
  );
  if (iso) {
    const parsed = Date.parse(iso[0].replace(" ", "T"));
    if (!Number.isNaN(parsed)) return new Date(parsed).toISOString();
  }
  return null;
}

function blocks(xml: string, tag: string): string[] {
  return spans(xml, `<${tag}\\b`, `</${tag}>`, true).map(({ start, end }) => xml.slice(start, end));
}

export function parseFeed(xml: string): FeedItem[] {
  const itemBlocks = blocks(xml, "item");
  const isAtom = itemBlocks.length === 0;
  const entries = isAtom ? blocks(xml, "entry") : itemBlocks;

  return entries
    .map((block) => {
      const title = plainText(firstElement(block, ["title"]), true);
      const url = isAtom ? atomHref(block) : firstText(block, ["link", "guid"]) || atomHref(block);
      const bodyText = plainText(firstElement(block, ["content:encoded", "content"]));
      const summaryText = plainText(
        firstElement(block, ["description", "summary", "content:encoded", "content"]),
      );
      const summary = summaryText.slice(0, 1200);
      const body = (bodyText || (summary.length > 400 ? summaryText : "")).slice(0, 20000);
      const publishedAt =
        parseDate(firstText(block, ["pubDate", "published", "updated", "dc:date"])) ||
        publishedAtFromUrl(url);
      const author = firstText(block, ["dc:creator", "author", "name"]).slice(0, 160);
      return { title: title.slice(0, 300), url: url.trim(), summary, body, publishedAt, author };
    })
    .filter((item) => item.title && item.url.startsWith("http"));
}

export function extractHtmlLinks(html: string, pattern: RegExp): FeedItem[] {
  // С флагами g и y test() помнит позицию и пропускает каждую вторую ссылку.
  const matches = new RegExp(pattern.source, pattern.flags.replace(/[gy]/g, ""));
  const seen = new Set<string>();
  const items: FeedItem[] = [];
  for (const { open, inner } of spans(html, `<a\\b[^>]*href=["']([^"']+)["'][^>]*>`, "</a>")) {
    const href = decodeEntities(open[1] ?? "")
      .split("#")[0]
      .split("?")[0];
    if (!matches.test(href) || seen.has(href)) continue;
    seen.add(href);
    const title = stripHtml(inner).slice(0, 280);
    const slug = href.replace(/\/+$/, "").split("/").pop()?.replace(/-/g, " ") ?? "";
    items.push({
      title: title || slug,
      url: href,
      summary: "",
      body: "",
      publishedAt: publishedAtFromUrl(href),
      author: "",
    });
  }
  return items;
}

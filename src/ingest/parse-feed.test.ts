import assert from "node:assert/strict";
import test from "node:test";
import { extractHtmlLinks, parseFeed, stripHtml } from "./parse-feed.ts";

test("decodes &amp; in RSS link, not just cosmetic entities", () => {
  const xml = `<rss><channel><item>
    <title>Заголовок</title>
    <link>https://habr.com/ru/articles/1084334/?utm_campaign=1084334&amp;utm_source=habrahabr&amp;utm_medium=rss</link>
    <description>Текст</description>
  </item></channel></rss>`;
  const [item] = parseFeed(xml);
  assert.equal(
    item.url,
    "https://habr.com/ru/articles/1084334/?utm_campaign=1084334&utm_source=habrahabr&utm_medium=rss",
  );
});

test("stripHtml decodes &lt; &gt; &quot; alongside &amp;", () => {
  assert.equal(
    stripHtml("Kafka &lt;4.0&gt; &amp; Flink &quot;test&quot;"),
    'Kafka <4.0> & Flink "test"',
  );
});

const atom = (entry: string) =>
  `<feed xmlns="http://www.w3.org/2005/Atom"><entry>${entry}</entry></feed>`;

test("лента без CDATA: разметка сущностями не остаётся тегами в тексте", () => {
  const [item] = parseFeed(
    `<rss><item><title>T</title><link>https://x/1</link>
     <description>&lt;p&gt;Kafka &lt;b&gt;4.0&lt;/b&gt; &amp;amp; KRaft&lt;/p&gt;</description></item></rss>`,
  );
  assert.equal(item.summary, "Kafka 4.0 & KRaft");
});

test("CDATA и xhtml: сущность внутри разметки — это текст", () => {
  const cdata = parseFeed(
    `<rss><item><title>T</title><link>https://x/1</link>
     <description><![CDATA[<p>тип &lt;T&gt; и &amp;lt;</p>]]></description></item></rss>`,
  )[0];
  assert.equal(cdata.summary, "тип <T> и &lt;");
  const xhtml = parseFeed(
    atom(`<title>T</title><link href="https://x/1"/>
      <content type="xhtml"><div>тип &lt;T&gt;</div></content>`),
  )[0];
  assert.equal(xhtml.summary, "тип <T>");
});

test("текст в двух секциях CDATA не обрезается на первой", () => {
  const [item] = parseFeed(
    `<rss><item><title>T</title><link>https://x/1</link>
     <description><![CDATA[a[b[0]]]><![CDATA[] > 1, дальше текст]]></description></item></rss>`,
  );
  assert.equal(item.summary, "a[b[0]] > 1, дальше текст");
});

test("Atom: ссылка на статью, а не self, edit или комментарии; &amp; в адресе раскрыт", () => {
  const [item] = parseFeed(
    atom(`<title>T</title>
      <link rel="replies" href="https://x/feeds/1/comments"/>
      <link rel="self" href="https://x/feeds/1"/>
      <link rel="alternate" type="text/html" href="https://x/post?a=1&amp;b=2"/>`),
  );
  assert.equal(item.url, "https://x/post?a=1&b=2");
});

test("заголовок: числовые сущности и двойное кодирование раскрыты, List<T> цел", () => {
  const title = (t: string) =>
    parseFeed(`<rss><item><title>${t}</title><link>https://x/1</link></item></rss>`)[0].title;
  assert.equal(title("What&#8217;s new"), "What’s new");
  assert.equal(title("What&amp;#x2019;s new"), "What’s new");
  assert.equal(title("&lt;b&gt;Kafka&lt;/b&gt; 4"), "Kafka 4");
  assert.equal(title("List&lt;T&gt; в Java"), "List<T> в Java");
});

test("extractHtmlLinks: шаблон с флагом g не пропускает ссылки", () => {
  const html = ["/blog/a", "/blog/b", "/blog/c"].map((h) => `<a href="${h}">t</a>`).join("");
  assert.equal(extractHtmlLinks(html, /\/blog\//g).length, 3);
});

test("слова автора, похожие на разметку, из заголовка и анонса не пропадают", () => {
  const item = (title: string, description = "") =>
    parseFeed(
      `<rss><item><title>${title}</title><link>https://x/1</link><description>${description}</description></item></rss>`,
    )[0];
  for (const [raw, want] of [
    ["The &lt;br&gt; tag is not a paragraph", "The <br> tag is not a paragraph"],
    ["Stop using &lt;b&gt; and &lt;i&gt;", "Stop using <b> and <i>"],
    ["Deprecating &lt;a ping&gt;", "Deprecating <a ping>"],
    ["Entity &amp;amp; explained", "Entity & explained"],
    ["a &constructor; b", "a &constructor; b"],
  ])
    assert.equal(item(raw).title, want);
  assert.equal(
    item("T", "Compare: if a &lt; b and c &gt; d then ok").summary,
    "Compare: if a < b and c > d then ok",
  );
  const [text] = parseFeed(
    atom(`<title>T</title><link href="https://x/1"/>
      <summary type="text">Use &lt;p&gt; and a &lt; b</summary>`),
  );
  assert.equal(text.summary, "Use <p> and a < b");
});

test('Atom type="html": второй слой сущностей раскрыт', () => {
  const [item] = parseFeed(
    atom(`<title type="html">AT&amp;amp;T &amp;lt;3</title><link href="https://x/1"/>
      <summary type="html">a &amp;lt; b</summary>`),
  );
  assert.equal(item.title, "AT&T <3");
  assert.equal(item.summary, "a < b");
});

test("анонс без тегов: второй слой сущностей раскрыт, сравнение цело", () => {
  const [item] = parseFeed(
    `<rss><item><title>T</title><link>https://x/1</link>
     <description>It&amp;#8217;s AT&amp;amp;T &amp;quot;now&amp;quot;&amp;nbsp;ok, a &lt; b</description></item></rss>`,
  );
  assert.equal(item.summary, 'It’s AT&T "now" ok, a < b');
});

test("враждебный заголовок не занимает процесс", () => {
  const deep = "&lt;b&gt;".repeat(30_000) + "x" + "&lt;/b&gt;".repeat(30_000);
  const start = performance.now();
  parseFeed(`<rss><item><title>${deep}</title><link>https://x/1</link></item></rss>`);
  assert.ok(performance.now() - start < 1000);
});

test("испорченная лента: незакрытые теги не дают квадратичного разбора", () => {
  // Прежний разбор на каждом из этих входов работал бы секунды и дольше.
  const many = (part: string) => part.repeat(Math.ceil(400_000 / part.length));
  const item = (body: string) =>
    `<rss><item><title>T</title><link>https://x/1</link>${body}</item></rss>`;
  const inputs = [
    many("<item>"),
    many("<item "),
    many("<entry>"),
    item(many("<description>")),
    item(many("<description ")),
    item(`<description>${many("<![CDATA[")}</description>`),
    item(`<description><![CDATA[${many("<script>")}]]></description>`),
    item(`<description><![CDATA[${many("<")}]]></description>`),
    `<feed><entry><title>T</title>${many("<link ")}</entry></feed>`,
  ];
  for (const xml of inputs) {
    const started = performance.now();
    parseFeed(xml);
    const ms = performance.now() - started;
    assert.ok(ms < 1000, `${xml.slice(0, 80)}: ${Math.round(ms)} мс`);
  }
  const started = performance.now();
  extractHtmlLinks(many('<a href="https://x/1">'), /x/);
  assert.ok(performance.now() - started < 1000);
});

test("незакрытый элемент не прячет целые записи до него", () => {
  const items = parseFeed(
    `<rss><item><title>A</title><link>https://x/1</link></item>
     <ITEM a="1"><title>B</title><link>https://x/2</link><description>без конца</ITEM><item><title>C</title>`,
  );
  assert.deepEqual(
    items.map((i) => i.title),
    ["A", "B"],
  );
});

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

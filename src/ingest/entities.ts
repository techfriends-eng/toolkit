const NAMED: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
  mdash: "—",
  ndash: "–",
  hellip: "…",
  laquo: "«",
  raquo: "»",
  ldquo: "“",
  rdquo: "”",
  lsquo: "‘",
  rsquo: "’",
};

/**
 * HTML-сущности → символы, ровно один слой: `&amp;lt;` — это текст `&lt;`, а не `<`. Числовые (`&#8217;`,
 * `&#x27;`) раскрываются все, именованные — частые в лентах, незнакомые остаются как есть.
 */
export function decodeEntities(value: string): string {
  return value.replace(/&(?:#x([0-9a-f]+)|#(\d+)|([a-z]+));/gi, (whole, hex, dec, name) => {
    if (name) return Object.hasOwn(NAMED, name) ? NAMED[name] : whole;
    const code = hex ? parseInt(hex, 16) : Number(dec);
    if (code === 0xa0) return " ";
    // Ноль Postgres не принимает, половины суррогатных пар и числа за пределами Unicode — не символы.
    if (!code || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) return "";
    return String.fromCodePoint(code);
  });
}

export function escapeHtml(value: string): string {
  return value
    .replaceAll("&", "\u0026amp;")
    .replaceAll("<", "\u0026lt;")
    .replaceAll(">", "\u0026gt;")
    .replaceAll('"', "\u0026quot;");
}

export function splitTelegram(text: string, max = 3900): string[] {
  if (text.length <= max) return [text];
  const chunks: string[] = [];
  let rest = text.trim();
  while (rest.length > max) {
    let cut = rest.lastIndexOf("\n", max);
    if (cut < max * 0.5) cut = max;
    // Не посередине эмодзи: одинокую половину пары Telegram не принимает.
    if (/[\uD800-\uDBFF]/.test(rest[cut - 1])) cut--;
    chunks.push(rest.slice(0, cut).trim());
    rest = rest.slice(cut).trim();
  }
  if (rest) chunks.push(rest);
  return chunks;
}

const TAG = /<(\/?)([a-z][\w-]*)[^<>]*>/gi;

/**
 * Нарезка текста с разметкой HTML: тег и сущность (`&amp;`) не рвутся, а открытые на границе теги закрываются
 * в конце куска и открываются в начале следующего. Иначе Telegram отвечает 400 на середине сообщения.
 */
export function splitTelegramHtml(text: string, max = 3900): string[] {
  if (text.length <= max) return [text];
  const chunks: string[] = [];
  let rest = text.trim();
  let open: { name: string; tag: string }[] = [];
  while (rest) {
    const prefix = open.map((t) => t.tag).join("");
    let cut = rest.length;
    if (prefix.length + rest.length > max) {
      const room = Math.max(max - prefix.length, 1);
      cut = rest.lastIndexOf("\n", room);
      if (cut < room * 0.5) cut = room;
      const broken = rest.slice(0, cut).match(/(?:<[^<>]*|&#?\w{0,8})$/);
      // Тег длиннее куска не разрезать: он уходит целиком.
      if (broken?.index) cut = broken.index;
      else if (broken) cut = Math.max(rest.search(/[>;]/) + 1, cut);
      if (/[\uD800-\uDBFF]/.test(rest[cut - 1])) cut += cut > 1 ? -1 : 1;
    }
    const part = rest.slice(0, cut);
    for (const [tag, slash, name] of part.matchAll(TAG)) {
      if (!slash) open = [...open, { name, tag }];
      else if (open.at(-1)?.name === name) open = open.slice(0, -1);
    }
    const closing = open.map((t) => `</${t.name}>`).reverse();
    chunks.push(`${prefix}${part.trim()}${closing.join("")}`);
    rest = rest.slice(cut).trim();
  }
  return chunks;
}

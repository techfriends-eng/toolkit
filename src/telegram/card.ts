import type { TelegramClient } from "./api.ts";

/**
 * Карточки с inline-кнопками: решение адресуется через callback_data, а не реплаем, поэтому
 * нажатие нельзя отнести не к той карточке. Тексты карточек — в проекте, здесь только механика.
 * Грабли: handbook gotchas/telegram.md#callback-64, #card-edit.
 */

const CALLBACK_LIMIT_BYTES = 64;

/** Предел текста сообщения Telegram, в символах Unicode: эмодзи — один. Смещения entities при этом в единицах UTF-16. */
const TEXT_LIMIT = 4096;

/** `<prefix>:<action>:<id>`; длиннее 64 байт Telegram не примет — ошибка сразу, а не на отправке. */
export function callbackData(prefix: string, action: string, id: string): string {
  const data = `${prefix}:${action}:${id}`;
  if (Buffer.byteLength(data, "utf8") > CALLBACK_LIMIT_BYTES) {
    throw new Error(`callback_data длиннее ${CALLBACK_LIMIT_BYTES} байт: ${data}`);
  }
  // Кнопка с таким id отправится, но нажатие parseCallback отбросит молча.
  if (!parseCallback(prefix, [action], data)) {
    throw new Error(`callback_data не разберётся обратно (id — [\\w-], до 48 знаков): ${data}`);
  }
  return data;
}

/** Разбор `callback_data`; чужой префикс или незнакомое действие — null. */
export function parseCallback<A extends string>(
  prefix: string,
  actions: readonly A[],
  data: string | null | undefined,
): { action: A; id: string } | null {
  const parts = (data ?? "").split(":");
  if (parts.length !== 3 || parts[0] !== prefix) return null;
  const action = parts[1] as A;
  if (!actions.includes(action) || !/^[\w-]{1,48}$/.test(parts[2])) return null;
  return { action, id: parts[2] };
}

export type Button = { text: string; data: string };

export function inlineKeyboard(rows: Button[][]) {
  return {
    inline_keyboard: rows.map((row) => row.map((b) => ({ text: b.text, callback_data: b.data }))),
  };
}

/**
 * Пометка решения дописывается В КОНЕЦ: смещения entities (жирный, ссылки) исходного сообщения
 * остаются верными, и карточку можно отредактировать без повторного рендера.
 */
export function markedText(text: string, mark: string): string {
  return `${text}\n\n${mark}`;
}

/** Начало текста не длиннее `max` символов Unicode, с «…» вместо хвоста; составной эмодзи (семья, флаг) не рвётся. */
function clip(text: string, max: number): string {
  if ([...text].length <= max) return text;
  let out = "";
  let left = max - 1;
  for (const { segment } of new Intl.Segmenter().segment(text)) {
    left -= [...segment].length;
    if (left < 0) break;
    out += segment;
  }
  // Первый знак сам длиннее предела (буква с тысячами диакритик): режем внутри него, текст важнее.
  return `${out || [...text].slice(0, Math.max(max - 1, 0)).join("")}…`;
}

/**
 * Разметка в пределах первых `end` знаков: выходящую за них Telegram отвергает вместе с сообщением. Часть
 * custom_emoji (❤️ — два знака) он тоже не примет, поэтому на границе она отбрасывается целиком.
 */
function clipEntities(entities: unknown[], end: number): unknown[] {
  return (entities as { type?: string; offset: number; length: number }[])
    .filter((e) => e.offset < end && (e.type !== "custom_emoji" || e.offset + e.length <= end))
    .map((e) => (e.offset + e.length > end ? { ...e, length: end - e.offset } : e));
}

/**
 * Закрыть карточку: текст с пометкой, исходные entities, кнопки сняты. Отправлять `parse_mode`
 * нельзя — текст приходит от Telegram уже без HTML, разметка живёт в entities. Не помещается вместе с
 * пометкой в 4096 знаков — режется текст, а пометка только если не влезает и без него: иначе карточка осталась бы с живыми кнопками.
 */
export async function closeCard(
  tg: TelegramClient,
  card: { chatId: string | number; messageId: number; text: string; entities?: unknown[] },
  mark: string,
): Promise<void> {
  // Один символ остаётся тексту: на его месте будет «…».
  const shortMark = clip(mark, TEXT_LIMIT - markedText("", "").length - 1);
  const text = clip(card.text, TEXT_LIMIT - [...markedText("", shortMark)].length);
  const entities = card.entities ?? [];
  await tg.call("editMessageText", {
    chat_id: card.chatId,
    message_id: card.messageId,
    text: markedText(text, shortMark),
    entities: text === card.text ? entities : clipEntities(entities, text.length - 1),
    reply_markup: { inline_keyboard: [] },
  });
}

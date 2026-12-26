import assert from "node:assert/strict";
import { test } from "node:test";
import type { TelegramClient } from "./api.ts";
import { callbackData, closeCard, inlineKeyboard, markedText, parseCallback } from "./card.ts";

const ACTIONS = ["approve", "reject", "debug"] as const;

test("callback_data собирается и разбирается обратно", () => {
  const data = callbackData("pick", "approve", "a_0123456789abcdef");
  assert.equal(data, "pick:approve:a_0123456789abcdef");
  assert.deepEqual(parseCallback("pick", ACTIONS, data), {
    action: "approve",
    id: "a_0123456789abcdef",
  });
});

test("длиннее 64 байт — ошибка сразу (кириллица считается байтами)", () => {
  assert.throws(() => callbackData("pick", "approve", "я".repeat(30)), /64 байт/);
});

test("чужой префикс, незнакомое действие, мусор — null", () => {
  assert.equal(parseCallback("pick", ACTIONS, "wiki:approve:x"), null);
  assert.equal(parseCallback("pick", ACTIONS, "pick:delete:x"), null);
  assert.equal(parseCallback("pick", ACTIONS, "pick:approve:a b"), null);
  assert.equal(parseCallback("pick", ACTIONS, undefined), null);
});

test("inlineKeyboard переводит data в callback_data", () => {
  assert.deepEqual(inlineKeyboard([[{ text: "Да", data: "p:a:1" }]]), {
    inline_keyboard: [[{ text: "Да", callback_data: "p:a:1" }]],
  });
});

test("closeCard: пометка в конце, entities сохранены, кнопки сняты, без parse_mode", async () => {
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  const tg = {
    call: async (method: string, params: Record<string, unknown> = {}) => {
      calls.push({ method, params });
      return true;
    },
    sendMessage: async () => ({ messageIds: [] }),
  } as unknown as TelegramClient;
  const entities = [{ type: "bold", offset: 0, length: 5 }];
  await closeCard(tg, { chatId: -1, messageId: 9, text: "Title", entities }, "✅ в работу");
  assert.equal(calls[0].method, "editMessageText");
  assert.equal(calls[0].params.text, markedText("Title", "✅ в работу"));
  assert.deepEqual(calls[0].params.entities, entities);
  assert.deepEqual(calls[0].params.reply_markup, { inline_keyboard: [] });
  assert.equal("parse_mode" in calls[0].params, false);
});

test("id, который parseCallback отбросит, — ошибка сразу, а не мёртвая кнопка", () => {
  assert.throws(() => callbackData("pick", "ok", "a.b"), /не разберётся/);
  assert.throws(() => callbackData("pick", "ok", "a:b"), /не разберётся/);
});

test("closeCard: длинный текст режется под 4096, пометка цела, entities внутри текста", async () => {
  const calls: Record<string, unknown>[] = [];
  const tg = {
    call: async (_: string, params: Record<string, unknown> = {}) => void calls.push(params),
  } as unknown as TelegramClient;
  const mark = "✅ в работу";
  const card = (text: string, entities: unknown[] = []) => ({
    chatId: 1,
    messageId: 2,
    text,
    entities,
  });

  // Ровно предел: ничего не режется.
  const fits = "x".repeat(4096 - 2 - mark.length);
  await closeCard(tg, card(fits), mark);
  assert.equal(calls[0].text, markedText(fits, mark));

  const long = "x".repeat(4090);
  await closeCard(
    tg,
    card(long, [
      { type: "bold", offset: 0, length: 5 },
      { type: "text_link", offset: 4000, length: 90, url: "https://x" },
      { type: "italic", offset: 4089, length: 1 },
    ]),
    mark,
  );
  const text = String(calls[1].text);
  assert.equal(text.length, 4096);
  assert.ok(text.endsWith(`x…\n\n${mark}`));
  const kept = 4096 - 2 - mark.length - 1;
  assert.deepEqual(calls[1].entities, [
    { type: "bold", offset: 0, length: 5 },
    { type: "text_link", offset: 4000, length: kept - 4000, url: "https://x" },
  ]);

  // custom_emoji на границе уходит целиком: половину Telegram отверг бы вместе с правкой.
  const emoji = { type: "custom_emoji", offset: kept - 1, length: 2, custom_emoji_id: "1" };
  const whole = { ...emoji, offset: kept - 2 };
  await closeCard(tg, card(long, [whole, emoji]), mark);
  assert.deepEqual(calls[2].entities, [whole]);

  // Пара эмодзи на границе не рвётся, предел в символах Unicode.
  await closeCard(tg, card("😀".repeat(5000)), mark);
  assert.equal([...String(calls[3].text)].length, 4096);
  assert.doesNotMatch(String(calls[3].text), /[\uD800-\uDBFF](?![\uDC00-\uDFFF])/);
});

test("closeCard: 3000 эмодзи помещаются, текст и разметка целы", async () => {
  const calls: Record<string, unknown>[] = [];
  const tg = {
    call: async (_: string, params: Record<string, unknown> = {}) => void calls.push(params),
  } as unknown as TelegramClient;
  const text = "😀".repeat(3000);
  const entities = [{ type: "bold", offset: 5000, length: 1000 }];
  await closeCard(tg, { chatId: 1, messageId: 2, text, entities }, "✅");
  assert.equal(calls[0].text, markedText(text, "✅"));
  assert.deepEqual(calls[0].entities, entities);
});

test("closeCard: длинная пометка цела, пока хватает места за счёт текста", async () => {
  const calls: Record<string, unknown>[] = [];
  const tg = {
    call: async (_: string, params: Record<string, unknown> = {}) => void calls.push(params),
  } as unknown as TelegramClient;
  const card = (text: string) => ({ chatId: 1, messageId: 2, text });
  const mark = "м".repeat(2500);
  await closeCard(tg, card("OK"), mark);
  assert.equal(calls[0].text, markedText("OK", mark));
  await closeCard(tg, card("x".repeat(4000)), mark);
  assert.equal(calls[1].text, markedText(`${"x".repeat(4096 - 2 - 2500 - 1)}…`, mark));
  // Пометка длиннее самого сообщения: режется и она.
  await closeCard(tg, card("OK"), "м".repeat(5000));
  assert.equal(calls[2].text, markedText("…", `${"м".repeat(4092)}…`));
});

test("closeCard: составной эмодзи на границе обрезки не распадается", async () => {
  const calls: Record<string, unknown>[] = [];
  const tg = {
    call: async (_: string, params: Record<string, unknown> = {}) => void calls.push(params),
  } as unknown as TelegramClient;
  const family = "👨‍👩‍👧";
  await closeCard(tg, { chatId: 1, messageId: 2, text: family.repeat(1000) }, "✅");
  const [shown] = String(calls[0].text).split("…");
  assert.equal(shown.replaceAll(family, ""), "");
  assert.ok([...String(calls[0].text)].length <= 4096);
});

test("closeCard: один знак длиннее предела обрезается внутри, текст не пропадает", async () => {
  const calls: Record<string, unknown>[] = [];
  const tg = {
    call: async (_: string, params: Record<string, unknown> = {}) => void calls.push(params),
  } as unknown as TelegramClient;
  await closeCard(tg, { chatId: 1, messageId: 2, text: `я${"\u0301".repeat(5000)}` }, "✅");
  assert.ok(String(calls[0].text).startsWith("я"));
  assert.equal([...String(calls[0].text)].length, 4096);
});

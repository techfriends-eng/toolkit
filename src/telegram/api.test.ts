import assert from "node:assert/strict";
import { test } from "node:test";
import { createTelegram, sentMessageIds, TelegramError } from "./api.ts";
import { splitTelegram, splitTelegramHtml } from "./text.ts";

function fakeFetch(responses: unknown[] = []) {
  const calls: { url: string; body: Record<string, unknown> }[] = [];
  let n = 0;
  const impl = (async (url: string, init: RequestInit) => {
    calls.push({ url, body: JSON.parse(String(init.body)) });
    const json = responses[n++] ?? { ok: true, result: { message_id: 100 + n } };
    return new Response(JSON.stringify(json));
  }) as unknown as typeof fetch;
  return { impl, calls };
}

test("тема General: message_thread_id не отправляется", async () => {
  const f = fakeFetch();
  await createTelegram({ token: "T", fetch: f.impl }).sendMessage({ chatId: -1, text: "hi" });
  assert.equal("message_thread_id" in f.calls[0].body, false);
  assert.equal(f.calls[0].url, "https://api.telegram.org/botT/sendMessage");
});

test("заданная тема уходит как message_thread_id", async () => {
  const f = fakeFetch();
  await createTelegram({ token: "T", fetch: f.impl }).sendMessage({
    chatId: -1,
    text: "hi",
    threadId: 620,
  });
  assert.equal(f.calls[0].body.message_thread_id, 620);
});

test("длинный текст режется, кнопки только на последнем куске", async () => {
  const f = fakeFetch();
  const text = Array.from({ length: 200 }, (_, i) => `строка ${i} `.repeat(4)).join("\n");
  const { messageIds } = await createTelegram({ token: "T", fetch: f.impl }).sendMessage({
    chatId: -1,
    text,
    replyMarkup: { inline_keyboard: [] },
  });
  assert.ok(messageIds.length > 1);
  assert.equal(f.calls.length, messageIds.length);
  assert.equal("reply_markup" in f.calls[0].body, false);
  assert.ok("reply_markup" in f.calls[f.calls.length - 1].body);
});

test("ошибка API превращается в TelegramError с кодом", async () => {
  const f = fakeFetch([{ ok: false, error_code: 400, description: "message thread not found" }]);
  await assert.rejects(
    createTelegram({ token: "T", fetch: f.impl }).call("sendMessage", {}),
    (err: unknown) => err instanceof TelegramError && err.code === 400,
  );
});

test("parseMode null отключает разметку", async () => {
  const f = fakeFetch();
  await createTelegram({ token: "T", fetch: f.impl }).sendMessage({
    chatId: -1,
    text: "x",
    parseMode: null,
  });
  assert.equal("parse_mode" in f.calls[0].body, false);
});

test("ответ не JSON — TelegramError с кодом HTTP", async () => {
  const tg = createTelegram({
    token: "T",
    fetch: (async () => new Response("<html>", { status: 502 })) as unknown as typeof fetch,
  });
  const empty = createTelegram({
    token: "T",
    fetch: (async () => new Response("null")) as unknown as typeof fetch,
  });
  await assert.rejects(empty.call("getMe"), TelegramError);
  await assert.rejects(
    tg.call("getMe"),
    (e: unknown) => e instanceof TelegramError && e.code === 502,
  );
});

test("HTML длиннее одного сообщения: теги закрыты в каждом куске, сущности целы", () => {
  const text = `<b>${"слово &amp; <i>дело</i> ".repeat(600)}</b><a href="https://x/?a=1&amp;b=2">конец</a>`;
  const chunks = splitTelegramHtml(text);
  assert.ok(chunks.length > 1);
  for (const c of chunks) {
    const stack: string[] = [];
    for (const [, slash, name] of c.matchAll(/<(\/?)(\w+)[^>]*>/g)) {
      if (slash) assert.equal(stack.pop(), name);
      else stack.push(name);
    }
    assert.deepEqual(stack, []);
    const bare = c.replace(/<\/?\w+(?: href="[^"]*")?>/g, "");
    assert.ok(!/[<>]|&(?!amp;)/.test(bare), "оборван тег или сущность");
    assert.ok(bare.length <= 4096);
  }
  const plain = (s: string) => s.replace(/<[^>]+>|\s+/g, "");
  assert.equal(plain(chunks.join("")), plain(text));
});

test("sendMessage режет HTML по тегам", async () => {
  const sent: string[] = [];
  const tg = createTelegram({
    token: "T",
    fetch: (async (_u: string, init: RequestInit) => {
      sent.push((JSON.parse(String(init.body)) as { text: string }).text);
      return new Response(JSON.stringify({ ok: true, result: { message_id: 1 } }));
    }) as unknown as typeof fetch,
  });
  await tg.sendMessage({ chatId: 1, text: `<b>${"а".repeat(5000)}</b>` });
  assert.equal(sent.length, 2);
  for (const t of sent) assert.match(t, /^<b>а+<\/b>$/);
});

test("splitTelegram не режет эмодзи пополам", () => {
  for (const c of splitTelegram("a" + "😀".repeat(3000)))
    assert.equal(Buffer.from(c).toString(), c);
});

const flood = (retry_after?: unknown) => ({
  ok: false,
  error_code: 429,
  description: "Too Many Requests",
  ...(retry_after === undefined ? {} : { parameters: { retry_after } }),
});

test("429: ждёт retry_after и повторяет тот же кусок, сообщение доходит целиком", async () => {
  const f = fakeFetch([{ ok: true, result: { message_id: 1 } }, flood(7), flood(3)]);
  const waits: number[] = [];
  const sleep = async (ms: number) => void waits.push(ms);
  const text = "строка\n".repeat(900);
  const tg = createTelegram({ token: "T", fetch: f.impl, sleep });
  const { messageIds } = await tg.sendMessage({ chatId: -1, text });
  assert.equal(messageIds.length, 2);
  assert.deepEqual(waits, [7000, 3000]);
  assert.equal(f.calls.length, 4);
  assert.equal(f.calls[1].body.text, f.calls[3].body.text);
});

test("429: просит дольше предела или не говорит сколько — ошибка с retryAfter без ожидания", async () => {
  const sleep = async () => assert.fail("ждать не должен");
  const cases: [number | undefined, number | undefined, number | undefined][] = [
    [61, undefined, 61],
    [undefined, undefined, undefined],
    [5, 0, 5],
  ];
  for (const [after, maxFloodWaitMs, expected] of cases) {
    const f = fakeFetch([flood(after)]);
    const tg = createTelegram({ token: "T", fetch: f.impl, sleep, maxFloodWaitMs });
    await assert.rejects(tg.call("getMe"), (e: TelegramError) => {
      assert.equal(e.code, 429);
      assert.equal(e.retryAfter, expected);
      return true;
    });
    assert.equal(f.calls.length, 1);
  }
});

test("429: испорченный retry_after — ошибка сразу, без повторов", async () => {
  const sleep = async () => assert.fail("ждать не должен");
  for (const after of [1e-20, 0.5, true, "5", [5], -1, 0, null]) {
    const f = fakeFetch([flood(after)]);
    const tg = createTelegram({ token: "T", fetch: f.impl, sleep });
    await assert.rejects(
      tg.call("getMe"),
      (e: unknown) => e instanceof TelegramError && e.retryAfter === undefined,
    );
    assert.equal(f.calls.length, 1);
  }
});

test("429: предел общий у всех кусков сообщения", async () => {
  const f = fakeFetch([
    flood(25),
    { ok: true, result: { message_id: 1 } },
    flood(25),
    { ok: true, result: { message_id: 2 } },
    flood(25),
  ]);
  const waits: number[] = [];
  const sleep = async (ms: number) => void waits.push(ms);
  const tg = createTelegram({ token: "T", fetch: f.impl, sleep });
  await assert.rejects(
    tg.sendMessage({ chatId: -1, text: "строка\n".repeat(1500) }),
    (e: TelegramError) => e.retryAfter === 25,
  );
  assert.deepEqual(waits, [25_000, 25_000]);
});

test("429: предел ожидания — на вызов в сумме, а не на каждый ответ", async () => {
  const f = fakeFetch([flood(40), flood(40)]);
  const waits: number[] = [];
  const sleep = async (ms: number) => void waits.push(ms);
  const tg = createTelegram({ token: "T", fetch: f.impl, sleep });
  await assert.rejects(tg.call("getMe"), TelegramError);
  assert.deepEqual(waits, [40_000]);
});

const longText = Array.from({ length: 250 }, (_, i) => `строка ${i} `.repeat(4)).join("\n");

test("сбой на середине: ушедшие куски в ошибке, продолжение с sentIds без дублей", async () => {
  const whole = fakeFetch();
  await createTelegram({ token: "T", fetch: whole.impl }).sendMessage({
    chatId: 1,
    text: longText,
  });
  assert.ok(whole.calls.length >= 3);
  const ok = (id: number) => ({ ok: true, result: { message_id: id } });
  const f = fakeFetch([ok(1), ok(2), { ok: false, error_code: 500, description: "Internal" }]);
  const tg = createTelegram({ token: "T", fetch: f.impl });
  const err = await tg.sendMessage({ chatId: 1, text: longText }).catch((e: unknown) => e);
  assert.ok(err instanceof TelegramError);
  assert.deepEqual(err.messageIds, [1, 2]);
  const { messageIds } = await tg.sendMessage({
    chatId: 1,
    text: longText,
    sentIds: sentMessageIds(err),
  });
  assert.deepEqual(messageIds.slice(0, 2), [1, 2]);
  assert.equal(messageIds.length, whole.calls.length);
  const texts = f.calls.map((c) => c.body.text);
  texts.splice(2, 1); // неудачная попытка третьего куска
  assert.deepEqual(
    texts,
    whole.calls.map((c) => c.body.text),
  );
});

test("сетевой сбой тоже отдаёт ушедшие куски, тип ошибки прежний", async () => {
  let n = 0;
  const impl = (async () => {
    if (n++ > 0) throw new DOMException("timeout", "TimeoutError");
    return new Response(JSON.stringify({ ok: true, result: { message_id: 7 } }));
  }) as unknown as typeof fetch;
  const err = await createTelegram({ token: "T", fetch: impl })
    .sendMessage({ chatId: 1, text: longText })
    .catch((e: unknown) => e);
  assert.equal((err as Error).name, "TimeoutError");
  assert.deepEqual(sentMessageIds(err), [7]);
  assert.deepEqual(sentMessageIds(new Error("другая")), []);
});

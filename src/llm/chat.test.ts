import assert from "node:assert/strict";
import { test } from "node:test";
import { ChatHttpError, createChat, providerMessage, type ChatCache } from "./chat.ts";

const req = { model: "m", system: "s", user: "u", maxTokens: 10 };

function fakeFetch(steps: (number | "throw" | string)[]) {
  let n = 0;
  const calls: RequestInit[] = [];
  const impl = (async (_url: string, init: RequestInit) => {
    calls.push(init);
    const step = steps[n++];
    if (step === "throw") throw new Error("ECONNRESET");
    if (typeof step === "number") return new Response("{}", { status: step });
    return new Response(JSON.stringify({ choices: [{ message: { content: step } }] }));
  }) as unknown as typeof fetch;
  return { impl, calls };
}

const quiet = { log: () => {}, sleep: async () => {} };

test("429 и 5xx повторяются, затем ответ", async () => {
  const f = fakeFetch([429, 503, "ok"]);
  const chat = createChat({ baseUrl: "https://x/v1/", apiKey: "k", fetch: f.impl, ...quiet });
  assert.equal(await chat.complete(req), "ok");
  assert.equal(f.calls.length, 3);
});

test("сетевой сбой повторяется", async () => {
  const f = fakeFetch(["throw", "ok"]);
  assert.equal(
    await createChat({ baseUrl: "https://x", apiKey: "k", fetch: f.impl, ...quiet }).complete(req),
    "ok",
  );
});

test("400 не повторяется, отказ — null", async () => {
  const f = fakeFetch([400, "ok"]);
  assert.equal(
    await createChat({ baseUrl: "https://x", apiKey: "k", fetch: f.impl, ...quiet }).complete(req),
    null,
  );
  assert.equal(f.calls.length, 1);
});

test("попытки кончились — null; паузы нарастают", async () => {
  const pauses: number[] = [];
  const f = fakeFetch([500, 500, 500]);
  const chat = createChat({
    baseUrl: "https://x",
    apiKey: "k",
    fetch: f.impl,
    backoffMs: 100,
    log: () => {},
    sleep: async (ms) => {
      pauses.push(ms);
    },
  });
  assert.equal(await chat.complete(req), null);
  assert.deepEqual(pauses, [100, 200]);
});

test("кэш: попадание без сети, промах пишется после ответа, сбой кэша не роняет вызов", async () => {
  const store = new Map<string, string>([["hit", "from-cache"]]);
  const cache: ChatCache = {
    get: async (k) => store.get(k) ?? null,
    set: async (k, v) => void store.set(k, v),
  };
  const f = fakeFetch(["fresh"]);
  const chat = createChat({ baseUrl: "https://x", apiKey: "k", fetch: f.impl, cache, ...quiet });
  assert.equal(await chat.complete({ ...req, cacheKey: "hit" }), "from-cache");
  assert.equal(f.calls.length, 0);
  assert.equal(await chat.complete({ ...req, cacheKey: "miss" }), "fresh");
  assert.equal(store.get("miss"), "fresh");

  const broken: ChatCache = {
    get: async () => {
      throw new Error("db down");
    },
    set: async () => {
      throw new Error("db down");
    },
  };
  const f2 = fakeFetch(["ok"]);
  assert.equal(
    await createChat({
      baseUrl: "https://x",
      apiKey: "k",
      fetch: f2.impl,
      cache: broken,
      ...quiet,
    }).complete({ ...req, cacheKey: "k" }),
    "ok",
  );
});

test("без ключа — null без запроса", async () => {
  const f = fakeFetch(["ok"]);
  assert.equal(
    await createChat({ baseUrl: "https://x", apiKey: "", fetch: f.impl, ...quiet }).complete(req),
    null,
  );
  assert.equal(f.calls.length, 0);
});

test("completeDetailed: тело запроса дополняется, расход и причина остановки читаются", async () => {
  const calls: RequestInit[] = [];
  const impl = (async (_url: string, init: RequestInit) => {
    calls.push(init);
    return new Response(
      JSON.stringify({
        choices: [{ message: { content: " текст " }, finish_reason: "length" }],
        usage: {
          prompt_tokens: 10,
          completion_tokens: 40,
          cost: 0.0123,
          completion_tokens_details: { reasoning_tokens: 30 },
        },
      }),
    );
  }) as unknown as typeof fetch;
  const store = new Map<string, string>();
  const cache: ChatCache = {
    get: async (k) => store.get(k) ?? null,
    set: async (k, v) => void store.set(k, v),
  };
  const chat = createChat({ baseUrl: "https://x", apiKey: "k", fetch: impl, cache, ...quiet });
  const res = await chat.completeDetailed({
    ...req,
    cacheKey: "c1",
    body: { reasoning: { effort: "medium" } },
  });
  assert.deepEqual(res, {
    text: "текст",
    model: "m",
    finishReason: "length",
    usage: { promptTokens: 10, completionTokens: 40, reasoningTokens: 30, costUsd: 0.0123 },
  });
  const sent = JSON.parse(String(calls[0].body));
  assert.deepEqual(sent.reasoning, { effort: "medium" });
  assert.equal(sent.model, "m");
  assert.equal(store.size, 0, "обрезанный ответ не кэшируется");
});

test("completeDetailed: попадание в кэш без сети и без расхода", async () => {
  const f = fakeFetch(["не должен вызываться"]);
  const cache: ChatCache = { get: async () => "из кэша", set: async () => {} };
  const res = await createChat({
    baseUrl: "https://x",
    apiKey: "k",
    fetch: f.impl,
    cache,
    ...quiet,
  }).completeDetailed({ ...req, cacheKey: "c" });
  assert.equal(res?.text, "из кэша");
  assert.equal(res?.finishReason, "cache");
  assert.equal(res?.usage.costUsd, 0);
  assert.equal(f.calls.length, 0);
});

test("completeDetailed: стоимость xAI в тиках и нано-долларах, модель из ответа", async () => {
  const reply = (usage: object) =>
    (async () =>
      new Response(
        JSON.stringify({ model: "grok-4.3-0115", choices: [{ message: { content: "x" } }], usage }),
      )) as unknown as typeof fetch;
  const run = (usage: object) =>
    createChat({
      baseUrl: "https://x",
      apiKey: "k",
      fetch: reply(usage),
      ...quiet,
    }).completeDetailed(req);
  const ticks = await run({
    prompt_tokens: 900,
    completion_tokens: 300,
    cost_in_usd_ticks: 18_750_000,
  });
  assert.equal(ticks?.usage.costUsd, 0.001875);
  assert.equal(ticks?.model, "grok-4.3-0115");
  assert.equal((await run({ cost_in_nano_usd: 2_500_000 }))?.usage.costUsd, 0.0025);
  assert.equal((await run({ prompt_tokens: 1 }))?.usage.costUsd, 0);
});

test("части сообщения: видео уходит в content пользователя как есть", async () => {
  const { impl, calls } = fakeFetch(["пересказ"]);
  const chat = createChat({ baseUrl: "https://x", apiKey: "k", fetch: impl, ...quiet });
  const user = [
    { type: "text" as const, text: "перескажи" },
    { type: "video_url" as const, video_url: { url: "https://www.youtube.com/watch?v=abc" } },
  ];
  assert.equal(await chat.complete({ ...req, user }), "пересказ");
  const sent = JSON.parse(String(calls[0].body));
  assert.deepEqual(sent.messages, [
    { role: "system", content: "s" },
    { role: "user", content: user },
  ]);
});

const OR_402 = JSON.stringify({
  error: { message: "This request requires more credits, or fewer max_tokens.", code: 402 },
});

function statusFetch(status: number, body: string) {
  let calls = 0;
  const impl = (async () => {
    calls++;
    return new Response(body, { status });
  }) as unknown as typeof fetch;
  return { impl, calls: () => calls };
}

test("402 без throwOn — прежний null, в логе код и текст провайдера", async () => {
  const f = statusFetch(402, OR_402);
  const lines: string[] = [];
  const chat = createChat({
    baseUrl: "https://x",
    apiKey: "k",
    fetch: f.impl,
    sleep: async () => {},
    log: (l) => lines.push(l),
  });
  assert.equal(await chat.complete(req), null);
  assert.equal(f.calls(), 1);
  assert.deepEqual(lines, ["HTTP 402: This request requires more credits, or fewer max_tokens."]);
});

test("throwOn: 402 — ChatHttpError с кодом и текстом, без повторов", async () => {
  const f = statusFetch(402, OR_402);
  const chat = createChat({
    baseUrl: "https://x",
    apiKey: "k",
    fetch: f.impl,
    throwOn: [401, 402, 403],
    ...quiet,
  });
  await assert.rejects(chat.completeDetailed(req), (err: unknown) => {
    assert.ok(err instanceof ChatHttpError);
    assert.equal(err.status, 402);
    assert.equal(err.body, "This request requires more credits, or fewer max_tokens.");
    assert.match(err.message, /^HTTP 402: This request requires more credits/);
    return true;
  });
  assert.equal(f.calls(), 1);
});

test("throwOn не задевает другие коды: 400 — null, 503 — повторы", async () => {
  const opts = { baseUrl: "https://x", apiKey: "k", throwOn: [402], ...quiet };
  const bad = statusFetch(400, "{}");
  assert.equal(await createChat({ ...opts, fetch: bad.impl }).complete(req), null);
  const down = statusFetch(503, "upstream");
  assert.equal(await createChat({ ...opts, fetch: down.impl }).complete(req), null);
  assert.equal(down.calls(), 3);
});

test("тело ответа обрезается до 500 символов, не-JSON идёт как есть", async () => {
  const f = statusFetch(403, `  ${"x".repeat(900)}  `);
  const chat = createChat({
    baseUrl: "https://x",
    apiKey: "k",
    fetch: f.impl,
    throwOn: [403],
    ...quiet,
  });
  await assert.rejects(chat.complete(req), (err: unknown) => {
    assert.ok(err instanceof ChatHttpError);
    assert.equal(err.body.length, 500);
    return true;
  });
});

test("providerMessage: error.message из JSON, иначе текст", () => {
  assert.equal(providerMessage(OR_402), "This request requires more credits, or fewer max_tokens.");
  assert.equal(providerMessage("Bad Gateway\n"), "Bad Gateway");
  assert.equal(providerMessage('{"error":{}}'), '{"error":{}}');
});

function emptyReply(content: string | null) {
  return (async () =>
    new Response(
      JSON.stringify({
        model: "m-0115",
        choices: [{ message: { content }, finish_reason: "length" }],
        usage: {
          prompt_tokens: 900,
          completion_tokens: 4000,
          cost: 0.06,
          completion_tokens_details: { reasoning_tokens: 4000 },
        },
      }),
    )) as unknown as typeof fetch;
}

test("пустой ответ: вызов даёт null, а расход приходит в onEmpty один раз", async () => {
  for (const content of [null, "", "  \n"]) {
    const seen: unknown[] = [];
    const chat = createChat({
      baseUrl: "https://x",
      apiKey: "k",
      fetch: emptyReply(content),
      ...quiet,
      onEmpty: (res, r) => void seen.push([res, r.model]),
    });
    assert.equal(await chat.completeDetailed(req), null);
    assert.deepEqual(seen, [
      [
        {
          text: "",
          model: "m-0115",
          finishReason: "length",
          usage: {
            promptTokens: 900,
            completionTokens: 4000,
            reasoningTokens: 4000,
            costUsd: 0.06,
          },
        },
        "m",
      ],
    ]);
  }
});

test("пустой ответ: сбой onEmpty не роняет вызов, без onEmpty расход виден в логе", async () => {
  const lines: string[] = [];
  const opts = {
    baseUrl: "https://x",
    apiKey: "k",
    fetch: emptyReply(""),
    log: lines.push.bind(lines),
  };
  const broken = createChat({
    ...opts,
    onEmpty: async () => {
      throw new Error("db down");
    },
  });
  assert.equal(await broken.complete(req), null);
  assert.equal(lines.pop(), "onEmpty failed: db down");
  assert.equal(await createChat(opts).complete(req), null);
  assert.equal(lines.pop(), "empty answer: finish=length tokens=4000 cost=$0.06");
});

test("непустой ответ и отказ HTTP onEmpty не вызывают", async () => {
  const f = fakeFetch(["ok", 400]);
  let calls = 0;
  const chat = createChat({
    baseUrl: "https://x",
    apiKey: "k",
    fetch: f.impl,
    ...quiet,
    onEmpty: () => void calls++,
  });
  assert.equal(await chat.complete(req), "ok");
  assert.equal(await chat.complete(req), null);
  assert.equal(calls, 0);
});

const bodies = (...steps: string[]) => {
  let n = 0;
  return {
    calls: () => n,
    impl: (async () => new Response(steps[n++])) as unknown as typeof fetch,
  };
};
const good = JSON.stringify({ choices: [{ message: { content: "ok" } }] });

test("обрыв на теле ответа и HTML вместо JSON: повтор, затем null, а не исключение", async () => {
  const f = bodies("<html>502</html>", good);
  const chat = createChat({ baseUrl: "https://x", apiKey: "k", fetch: f.impl, ...quiet });
  assert.equal(await chat.complete(req), "ok");
  const bad = bodies('{"cho', '{"cho', '{"cho');
  const failing = createChat({ baseUrl: "https://x", apiKey: "k", fetch: bad.impl, ...quiet });
  assert.equal(await failing.complete(req), null);
  assert.equal(bad.calls(), 3);
});

test("ошибка внутри ответа 200: 502 повторяется, 402 из throwOn — исключение", async () => {
  const err = (code: number) => JSON.stringify({ error: { code, message: "нет" } });
  const f = bodies(err(502), good);
  const opts = { baseUrl: "https://x", apiKey: "k", ...quiet };
  assert.equal(await createChat({ ...opts, fetch: f.impl }).complete(req), "ok");
  await assert.rejects(
    createChat({ ...opts, fetch: bodies(err(402)).impl, throwOn: [402] }).complete(req),
    (e: unknown) => e instanceof ChatHttpError && e.status === 402 && e.body === "нет",
  );
});

test("текст массивом частей склеивается", async () => {
  const content = [
    { type: "text", text: "при" },
    { type: "text", text: "вет" },
  ];
  const f = bodies(JSON.stringify({ choices: [{ message: { content } }] }));
  const chat = createChat({ baseUrl: "https://x", apiKey: "k", fetch: f.impl, ...quiet });
  assert.equal(await chat.complete(req), "привет");
});

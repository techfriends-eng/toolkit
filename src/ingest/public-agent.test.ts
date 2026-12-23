import assert from "node:assert/strict";
import { createServer, type RequestListener } from "node:http";
import type { AddressInfo } from "node:net";
import test, { after } from "node:test";
import { fetchText } from "./extract-html.ts";
import { createPublicAgent, isPublicAddress } from "./public-agent.ts";

const servers: ReturnType<typeof createServer>[] = [];
after(() => servers.forEach((s) => (s.close(), s.closeAllConnections())));

/** Сервер на всех адресах: 127.0.0.1 играет публичный, остальные внутренние. */
async function site(handler: RequestListener) {
  const seen: string[] = [];
  const server = createServer((req, res) => {
    seen.push(`${req.headers.host?.split(":")[0]}${req.url}`);
    handler(req, res);
  });
  servers.push(server);
  await new Promise<void>((done) => server.listen(0, "0.0.0.0", done));
  return { port: (server.address() as AddressInfo).port, seen };
}

const dns = (table: Record<string, string[]>) =>
  createPublicAgent(
    (ip) => ip === "127.0.0.1",
    (host, _options, callback) =>
      callback(
        null,
        (table[host] ?? []).map((address) => ({ address, family: 4 })),
      ),
  );

test("isPublicAddress: внутренние и служебные сети отклоняются, публичные проходят", () => {
  for (const ip of [
    "0.0.0.0",
    "10.1.2.3",
    "100.78.10.70",
    "127.0.0.1",
    "169.254.169.254",
    "172.16.0.1",
    "172.31.255.255",
    "192.168.1.1",
    "224.0.0.1",
    "255.255.255.255",
    "::",
    "::1",
    "::ffff:127.0.0.1",
    "64:ff9b::a9fe:a9fe",
    "fd7a:115c:a1e0::1",
    "fe80::1",
    "2001:0:7f00:1::",
    "2002:7f00:1::",
    "не адрес",
  ])
    assert.equal(isPublicAddress(ip), false, ip);
  for (const ip of [
    "1.1.1.1",
    "100.63.0.1",
    "100.128.0.1",
    "172.32.0.1",
    "223.255.255.1",
    "2606:4700::1111",
    "2001:4860:4860::8888",
  ])
    assert.equal(isPublicAddress(ip), true, ip);
});

test("fetchText: внутренний адрес цифрами в любой записи и localhost — отказ без запроса", async () => {
  const s = await site((_req, res) => res.end("секрет"));
  for (const host of [
    "127.0.0.1",
    "localhost",
    "2130706433",
    "0x7f.1",
    "[::1]",
    "[::ffff:127.0.0.1]",
  ])
    await assert.rejects(fetchText(`http://${host}:${s.port}/`), /внутренний адрес запрещён/, host);
  assert.deepEqual(s.seen, []);
});

test("fetchText: публичный сайт открывается, редирект внутри него проходит", async () => {
  const s = await site((req, res) => {
    if (req.url === "/old") res.writeHead(302, { location: "/new" }).end();
    else res.end("текст");
  });
  const agent = dns({ "site.test": ["127.0.0.1"] });
  assert.equal(await fetchText(`http://site.test:${s.port}/old`, 5000, 1000, agent), "текст");
  assert.deepEqual(s.seen, ["site.test/old", "site.test/new"]);
});

test("fetchText: редирект на внутренний адрес, цифрами и именем, не запрашивается", async () => {
  for (const target of ["127.0.0.2", "inner.test"]) {
    const s = await site((req, res) => {
      if (req.url === "/a")
        res.writeHead(302, { location: `http://${target}:${s.port}/secret` }).end();
      else res.end("секрет");
    });
    const agent = dns({ "site.test": ["127.0.0.1"], "inner.test": ["127.0.0.2"] });
    await assert.rejects(
      fetchText(`http://site.test:${s.port}/a`, 5000, 1000, agent),
      /внутренний адрес запрещён/,
    );
    assert.deepEqual(s.seen, ["site.test/a"]);
  }
});

test("fetchText: из ответа DNS берётся только публичный адрес", async () => {
  const s = await site((req, res) => res.end(req.socket.localAddress));
  const agent = dns({ "mixed.test": ["127.0.0.2", "127.0.0.1"] });
  assert.equal(await fetchText(`http://mixed.test:${s.port}/`, 5000, 1000, agent), "127.0.0.1");
});

test("fetchText: оба адреса хоста недоступны — в ошибке видна причина по каждому", async () => {
  const s = createServer();
  await new Promise<void>((done) => s.listen(0, "127.0.0.1", done));
  const { port } = s.address() as AddressInfo;
  await new Promise((done) => s.close(done));
  const agent = createPublicAgent(
    () => true,
    (_host, _options, callback) =>
      callback(null, [
        { address: "127.0.0.1", family: 4 },
        { address: "127.0.0.2", family: 4 },
      ]),
  );
  await assert.rejects(
    fetchText(`http://two.test:${port}/`, 5000, 1000, agent),
    /ECONNREFUSED 127\.0\.0\.1.*ECONNREFUSED 127\.0\.0\.2/,
  );
});

test("fetchText: сверх maxBytes ответ не скачивается", async () => {
  let sent = 0;
  const { port } = await site((_req, res) => {
    const timer = setInterval(() => {
      sent += 65536;
      res.write("a".repeat(65536));
    }, 5);
    res.on("close", () => clearInterval(timer));
  });
  // Ответ без конца: чтение целиком упёрлось бы в таймаут.
  const text = await fetchText(`http://127.0.0.1:${port}/`, 3000, 100_000, dns({}));
  assert.equal(text.length, 100_000);
  assert.ok(sent < 5_000_000, `сервер отдал ${sent}`);
});

test("fetchText: windows-1251 из заголовка, meta и XML; обрезка не рвёт букву", async () => {
  const cp1251 = Buffer.from([0xcf, 0xf0, 0xe8, 0xe2, 0xe5, 0xf2]); // «Привет»
  const { port } = await site((req, res) => {
    if (req.url === "/header") res.setHeader("content-type", "text/html; charset=windows-1251");
    if (req.url === "/meta") res.write('<meta charset="windows-1251">');
    if (req.url === "/xml") res.write('<?xml version="1.0" encoding="windows-1251"?>');
    res.end(req.url === "/utf8" ? "Привет" : cp1251);
  });
  const get = (path: string, max?: number) =>
    fetchText(`http://127.0.0.1:${port}${path}`, 3000, max, dns({}));
  for (const path of ["/header", "/meta", "/xml"]) assert.match(await get(path), /Привет$/, path);
  assert.equal(await get("/utf8", 5), "Пр");
});

test("fetchText: обрыв на теле называет адрес", async () => {
  const { port } = await site((_req, res) => {
    res.setHeader("content-length", "1000");
    res.write("начало", () => res.destroy());
  });
  const url = `http://127.0.0.1:${port}/x`;
  await assert.rejects(fetchText(url, 3000, undefined, dns({})), (e: Error) =>
    e.message.includes(url),
  );
});

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  appendFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, afterEach, before, beforeEach, describe, it } from "node:test";
import {
  backup,
  expired,
  isoWeek,
  main,
  readConfig,
  redact,
  refsOf,
  verify,
  type Config,
} from "./github-backup.ts";

const TOKEN = "secret-token-value";

describe("чистая логика", () => {
  it("неделя ISO на границе года", () => {
    assert.equal(isoWeek("2027-01-03"), "2026-W53");
    assert.equal(isoWeek("2027-01-04"), "2027-W01");
  });

  it("хранит 14 дней и 8 недель, лишний снимок того же дня удаляет", () => {
    const names: string[] = [];
    for (let i = 0; i < 100; i++) {
      const day = new Date(Date.UTC(2026, 11, 23 - i)).toISOString().slice(0, 10);
      names.push(`${day}T003000Z`);
    }
    names.push("2026-12-23T120000Z");
    const kept = names.filter((name) => !expired(names).includes(name));
    assert.ok(kept.includes("2026-12-23T120000Z"));
    assert.ok(!kept.includes("2026-12-23T003000Z"));
    // 14 дней задевают 3 недели (W52, W51, W50), ещё 5 недельных снимков старше.
    assert.equal(kept.length, 19);
  });

  it("после простоя старые снимки остаются", () => {
    assert.deepEqual(expired(["2026-01-01T003000Z", "2026-12-23T003000Z"]), []);
  });

  it("ссылки: merge-ссылки PR и разыменованные теги не считаются", () => {
    const sha = (c: string) => c.repeat(40);
    const remote = refsOf(
      [
        "ref: refs/heads/main\tHEAD",
        `${sha("1")}\tHEAD`,
        `${sha("1")}\trefs/heads/main`,
        `${sha("2")}\trefs/pull/1/merge`,
        `${sha("3")}\trefs/tags/v1`,
        `${sha("4")}\trefs/tags/v1^{}`,
      ].join("\n"),
    );
    assert.equal(remote.count, 2);
    assert.deepEqual(remote, refsOf(`${sha("3")} refs/tags/v1\n${sha("1")} refs/heads/main`));
  });

  it("токен вычищается из текста в обоих видах", () => {
    const b64 = Buffer.from(`x-access-token:${TOKEN}`).toString("base64");
    assert.equal(redact(`${TOKEN} и ${b64}`, TOKEN), "*** и ***");
  });
});

describe("копия и восстановление на локальных репозиториях", () => {
  let root: string;
  let server: Server;
  let cfg: Config;
  let repos: string[];
  let fail: string | undefined;
  let requests: string[];
  let issues: object[];

  const sh = (cwd: string, ...args: string[]) =>
    execFileSync(
      "git",
      ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", ...args],
      { cwd, encoding: "utf8" },
    );
  const origin = (name: string) => join(root, "git/acme", `${name}.git`);
  const seed = (name: string, bytes = 10) => {
    const work = join(root, "work", name);
    mkdirSync(work, { recursive: true });
    mkdirSync(join(root, "git/acme"), { recursive: true });
    sh(work, "init", "-q", "-b", "main");
    // Случайные байты не сжимаются: размер копии виден по размеру файла.
    writeFileSync(join(work, "a"), execFileSync("head", ["-c", String(bytes), "/dev/urandom"]));
    sh(work, "add", ".");
    sh(work, "commit", "-qm", "one");
    sh(work, "branch", "feature");
    sh(work, "tag", "-a", "v1", "-m", "v1");
    sh(work, "update-ref", "refs/pull/7/head", "HEAD");
    sh(work, "update-ref", "refs/pull/7/merge", "HEAD");
    sh(root, "clone", "-q", "--mirror", work, origin(name));
  };
  const snapshots = () =>
    readdirSync(cfg.dir)
      .filter((n) => /^\d.*Z$/.test(n))
      .sort();
  const day = (n: number) => new Date(Date.UTC(2026, 11, n));

  before(async () => {
    process.env.GHBACKUP_RETRY_MS = "0";
    server = createServer((req, res) => {
      const url = new URL(req.url!, "http://x");
      requests.push(url.pathname);
      if (req.headers.authorization !== `Bearer ${TOKEN}`) return res.writeHead(401).end("{}");
      if (fail && url.pathname.includes(fail)) return res.writeHead(500).end();
      let body: object[] = [];
      if (url.pathname === "/orgs/acme/repos") {
        body = repos.map((name) => ({ name, has_issues: true }));
      } else if (url.pathname.endsWith("/issues")) {
        body = issues;
      } else if (url.pathname.endsWith("/pulls")) {
        body = [{ number: 7, updated_at: "2026-12-01T00:00:00Z" }];
      } else if (url.pathname.endsWith("/reviews")) {
        body = [{ id: 1, state: "APPROVED" }];
      }
      // По одной записи на страницу: проверяется переход по Link.
      const page = Number(url.searchParams.get("page") ?? 1);
      if (page < body.length) {
        url.searchParams.set("page", String(page + 1));
        res.setHeader("link", `<${cfg.api}${url.pathname}${url.search}>; rel="next"`);
      }
      res.end(JSON.stringify(body.slice(page - 1, page)));
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  });
  after(() => {
    server.close();
    delete process.env.GHBACKUP_RETRY_MS;
  });
  afterEach(() => rmSync(root, { recursive: true, force: true }));
  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "ghbackup-"));
    repos = ["alpha", "beta"];
    fail = undefined;
    requests = [];
    issues = [{ number: 1 }, { number: 2 }, { number: 7, pull_request: {} }];
    cfg = {
      org: "acme",
      dir: join(root, "out"),
      token: TOKEN,
      api: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
      git: join(root, "git"),
      minFreeGb: 0,
    };
    seed("alpha", 5000);
    seed("beta");
  });

  it("ветки, теги, PR и ветка по умолчанию возвращаются из копии", async () => {
    assert.equal(await backup(cfg, { now: day(1) }), 0);
    const restored = join(root, "restored.git");
    sh(root, "clone", "-q", "--mirror", join(cfg.dir, "latest/alpha.bundle"), restored);
    const refs = sh(restored, "for-each-ref", "--format=%(refname)").trim().split("\n");
    assert.deepEqual(refs, [
      "refs/heads/feature",
      "refs/heads/main",
      "refs/pull/7/head",
      "refs/tags/v1",
    ]);
    assert.equal(sh(restored, "symbolic-ref", "HEAD").trim(), "refs/heads/main");
    const manifest = JSON.parse(readFileSync(join(cfg.dir, "latest/manifest.json"), "utf8"));
    assert.equal(manifest.repos[0].meta.issues, 2);
    assert.equal(manifest.repos[0].meta.pulls, 1);
    execFileSync("sha256sum", ["-c", "--quiet", "SHA256SUMS"], { cwd: join(cfg.dir, "latest") });
    assert.equal(await verify(cfg), 0);
  });

  it("без изменений файл не дублируется и ревью не запрашиваются; новый коммит скачивается", async () => {
    await backup(cfg, { now: day(1) });
    requests = [];
    sh(join(root, "work/beta"), "commit", "-q", "--allow-empty", "-m", "two");
    sh(join(root, "work/beta"), "push", "-q", origin("beta"), "main");
    assert.equal(await backup(cfg, { now: day(2) }), 0);
    const ino = (snap: string, file: string) => statSync(join(cfg.dir, snap, file)).ino;
    const [a, b] = snapshots();
    assert.equal(ino(a, "alpha.bundle"), ino(b, "alpha.bundle"));
    assert.notEqual(ino(a, "beta.bundle"), ino(b, "beta.bundle"));
    assert.ok(!requests.some((path) => path.endsWith("/reviews")));
  });

  it("новый репозиторий попадает в копию сам", async () => {
    await backup(cfg, { now: day(1) });
    seed("gamma");
    repos.push("gamma");
    assert.equal(await backup(cfg, { now: day(2) }), 0);
    assert.ok(existsSync(join(cfg.dir, "latest/gamma.bundle")));
  });

  it("потеря истории: код 1, прошлая копия цела; --accept принимает", async () => {
    await backup(cfg, { now: day(1) });
    rmSync(origin("alpha"), { recursive: true });
    sh(root, "init", "-q", "--bare", origin("alpha"));
    assert.equal(await backup(cfg, { now: day(2) }), 1);
    assert.equal(snapshots().length, 1);
    assert.equal(await verify(cfg), 0);
    assert.equal(await backup(cfg, { now: day(3), accept: ["alpha"] }), 0);
    assert.equal(snapshots().length, 2);
  });

  it("исчезнувший репозиторий, исчезнувшие Issues и сбой API — код 1", async () => {
    await backup(cfg, { now: day(1) });
    repos = ["alpha"];
    assert.equal(await backup(cfg, { now: day(2) }), 1);
    repos = ["alpha", "beta"];
    issues = [];
    assert.equal(await backup(cfg, { now: day(3) }), 1);
    issues = [{ number: 1 }, { number: 2 }];
    fail = "/beta/issues/comments";
    assert.equal(await backup(cfg, { now: day(4) }), 1);
    assert.equal(snapshots().length, 1);
  });

  it("испорченный файл находит verify, а следующая ночь скачивает его заново", async () => {
    await backup(cfg, { now: day(1) });
    appendFileSync(join(cfg.dir, "latest/alpha.bundle"), "x");
    assert.equal(await verify(cfg), 1);
    assert.equal(await backup(cfg, { now: day(2) }), 0);
    assert.equal(await verify(cfg), 0);
  });

  it("токен не остаётся на диске, неверный вызов — код 2", async () => {
    await backup(cfg, { now: day(1) });
    const found = execFileSync("sh", ["-c", `grep -rl ${TOKEN} "$1" || true`, "sh", cfg.dir]);
    assert.equal(found.toString(), "");
    assert.equal(await main(["backup", "--oops", "x"], {}), 2);
    assert.equal(await main(["backup"], { GHBACKUP_ORG: "acme", GHBACKUP_DIR: cfg.dir }), 2);
    assert.throws(() => readConfig({ GHBACKUP_DIR: "relative" }, false));
  });
});

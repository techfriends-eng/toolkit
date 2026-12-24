import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { applyMigrations } from "./migrate.ts";

/**
 * База с одним замком и видимостью `_migrations` после COMMIT — столько, сколько нужно ходу миграций. По умолчанию в ней
 * repeatable read: без явного READ COMMITTED транзакция видит то, что было до ожидания замка.
 */
function fakeDb() {
  const done = new Set<string>();
  const ran: string[] = [];
  let owner: object | null = null;
  const waiting: (() => void)[] = [];
  const connect = () => {
    const me = {};
    let pending: string[] = [];
    let snapshot: Set<string> | null = null;
    let committedReads = false;
    const end = (commit: boolean) => {
      if (commit) for (const name of pending) done.add(name);
      pending = [];
      if (owner !== me) return;
      owner = null;
      waiting.shift()?.();
    };
    const query = async (sql: string, params: string[] = []) => {
      await new Promise((next) => setImmediate(next));
      if (sql.startsWith("BEGIN")) committedReads = sql.includes("READ COMMITTED");
      else if (sql.includes("pg_advisory_xact_lock")) {
        snapshot = committedReads ? null : new Set(done);
        while (owner !== null) await new Promise<void>((free) => waiting.push(free));
        owner = me;
      } else if (sql === "COMMIT") end(true);
      else if (sql === "ROLLBACK") end(false);
      else if (sql.startsWith("INSERT INTO _migrations")) pending.push(params[0]);
      else if (sql.startsWith("SELECT name")) return { rows: [...done].map((name) => ({ name })) };
      else if (sql.startsWith("SELECT 1"))
        return { rows: (snapshot ?? done).has(params[0]) ? [{}] : [] };
      else if (sql.startsWith("CREATE TABLE IF NOT EXISTS")) assert.equal(owner, me, "без замка");
      else if (sql === "FAIL") throw new Error("syntax error");
      else ran.push(sql);
      return { rows: [] };
    };
    return { query } as unknown as Parameters<typeof applyMigrations>[0];
  };
  return { connect, done, ran };
}

function migrations(files: Record<string, string>): { dir: string; entries: string[] } {
  const dir = mkdtempSync(join(tmpdir(), "migrate-"));
  for (const [name, sql] of Object.entries(files)) writeFileSync(join(dir, name), sql);
  return { dir, entries: Object.keys(files) };
}

const quiet = () => {};

test("два запуска сразу: каждая миграция выполняется один раз и по порядку", async () => {
  const db = fakeDb();
  const { dir, entries } = migrations({ "0001_a.sql": "A", "0002_b.sql": "B" });
  const both = await Promise.all([
    applyMigrations(db.connect(), dir, entries, quiet),
    applyMigrations(db.connect(), dir, entries, quiet),
  ]);
  assert.deepEqual(db.ran, ["A", "B"]);
  assert.deepEqual(both.flat().sort(), ["0001_a.sql", "0002_b.sql"]);
});

test("ошибка миграции: имя в тексте, замок снят, следующий запуск начинает с неё", async () => {
  const db = fakeDb();
  const bad = migrations({ "0001_a.sql": "A", "0002_b.sql": "FAIL" });
  await assert.rejects(
    applyMigrations(db.connect(), bad.dir, bad.entries, quiet),
    /ошибка в 0002_b\.sql: syntax error/,
  );
  assert.deepEqual([...db.done], ["0001_a.sql"]);
  const good = migrations({ "0001_a.sql": "A", "0002_b.sql": "B" });
  assert.deepEqual(await applyMigrations(db.connect(), good.dir, good.entries, quiet), [
    "0002_b.sql",
  ]);
  assert.deepEqual(db.ran, ["A", "B"]);
});

test("таблица миграций не создалась: ROLLBACK снимает замок, второй запуск не ждёт", async () => {
  const db = fakeDb();
  const { dir, entries } = migrations({ "0001_a.sql": "A" });
  const real = db.connect();
  const broken = {
    query: async (sql: string, params?: string[]) => {
      if (sql.startsWith("CREATE TABLE")) throw new Error("permission denied");
      return (real.query as (s: string, p?: string[]) => Promise<unknown>)(sql, params);
    },
  } as unknown as Parameters<typeof applyMigrations>[0];
  await assert.rejects(applyMigrations(broken, dir, entries, quiet), /permission denied/);
  assert.deepEqual(await applyMigrations(db.connect(), dir, entries, quiet), ["0001_a.sql"]);
});

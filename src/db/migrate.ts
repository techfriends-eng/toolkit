import { readdir, readFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import type { Client } from "pg";
import { pendingMigrations } from "./migration-plan.ts";

/**
 * Замок миграций базы: одно число на все проекты toolkit. Внутри транзакции (`_xact_`), а не на сеанс: через пулер
 * в режиме транзакций сеансовый замок остался бы на чужом соединении, и следующий запуск ждал бы его вечно.
 */
const LOCK_SQL = "SELECT pg_advisory_xact_lock(7203918264455170)";

/** Явно: при `default_transaction_isolation = repeatable read` запрос после замка видел бы снимок до него и миграция пошла бы второй раз. */
const BEGIN_SQL = "BEGIN ISOLATION LEVEL READ COMMITTED";

/**
 * Применяет миграции из `dir` к Postgres. Каждый файл выполняется в своей транзакции и
 * записывается в `_migrations`, поэтому повторный запуск безопасен (handbook standards/07-deploy.md). Одновременные
 * запуски идут по очереди: второй ждёт замка и пропускает то, что применил первый.
 *
 * `pg` — peer-зависимость: проекту без БД она не нужна, и toolkit её не тянет.
 * Нет DATABASE_URL — ошибка, а не тихий пропуск: молчаливый успех прячет несконфигурированный хост.
 */
export async function migrate(opts: {
  dir: string | URL;
  databaseUrl?: string;
  log?: (line: string) => void;
}): Promise<{ applied: string[] }> {
  const log = opts.log ?? ((line) => console.log(`[migrate] ${line}`));
  const dir = opts.dir instanceof URL ? fileURLToPath(opts.dir) : opts.dir;
  const databaseUrl = opts.databaseUrl ?? process.env.DATABASE_URL;
  if (!databaseUrl) throw new Error("migrate: DATABASE_URL не задан");

  const entries = await readdir(dir);
  if (pendingMigrations(entries, []).length === 0) {
    log("миграций нет");
    return { applied: [] };
  }

  const { default: pg } = await import("pg");
  const client = new pg.Client({ connectionString: databaseUrl });
  await client.connect();
  try {
    return { applied: await applyMigrations(client, dir, entries, log) };
  } finally {
    await client.end();
  }
}

/** Ход миграций на открытом соединении. Отдельно от `migrate` ради теста одновременных запусков. */
export async function applyMigrations(
  client: Pick<Client, "query">,
  dir: string,
  entries: string[],
  log: (line: string) => void,
): Promise<string[]> {
  const applied: string[] = [];
  // И создание таблицы под замком: два CREATE TABLE IF NOT EXISTS сразу роняют один из запусков.
  try {
    await client.query(BEGIN_SQL);
    await client.query(LOCK_SQL);
    await client.query(
      "CREATE TABLE IF NOT EXISTS _migrations (name TEXT PRIMARY KEY, applied_at TIMESTAMPTZ NOT NULL DEFAULT now())",
    );
    await client.query("COMMIT");
  } catch (err) {
    await client.query("ROLLBACK").catch(() => {});
    throw err;
  }
  const done = (await client.query<{ name: string }>("SELECT name FROM _migrations")).rows.map(
    (r) => r.name,
  );
  for (const { name } of pendingMigrations(entries, done)) {
    const sql = await readFile(join(dir, name), "utf8");
    try {
      await client.query(BEGIN_SQL);
      await client.query(LOCK_SQL);
      const raced = await client.query("SELECT 1 FROM _migrations WHERE name = $1", [name]);
      if (raced.rows.length > 0) {
        await client.query("COMMIT");
        log(`${name} уже применена другим запуском`);
        continue;
      }
      // Простой протокол pg выполняет многооператорный файл целиком.
      await client.query(sql);
      await client.query("INSERT INTO _migrations (name) VALUES ($1)", [name]);
      await client.query("COMMIT");
    } catch (err) {
      await client.query("ROLLBACK").catch(() => {
        // ROLLBACK падает, если соединение умерло — исходная ошибка важнее.
      });
      throw Object.assign(new Error(`migrate: ошибка в ${name}: ${(err as Error).message}`), {
        cause: err,
      });
    }
    log(`применена ${name}`);
    applied.push(name);
  }
  log(applied.length ? `готово, применено ${applied.length}` : "схема актуальна");
  return applied;
}

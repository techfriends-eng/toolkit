// Ночная копия всех репозиториев организации GitHub: код (ветки, теги, головы PR), Issues, PR, комментарии, ревью.
// Один файл без зависимостей: Node 22 и git. Описание, установка и восстановление — README.md рядом.
//
//   node --experimental-strip-types github-backup.ts backup [--only a,b] [--accept a,b]
//   node --experimental-strip-types github-backup.ts verify [снимок]
//
// Код выхода: 0 — всё цело, 1 — копия неполная или битая, 2 — неверный вызов или настройка.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  createReadStream,
  existsSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statfsSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { gunzipSync, gzipSync } from "node:zlib";

const KEEP_DAILY = 14;
const KEEP_WEEKLY = 8;
/** Копия меньше половины прошлой — скорее потеря данных, чем уборка. */
const SHRINK = 0.5;
const SNAPSHOT = /^\d{4}-\d{2}-\d{2}T\d{6}Z$/;
const INCOMPLETE = /^\d{4}-\d{2}-\d{2}T\d{6}Z-incomplete$/;
const PARTIAL = /^\.partial-/;
const REPO_NAME = /^(?!\.{1,2}$)[A-Za-z0-9._-]+$/;

export class ConfigError extends Error {}

export interface Config {
  org: string;
  dir: string;
  token: string;
  api: string;
  git: string;
  minFreeGb: number;
}

export interface RepoEntry {
  name: string;
  /** Ветка по умолчанию; пусто — в репозитории нет коммитов. */
  head: string;
  /** sha256 от списка «объект ссылка»: совпал — ни одна ветка, тег или PR не изменились. */
  refsHash: string;
  refs: number;
  bundle: { sha256: string; bytes: number } | null;
  meta: { sha256: string; issues: number; pulls: number; comments: number };
}

interface Manifest {
  version: 1;
  org: string;
  createdAt: string;
  complete: boolean;
  problems: string[];
  repos: RepoEntry[];
}

interface ApiRepo {
  name: string;
  has_issues: boolean;
}

interface Item {
  number: number;
  updated_at: string;
}

interface Meta {
  repo: ApiRepo;
  issues: unknown[];
  pulls: Item[];
  issueComments: unknown[];
  reviewComments: unknown[];
  reviews: Record<string, unknown[]>;
}

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const message = (err: unknown) => (err instanceof Error ? err.message : String(err));

export function readConfig(env: NodeJS.ProcessEnv, needToken: boolean): Config {
  let token = env.GHBACKUP_TOKEN?.trim() ?? "";
  if (!token && env.GHBACKUP_TOKEN_FILE) {
    try {
      token = readFileSync(env.GHBACKUP_TOKEN_FILE, "utf8").trim();
    } catch (err) {
      const code = (err as NodeJS.ErrnoException).code;
      throw new ConfigError(`не прочитать файл токена ${env.GHBACKUP_TOKEN_FILE}: ${code}`);
    }
  }
  if (needToken && !token) throw new ConfigError("нет токена: задай GHBACKUP_TOKEN_FILE");
  const org = env.GHBACKUP_ORG ?? "";
  if (needToken && !REPO_NAME.test(org)) throw new ConfigError("GHBACKUP_ORG не задана");
  const dir = env.GHBACKUP_DIR ?? "";
  if (!dir.startsWith("/")) throw new ConfigError("GHBACKUP_DIR: нужен абсолютный путь");
  const minFreeGb = Number(env.GHBACKUP_MIN_FREE_GB ?? 5);
  if (!(minFreeGb >= 0)) throw new ConfigError("GHBACKUP_MIN_FREE_GB: нужно число");
  return {
    org,
    dir,
    token,
    api: (env.GHBACKUP_API ?? "https://api.github.com").replace(/\/+$/, ""),
    git: (env.GHBACKUP_GIT ?? "https://github.com").replace(/\/+$/, ""),
    minFreeGb,
  };
}

const basic = (token: string) => Buffer.from(`x-access-token:${token}`).toString("base64");

/** Токен не должен попасть в журнал даже через текст ошибки git. */
export function redact(text: string, token: string): string {
  if (!token) return text;
  return text.replaceAll(token, "***").replaceAll(basic(token), "***");
}

/** Номер недели ISO: «2026-W52». */
export function isoWeek(day: string): string {
  const d = new Date(`${day}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + 4 - (d.getUTCDay() || 7));
  const yearStart = Date.UTC(d.getUTCFullYear(), 0, 1);
  const week = Math.ceil(((d.getTime() - yearStart) / 86_400_000 + 1) / 7);
  return `${d.getUTCFullYear()}-W${String(week).padStart(2, "0")}`;
}

/**
 * Какие полные снимки удалить. Считаются дни и недели, за которые снимок есть, а не возраст:
 * после месяца простоя старые копии не исчезнут в первую же удачную ночь.
 */
export function expired(names: string[]): string[] {
  const days = new Map<string, string>();
  const weeks = new Map<string, string>();
  for (const name of [...names].sort().reverse()) {
    const day = name.slice(0, 10);
    if (!days.has(day)) days.set(day, name);
    const week = isoWeek(day);
    if (!weeks.has(week)) weeks.set(week, name);
  }
  const keep = new Set([
    ...[...days.values()].slice(0, KEEP_DAILY),
    ...[...weeks.values()].slice(0, KEEP_WEEKLY),
  ]);
  return names.filter((name) => !keep.has(name));
}

/** Чем новая копия подозрительно меньше прошлой полной; пустая строка — всё в порядке. */
export function shrunk(prev: RepoEntry, cur: RepoEntry): string {
  const pairs: [string, number, number][] = [
    ["код, байт", prev.bundle?.bytes ?? 0, cur.bundle?.bytes ?? 0],
    ["Issues", prev.meta.issues, cur.meta.issues],
    ["PR", prev.meta.pulls, cur.meta.pulls],
    ["комментарии", prev.meta.comments, cur.meta.comments],
  ];
  return pairs
    .filter(([, was, now]) => now < was * SHRINK)
    .map(([what, was, now]) => `${what}: было ${was}, стало ${now}`)
    .join("; ");
}

function sha256File(path: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const hash = createHash("sha256");
    createReadStream(path)
      .on("error", reject)
      .on("data", (chunk) => hash.update(chunk))
      .on("end", () => resolve(hash.digest("hex")));
  });
}

async function intact(path: string, sha256: string | undefined): Promise<boolean> {
  return !!sha256 && existsSync(path) && (await sha256File(path)) === sha256;
}

/** Жёсткая ссылка: неизменившийся репозиторий не занимает место в каждом снимке. */
function linkOrCopy(from: string, to: string): void {
  try {
    linkSync(from, to);
  } catch {
    copyFileSync(from, to);
  }
}

function git(cfg: Config, args: string[], cwd?: string): string {
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    GIT_TERMINAL_PROMPT: "0",
    GIT_HTTP_LOW_SPEED_LIMIT: "1000",
    GIT_HTTP_LOW_SPEED_TIME: "120",
    LC_ALL: "C",
  };
  delete env.GHBACKUP_TOKEN;
  if (cfg.token && cfg.git.startsWith("https://")) {
    // Через окружение, а не аргументом или в адресе: argv видят все пользователи хоста, адрес git пишет в config.
    const n = Number(env.GIT_CONFIG_COUNT ?? 0);
    env.GIT_CONFIG_COUNT = String(n + 1);
    env[`GIT_CONFIG_KEY_${n}`] = `http.${cfg.git}/.extraheader`;
    env[`GIT_CONFIG_VALUE_${n}`] = `Authorization: Basic ${basic(cfg.token)}`;
  }
  const res = spawnSync("git", args, {
    cwd,
    env,
    encoding: "utf8",
    timeout: 30 * 60_000,
    maxBuffer: 256 * 1024 * 1024,
  });
  if (res.error || res.status !== 0) {
    const why = res.error ? res.error.message : (res.stderr ?? "").trim().slice(-400);
    throw new Error(`git ${args[0]}: ${redact(why, cfg.token)}`);
  }
  return res.stdout;
}

/** Ссылки, которые идут в копию. refs/pull/N/merge GitHub пересоздаёт сам, это не данные. */
export function refsOf(lines: string): { hash: string; count: number } {
  const refs = lines
    .split("\n")
    // «ref: refs/heads/main HEAD» и строка самого HEAD сюда не подходят.
    .map((line) => /^([0-9a-f]{40,64})\s+(refs\/\S+)$/.exec(line.trim())?.slice(1) ?? [])
    .filter(([, ref]) => ref && !ref.endsWith("^{}") && !/^refs\/pull\/\d+\/merge$/.test(ref))
    .map(([sha, ref]) => `${sha} ${ref}`)
    .sort();
  return { hash: createHash("sha256").update(refs.join("\n")).digest("hex"), count: refs.length };
}

const localRefs = (cfg: Config, repo: string) =>
  refsOf(git(cfg, ["-C", repo, "for-each-ref", "--format=%(objectname) %(refname)"]));

/** Восстановить код из файла в пустой каталог и сверить все ссылки с описью. */
function checkRestore(cfg: Config, bundle: string, entry: RepoEntry, tmp: string): void {
  const dir = mkdtempSync(join(tmp, "restore-"));
  try {
    git(cfg, ["clone", "--quiet", "--mirror", bundle, dir]);
    if (localRefs(cfg, dir).hash !== entry.refsHash) {
      throw new Error("после восстановления ветки или теги не совпали с описью");
    }
    git(cfg, ["-C", dir, "fsck", "--connectivity-only", "--no-dangling"]);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

async function apiGet(cfg: Config, url: string): Promise<Response> {
  for (let attempt = 1; ; attempt++) {
    let why: string;
    let wait = attempt * 5;
    try {
      const res = await fetch(url, {
        headers: {
          authorization: `Bearer ${cfg.token}`,
          accept: "application/vnd.github+json",
          "x-github-api-version": "2022-11-28",
          "user-agent": "github-backup",
        },
        // Адрес с перенаправлением (переименованный репозиторий) — ошибка: токен не уходит на чужой адрес.
        redirect: "error",
        signal: AbortSignal.timeout(60_000),
      });
      const limited =
        res.status === 429 ||
        (res.status === 403 &&
          (res.headers.get("x-ratelimit-remaining") === "0" || res.headers.has("retry-after")));
      if (res.status < 500 && !limited) return res;
      why = `HTTP ${res.status}`;
      if (limited) {
        const reset = Number(res.headers.get("x-ratelimit-reset") ?? 0) - Date.now() / 1000;
        wait = Number(res.headers.get("retry-after")) || Math.max(reset, 60);
      }
      await res.body?.cancel();
    } catch (err) {
      why = message((err as Error).cause ?? err);
    }
    // Лимит GitHub сбрасывается не позже чем через час; дольше ждать нечего.
    if (attempt === 4 || wait > 3700)
      throw new Error(`GitHub API ${new URL(url).pathname}: ${why}`);
    await sleep(wait * Number(process.env.GHBACKUP_RETRY_MS ?? 1000));
  }
}

/** Все страницы списка. absent — коды, которые значат «раздел выключен», а не сбой. */
async function apiList<T>(cfg: Config, path: string, absent: number[] = []): Promise<T[]> {
  const out: T[] = [];
  let url: string | undefined = `${cfg.api}${path}${path.includes("?") ? "&" : "?"}per_page=100`;
  while (url) {
    const res = await apiGet(cfg, url);
    if (absent.includes(res.status)) return [];
    if (!res.ok) throw new Error(`GitHub API ${path.split("?")[0]}: HTTP ${res.status}`);
    const page: unknown = await res.json();
    if (!Array.isArray(page)) throw new Error(`GitHub API ${path.split("?")[0]}: ответ не список`);
    out.push(...(page as T[]));
    url = /<([^>]+)>;\s*rel="next"/.exec(res.headers.get("link") ?? "")?.[1];
    if (url && new URL(url).origin !== new URL(cfg.api).origin) {
      throw new Error("GitHub API: следующая страница на чужом адресе");
    }
  }
  return out;
}

async function fetchMeta(cfg: Config, repo: ApiRepo, prev: Meta | undefined): Promise<Meta> {
  const base = `/repos/${cfg.org}/${repo.name}`;
  const absent = repo.has_issues ? [] : [404, 410];
  const order = "state=all&sort=created&direction=asc";
  const issues = await apiList<Record<string, unknown>>(cfg, `${base}/issues?${order}`, absent);
  const issueComments = await apiList(cfg, `${base}/issues/comments`, absent);
  const pulls = await apiList<Item>(cfg, `${base}/pulls?${order}`);
  const reviewComments = await apiList(cfg, `${base}/pulls/comments`);
  // Ревью GitHub отдаёт только по одному PR. Не менявшийся PR берётся из прошлой копии, иначе сотни запросов за ночь.
  const before = new Map(prev?.pulls.map((pull) => [pull.number, pull.updated_at]));
  const reviews: Meta["reviews"] = {};
  for (const { number, updated_at } of pulls) {
    const known = before.get(number) === updated_at ? prev?.reviews[number] : undefined;
    reviews[number] = known ?? (await apiList(cfg, `${base}/pulls/${number}/reviews`));
  }
  return {
    repo,
    // Список Issues у GitHub содержит и PR; они сохраняются отдельно.
    issues: issues.filter((issue) => !("pull_request" in issue)),
    pulls,
    issueComments,
    reviewComments,
    reviews,
  };
}

const bundleName = (repo: string) => `${repo}.bundle`;
const metaName = (repo: string) => `${repo}.meta.json.gz`;
const readMeta = (path: string) => JSON.parse(gunzipSync(readFileSync(path)).toString()) as Meta;
const readManifest = (dir: string) =>
  JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8")) as Manifest;

async function backupRepo(
  cfg: Config,
  repo: ApiRepo,
  out: string,
  prevDir: string | undefined,
  prev: RepoEntry | undefined,
): Promise<RepoEntry> {
  const url = `${cfg.git}/${cfg.org}/${repo.name}.git`;
  const bundle = join(out, bundleName(repo.name));
  const remote = git(cfg, ["ls-remote", "--symref", url]);
  const head = /^ref: refs\/heads\/(\S+)\s+HEAD$/m.exec(remote)?.[1] ?? "";
  const refs = refsOf(remote);
  const entry: RepoEntry = {
    name: repo.name,
    head,
    refsHash: refs.hash,
    refs: refs.count,
    bundle: null,
    meta: { sha256: "", issues: 0, pulls: 0, comments: 0 },
  };

  if (refs.count > 0) {
    const old = prevDir && prev?.bundle ? join(prevDir, bundleName(repo.name)) : "";
    const same = prev?.refsHash === refs.hash && prev.head === head;
    // Сумма старого файла проверяется каждую ночь: испортился на диске — скачается заново.
    if (old && same && (await intact(old, prev?.bundle?.sha256))) {
      linkOrCopy(old, bundle);
      entry.bundle = prev!.bundle;
    } else {
      const work = mkdtempSync(join(out, ".work-"));
      try {
        git(cfg, ["init", "--quiet", "--bare", work]);
        git(cfg, ["-C", work, "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", url,
          "+refs/*:refs/*", "^refs/pull/*/merge"]); // prettier-ignore
        // Между ls-remote и fetch могли запушить: в опись идёт то, что скачано.
        const got = localRefs(cfg, work);
        entry.refsHash = got.hash;
        entry.refs = got.count;
        if (head) git(cfg, ["-C", work, "symbolic-ref", "HEAD", `refs/heads/${head}`]);
        git(cfg, [
          "-C",
          work,
          "bundle",
          "create",
          "--quiet",
          bundle,
          ...(head ? ["HEAD"] : []),
          "--all",
        ]);
        checkRestore(cfg, bundle, entry, out);
        if (head && usesLfs(cfg, work)) {
          console.error(`ВНИМАНИЕ: ${repo.name}: файлы Git LFS в копию не входят`);
        }
      } finally {
        rmSync(work, { recursive: true, force: true });
      }
      entry.bundle = { sha256: await sha256File(bundle), bytes: statSync(bundle).size };
    }
  }

  const oldMeta = prevDir ? join(prevDir, metaName(repo.name)) : "";
  const oldMetaOk = oldMeta !== "" && (await intact(oldMeta, prev?.meta.sha256));
  const meta = await fetchMeta(cfg, repo, oldMetaOk ? readMeta(oldMeta) : undefined);
  const packed = gzipSync(JSON.stringify(meta));
  const metaPath = join(out, metaName(repo.name));
  entry.meta = {
    sha256: createHash("sha256").update(packed).digest("hex"),
    issues: meta.issues.length,
    pulls: meta.pulls.length,
    comments:
      meta.issueComments.length +
      meta.reviewComments.length +
      Object.values(meta.reviews).reduce((sum, list) => sum + list.length, 0),
  };
  if (oldMetaOk && prev?.meta.sha256 === entry.meta.sha256) linkOrCopy(oldMeta, metaPath);
  else writeFileSync(metaPath, packed);
  return entry;
}

function usesLfs(cfg: Config, repo: string): boolean {
  try {
    return git(cfg, ["-C", repo, "show", "HEAD:.gitattributes"]).includes("filter=lfs");
  } catch {
    return false; // файла .gitattributes нет
  }
}

const list = (dir: string, re: RegExp) =>
  readdirSync(dir)
    .filter((name) => re.test(name))
    .sort();

export async function backup(
  cfg: Config,
  opts: { only?: string[]; accept?: string[]; now?: Date } = {},
): Promise<number> {
  const now = opts.now ?? new Date();
  const accept = new Set(opts.accept);
  mkdirSync(cfg.dir, { recursive: true });
  // Остатки прерванного запуска (перезагрузка, kill). Сутки — чтобы не задеть соседний ещё живой запуск.
  for (const name of list(cfg.dir, PARTIAL)) {
    const path = join(cfg.dir, name);
    if (Date.now() - statSync(path).mtimeMs > 86_400_000) rmSync(path, { recursive: true });
  }
  const fs = statfsSync(cfg.dir);
  const freeGb = (fs.bavail * fs.bsize) / 1e9;
  if (freeGb < cfg.minFreeGb) {
    throw new Error(`мало места: ${freeGb.toFixed(1)} ГБ, нужно не меньше ${cfg.minFreeGb}`);
  }

  const prevName = list(cfg.dir, SNAPSHOT).at(-1);
  const prevDir = prevName && join(cfg.dir, prevName);
  const prev = prevDir ? readManifest(prevDir) : undefined;

  const all = await apiList<ApiRepo>(cfg, `/orgs/${cfg.org}/repos?type=all&sort=full_name`);
  if (all.length === 0) throw new Error(`GitHub не отдал ни одного репозитория ${cfg.org}`);
  const wanted = opts.only ? all.filter((repo) => opts.only!.includes(repo.name)) : all;

  const name = now.toISOString().replace(/\.\d+Z$/, "Z").replaceAll(":", ""); // prettier-ignore
  const out = mkdtempSync(join(cfg.dir, `.partial-${name}-`));
  const problems: string[] = [];
  const repos: RepoEntry[] = [];
  for (const repo of wanted) {
    try {
      if (!REPO_NAME.test(repo.name)) throw new Error("недопустимое имя");
      const before = prev?.repos.find((entry) => entry.name === repo.name);
      const entry = await backupRepo(cfg, repo, out, prevDir, before);
      repos.push(entry);
      const loss = before && !accept.has(repo.name) ? shrunk(before, entry) : "";
      if (loss) problems.push(`${repo.name}: копия резко уменьшилась (${loss})`);
      const { issues, pulls, comments } = entry.meta;
      const size = ((entry.bundle?.bytes ?? 0) / 1e6).toFixed(1);
      console.log(`${repo.name}: ${size} МБ, ссылок ${entry.refs}, Issues ${issues}, PR ${pulls}, комментариев и ревью ${comments}`); // prettier-ignore
    } catch (err) {
      problems.push(`${repo.name}: ${message(err)}`);
    }
  }
  const seen = new Set(all.map((repo) => repo.name));
  for (const { name: gone } of prev?.repos ?? []) {
    if (!seen.has(gone) && !accept.has(gone)) {
      problems.push(
        `${gone}: есть в прошлой копии, а в списке GitHub нет (удалён, переименован или закрыт токену)`,
      );
    }
  }
  if (opts.only) problems.push("выборочный запуск (--only): снимок не заменяет полный");

  const complete = problems.length === 0;
  const manifest: Manifest = {
    version: 1,
    org: cfg.org,
    createdAt: now.toISOString(),
    complete,
    problems,
    repos,
  };
  writeFileSync(join(out, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
  // Для проверки без этого скрипта: sha256sum -c SHA256SUMS.
  const sums = repos.flatMap((r) => [
    ...(r.bundle ? [`${r.bundle.sha256}  ${bundleName(r.name)}`] : []),
    `${r.meta.sha256}  ${metaName(r.name)}`,
  ]);
  writeFileSync(join(out, "SHA256SUMS"), sums.join("\n") + "\n");

  const final = join(cfg.dir, complete ? name : `${name}-incomplete`);
  renameSync(out, final);
  // Неполные снимки полных не вытесняют, но и копиться не должны.
  for (const old of list(cfg.dir, INCOMPLETE).slice(0, -KEEP_DAILY)) {
    rmSync(join(cfg.dir, old), { recursive: true });
  }
  if (!complete) {
    console.error(`СБОЙ: копия неполная, старые копии не удалялись. ${final}`);
    for (const problem of problems) console.error(`- ${problem}`);
    return 1;
  }
  const link = join(cfg.dir, `.partial-latest-${process.pid}`);
  symlinkSync(name, link);
  renameSync(link, join(cfg.dir, "latest"));
  for (const old of expired(list(cfg.dir, SNAPSHOT))) {
    rmSync(join(cfg.dir, old), { recursive: true });
  }
  const total = repos.reduce((sum, r) => sum + (r.bundle?.bytes ?? 0), 0) / 1e6;
  console.log(`OK: ${repos.length} репозиториев, ${total.toFixed(0)} МБ кода, ${final}`);
  return 0;
}

/** Пробное восстановление всего снимка: суммы, клон из каждого файла, сверка ссылок, чтение Issues. */
export async function verify(cfg: Config, snapshot = "latest"): Promise<number> {
  const dir = join(cfg.dir, snapshot);
  const manifest = readManifest(dir);
  const tmp = mkdtempSync(join(cfg.dir, ".partial-verify-"));
  const problems: string[] = [];
  try {
    for (const entry of manifest.repos) {
      try {
        if (entry.bundle) {
          const bundle = join(dir, bundleName(entry.name));
          if (!(await intact(bundle, entry.bundle.sha256))) throw new Error("файл кода испорчен");
          checkRestore(cfg, bundle, entry, tmp);
        }
        const meta = join(dir, metaName(entry.name));
        if (!(await intact(meta, entry.meta.sha256))) throw new Error("файл Issues испорчен");
        if (readMeta(meta).issues.length !== entry.meta.issues) {
          throw new Error("число Issues не совпало с описью");
        }
        console.log(`${entry.name}: восстановлен, ссылок ${entry.refs}`);
      } catch (err) {
        problems.push(`${entry.name}: ${message(err)}`);
      }
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  if (!manifest.complete) problems.push("снимок помечен как неполный");
  if (problems.length > 0) {
    console.error(`СБОЙ: ${dir}`);
    for (const problem of problems) console.error(`- ${problem}`);
    return 1;
  }
  console.log(`OK: ${manifest.repos.length} репозиториев восстанавливаются, ${dir}`);
  return 0;
}

const USAGE = "вызов: github-backup.ts backup [--only a,b] [--accept a,b] | verify [снимок]";

export async function main(argv: string[], env: NodeJS.ProcessEnv): Promise<number> {
  // В копии закрытый код и переписка: каталог и файлы видит только их владелец.
  process.umask(0o077);
  const [command, ...rest] = argv;
  try {
    if (command === "verify" && rest.length <= 1) {
      const snapshot = rest[0] ?? "latest";
      if (snapshot !== "latest" && !SNAPSHOT.test(snapshot) && !INCOMPLETE.test(snapshot)) {
        throw new ConfigError(`нет такого снимка: ${snapshot}`);
      }
      return await verify(readConfig(env, false), snapshot);
    }
    if (command !== "backup" || rest.length % 2 !== 0) throw new ConfigError(USAGE);
    const opts: { only?: string[]; accept?: string[] } = {};
    for (let i = 0; i < rest.length; i += 2) {
      const names = rest[i + 1].split(",").filter(Boolean);
      if (rest[i] === "--only") opts.only = names;
      else if (rest[i] === "--accept") opts.accept = names;
      else throw new ConfigError(USAGE);
    }
    return await backup(readConfig(env, true), opts);
  } catch (err) {
    console.error(`СБОЙ: ${message(err)}`);
    return err instanceof ConfigError ? 2 : 1;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.exitCode = await main(process.argv.slice(2), process.env);
}

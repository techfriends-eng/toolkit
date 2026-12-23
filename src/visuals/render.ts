import { spawnSync, type SpawnSyncReturns } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, normalize } from "node:path";

/**
 * Картинки статьи: Mermaid → PNG (mmdc, scale 3), затем JPG нужного размера на фоне и чистка метаданных
 * (exiftool). Команды — bash-строка, её выполняет `Runner`: контейнер (`dockerRunner`, спутники) или
 * текущая машина (`localRunner`, образ wiki_visualizer). Нужны mmdc, convert, identify, exiftool.
 * Перенесено из bds-satellites src/lib/visuals/render.ts (bds-content ADR 0001, п. 4c): палитра сайта
 * (brand) осталась в проекте и приходит сюда готовыми `decorate` и `config`.
 */
export type Runner = (cmd: string) => { rc: number; out: string };

/** Вызов docker CLI: аргументы → код и вывод. Подменяется в тестах. */
export type Docker = (args: string[]) => { rc: number; out: string };

/** Нет программы или вышло время: вывод пуст, причина только в `error`. */
function spawned(r: SpawnSyncReturns<string>): { rc: number; out: string } {
  const why = r.error ? `\n${r.error.message}` : "";
  return { rc: r.status ?? 1, out: `${r.stdout ?? ""}${r.stderr ?? ""}${why}` };
}

/**
 * docker CLI с пределом времени. Предел убивает только сам CLI, контейнер работал бы дальше, поэтому `docker run` пишет id
 * контейнера в файл, и по пределу контейнер с этим id снимается. Имя вызывающего (`--name`) не трогаем. SIGKILL: SIGTERM
 * клиент переслал бы в контейнер, где bash в роли PID 1 его не слушает, и вызов ждал бы конца команды. `command`
 * подменяется в тестах.
 */
export function dockerWithLimit(timeoutMs: number, command = "docker"): Docker {
  const limit = { encoding: "utf8", killSignal: "SIGKILL" } as const;
  return (args) => {
    if (args[0] !== "run")
      return spawned(spawnSync(command, args, { ...limit, timeout: timeoutMs }));
    const tmp = mkdtempSync(join(tmpdir(), "toolkit-docker-"));
    try {
      const cidFile = join(tmp, "cid");
      const argv = ["run", "--cidfile", cidFile, ...args.slice(1)];
      const r = spawnSync(command, argv, { ...limit, timeout: timeoutMs });
      const res = spawned(r);
      if ((r.error as NodeJS.ErrnoException | undefined)?.code !== "ETIMEDOUT") return res;
      // Файла нет, пока контейнер не создан: предел вышел, например, на скачивании образа.
      const id = existsSync(cidFile) ? readFileSync(cidFile, "utf8").trim() : "";
      const rm = id && spawnSync(command, ["rm", "-f", id], { ...limit, timeout: 60_000 });
      const left = !rm
        ? "контейнер не создан"
        : `контейнер ${rm.status === 0 ? "" : `${id} не `}снят`;
      return {
        rc: res.rc,
        out: `${res.out}\nкоманда не уложилась в ${timeoutMs / 1000} с, ${left}`,
      };
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  };
}

export const dockerCli: Docker = dockerWithLimit(180_000);

/** Команда в контейнере `image` с uid хоста; каталог `dir` смонтирован в /data и он же рабочий. */
export function dockerRunner(opts: {
  image: string;
  dir: string;
  uid: string;
  docker?: Docker;
}): Runner {
  const docker = opts.docker ?? dockerCli;
  return (cmd) =>
    docker([
      "run",
      "--rm",
      "--user",
      opts.uid,
      "-v",
      `${opts.dir}:/data`,
      opts.image,
      "bash",
      "-c",
      cmd,
    ]);
}

/** Команда здесь же, в каталоге `dir`. */
export function localRunner(dir: string, timeoutMs = 180_000): Runner {
  return (cmd) =>
    spawned(spawnSync("bash", ["-c", cmd], { cwd: dir, encoding: "utf8", timeout: timeoutMs }));
}

function exec(run: Runner, cmd: string): void {
  const r = run(cmd);
  if (r.rc !== 0) throw new Error(r.out.trim().split("\n").slice(-5).join(" | "));
}

/** Имя файла в команде bash: пробел, скобки и `$` в кавычках, обычные имена как есть. */
function sh(name: string): string {
  return /^[\w./:-]+$/.test(name) ? name : `'${name.replaceAll("'", "'\\''")}'`;
}

export type FinishOptions = {
  background: string;
  /** Итоговый размер, сжатие без обрезки (`>`). По умолчанию 1200x800. */
  size?: string;
  /** Снять EXIF/XMP/C2PA exiftool. По умолчанию да. */
  stripMeta?: boolean;
};

/**
 * PNG → итоговый файл на фоне, сжатие до размера без обрезки, PNG удаляется. JPEG — качество 95 (резкие
 * границы текста схем), формат — по расширению `out`. exiftool снимает метаданные, если не выключен.
 */
function finish(pngName: string, outName: string, o: FinishOptions): string {
  const png = sh(pngName);
  const out = sh(outName);
  const size = o.size ?? "1200x800";
  const quality = /\.png$/i.test(outName) ? "" : " -quality 95";
  const strip = o.stripMeta === false ? "" : ` && exiftool -q -overwrite_original -all= ${out}`;
  return `convert ${png} -background '${o.background}' -flatten -resize '${size}>'${quality} ${out}${strip}${normalize(pngName) === normalize(outName) ? "" : ` && rm -f ${png}`}`;
}

/**
 * bds-content content-rules R5: направление graph/flowchart и direction в subgraph TB/TD/BT → LR.
 * Остальной код схемы не меняется. Копия `mermaid_force_lr` из wiki_visualizer (lib/mermaid_render.sh).
 */
export function forceLR(mermaid: string): string {
  return mermaid
    .split("\n")
    .map((line) =>
      line
        .replace(/^(\s*(?:graph|flowchart))\s+(?:TB|TD|BT)\b/, "$1 LR")
        .replace(/^(\s*direction)\s+(?:TB|TD|BT)\b/, "$1 LR"),
    )
    .join("\n");
}

export type SchemeOptions = FinishOptions & {
  /** Конфиг mmdc (`-c`): тема, шрифт, отступы. */
  config: Record<string, unknown>;
  /** Путь к puppeteer-config.json там, где выполняется команда. */
  puppeteerConfig: string;
  /** Правка кода перед рендером (цвета сайта). По умолчанию код как есть. */
  decorate?: (mermaid: string) => string;
  /** Масштаб mmdc (`-s`). По умолчанию 3. */
  scale?: number;
  /** Ширина холста mmdc (`-w`): шире — плотные схемы не наезжают подписями. По умолчанию естественная. */
  width?: number;
};

/**
 * Схема `mermaid` → `dir/file` (JPEG или PNG по расширению). R5: если PNG выше, чем шире, схема перерисовывается с LR и
 * берётся LR, когда он не выше, чем шире. Временные .mmd, .json и .png удаляются.
 */
export function renderScheme(
  run: Runner,
  dir: string,
  file: string,
  mermaid: string,
  o: SchemeOptions,
): void {
  const decorate = o.decorate ?? ((c: string) => c);
  const mmd = `${file}.mmd`;
  const conf = `${file}.mermaid.json`;
  writeFileSync(join(dir, mmd), `${decorate(mermaid)}\n`);
  writeFileSync(join(dir, conf), JSON.stringify(o.config));
  const png = `${file}.png`;
  const mmdc = (input: string, output: string) =>
    `mmdc -i ${sh(input)} -o ${sh(output)} -b '${o.background}' -p ${sh(o.puppeteerConfig)} -c ${sh(conf)} -s ${o.scale ?? 3}${o.width ? ` -w ${o.width}` : ""}`;
  const lr = forceLR(mermaid);
  let retry = "";
  if (lr !== mermaid) {
    const lrMmd = `${file}.lr.mmd`;
    const lrPng = `${file}.lr.png`;
    writeFileSync(join(dir, lrMmd), `${decorate(lr)}\n`);
    const taller = (p: string) =>
      `[ "$(identify -format '%h' ${sh(p)})" -gt "$(identify -format '%w' ${sh(p)})" ]`;
    retry =
      ` && if ${taller(png)}; then ${mmdc(lrMmd, lrPng)} && if ! ${taller(lrPng)}; then mv ${sh(lrPng)} ${sh(png)}; fi; fi` +
      ` && rm -f ${sh(lrMmd)} ${sh(lrPng)}`;
  }
  exec(run, `${mmdc(mmd, png)}${retry} && rm -f ${sh(mmd)} ${sh(conf)} && ${finish(png, file, o)}`);
}

/** Превью из готового PNG/JPEG модели: тот же размер, фон и чистка метаданных (C2PA модели). */
export function finalizePreview(run: Runner, raw: string, file: string, o: FinishOptions): void {
  exec(run, finish(raw, file, o));
}

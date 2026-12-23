#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC1091,SC2329,SC2034  # note и подмены зовёт agenthost.sh; VAL — как в check.sh
# Тесты проверок хоста агентов без root. Запуск: bash ops/monitoring/agenthost.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/agenthost.sh"

fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}

declare -A SEV VAL HINT
note() {
  SEV[$1]=$2
  VAL[$1]=$3
  HINT[$1]=${4:-}
}
reset() {
  SEV=()
  VAL=()
  HINT=()
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
agenthost_alive() { [ "$1" = 111 ]; }
CRON_ubuntu='# agent-queue выключен
*/7 * * * * /home/ubuntu/bin/agent-queue run'
CRON_pet='3 * * * * true'
agenthost_crontab() {
  local v="CRON_$1"
  printf '%s\n' "${!v:-}"
}
export AGENTHOST_NOW
AGENTHOST_NOW=$(date +%s)

# Всё выключено — ключей нет.
reset
AGENT_RUNS_DIRS='' AGENT_QUEUE_CRON_USERS='' AGENT_TASKS_CHECKOUTS='' agenthost_check
[ "${#SEV[@]}" = 0 ] && ok "пустой конфиг — без ключей" || bad "пустой конфиг" "${!SEV[*]}"

# Запуски: живой, оборванный, свежий и старый .pending.
runs="$tmp/a/runs"
mkdir -p "$runs/r-live" "$runs/r-dead" "$runs/r-new" "$runs/r-old" "$runs/r-done"
echo 111 >"$runs/r-live/.running"
echo 222 >"$runs/r-dead/.running"
touch -d "@$((AGENTHOST_NOW - 600))" "$runs/r-dead/.running"
mkdir -p "$runs/r-starting" "$runs/r-justdied" "$runs/r-empty-old" "$runs/r-zero"
: >"$runs/r-starting/.running"                 # PID ещё не записан
echo 333 >"$runs/r-justdied/.running"          # процесс вышел, cleanup ещё не прошёл
: >"$runs/r-empty-old/.running"
touch -d "@$((AGENTHOST_NOW - 600))" "$runs/r-empty-old/.running"
printf ' 0 \n' >"$runs/r-zero/.running"         # kill -0 0 «жив» всегда
touch -d "@$((AGENTHOST_NOW - 600))" "$runs/r-zero/.running"
touch "$runs/r-new/.pending"
touch -d "@$((AGENTHOST_NOW - 7200))" "$runs/r-old/.pending"
reset
AGENT_RUNS_DIRS="$tmp/a $tmp/nope" agenthost_check
[ "${SEV[agent:orphaned]}" = warn ] && [[ ${VAL[agent:orphaned]} == *"нет каталога runs в: $tmp/nope; оборванных: 3 — r-dead r-empty-old r-zero" ]] && ok "оборванные: мёртвый, пустой и нулевой PID; свежие не считаются; пропавший каталог виден" || bad "оборванный запуск" "${VAL[agent:orphaned]:-}"
[ "${SEV[agent:pending]}" = warn ] && [[ ${VAL[agent:pending]} == *": 1" ]] && ok ".pending старше часа" || bad ".pending" "${VAL[agent:pending]:-}"

rm "$runs/r-dead/.running" "$runs/r-old/.pending" "$runs/r-empty-old/.running" "$runs/r-zero/.running"
reset
AGENT_RUNS_DIRS="$tmp/a" agenthost_check
[ "${SEV[agent:orphaned]}" = ok ] && [ "${SEV[agent:pending]}" = ok ] && ok "чистый каталог — ok" || bad "чистый каталог" "${SEV[agent:orphaned]} ${SEV[agent:pending]}"

reset
AGENT_RUNS_DIRS="$tmp/nope" agenthost_check
[ "${SEV[agent:orphaned]}" = warn ] && [ "${SEV[agent:pending]:-}" = ok ] && ok "каталога нет — warn, agent:pending пишется" || bad "каталога нет" "${SEV[agent:orphaned]:-}"

# Crontab: закомментированная строка не считается.
reset
AGENT_QUEUE_CRON_USERS="ubuntu" agenthost_check
[ "${SEV[agent:queue_cron]}" = ok ] && ok "agent-queue в crontab" || bad "crontab ok" "${VAL[agent:queue_cron]:-}"
reset
AGENT_QUEUE_CRON_USERS="ubuntu pet" agenthost_check
[ "${SEV[agent:queue_cron]}" = warn ] && [[ ${VAL[agent:queue_cron]} == *": pet" ]] && ok "нет agent-queue у пользователя" || bad "crontab warn" "${VAL[agent:queue_cron]:-}"
CRON_ubuntu='# */7 * * * * agent-queue run'
reset
AGENT_QUEUE_CRON_USERS="ubuntu" agenthost_check
[ "${SEV[agent:queue_cron]}" = warn ] && ok "закомментированная строка — warn" || bad "комментарий" "${SEV[agent:queue_cron]:-}"

# Свежесть agent-tasks: обычный клон, worktree, устаревший и без fetch.
mkdir -p "$tmp/fresh/.git" "$tmp/stale/.git" "$tmp/never/.git" "$tmp/main/.git/worktrees/wt" "$tmp/wt"
echo sha | tee "$tmp/fresh/.git/FETCH_HEAD" "$tmp/main/.git/worktrees/wt/FETCH_HEAD" >"$tmp/stale/.git/FETCH_HEAD"
touch -d "@$((AGENTHOST_NOW - 18000))" "$tmp/stale/.git/FETCH_HEAD"
echo "gitdir: $tmp/main/.git/worktrees/wt" >"$tmp/wt/.git"
reset
AGENT_TASKS_CHECKOUTS="$tmp/fresh $tmp/wt" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = ok ] && ok "свежий клон и worktree" || bad "свежесть ok" "${VAL[agent:tasks_fresh]:-}"
reset
AGENT_TASKS_CHECKOUTS="$tmp/fresh $tmp/stale $tmp/never" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = warn ] && [[ ${VAL[agent:tasks_fresh]} == *"stale:300м never:нет" ]] && ok "устаревший и без fetch" || bad "свежесть warn" "${VAL[agent:tasks_fresh]:-}"
# Голый клон очереди: FETCH_HEAD лежит в самом каталоге.
mkdir -p "$tmp/bare.git/objects" "$tmp/barestale.git/objects"
echo "ref: refs/heads/main" | tee "$tmp/bare.git/HEAD" >"$tmp/barestale.git/HEAD"
echo sha | tee "$tmp/bare.git/FETCH_HEAD" >"$tmp/barestale.git/FETCH_HEAD"
touch -d "@$((AGENTHOST_NOW - 18000))" "$tmp/barestale.git/FETCH_HEAD"
reset
AGENT_TASKS_CHECKOUTS="$tmp/bare.git" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = ok ] && ok "голый клон свежий" || bad "голый клон ok" "${VAL[agent:tasks_fresh]:-}"
reset
AGENT_TASKS_CHECKOUTS="$tmp/bare.git $tmp/barestale.git" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = warn ] && [[ ${VAL[agent:tasks_fresh]} == *"barestale.git:300м" ]] && ok "голый клон устарел" || bad "голый клон warn" "${VAL[agent:tasks_fresh]:-}"
reset
AGENT_TASKS_MAX_AGE_MIN=600 AGENT_TASKS_CHECKOUTS="$tmp/stale" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = ok ] && ok "свой порог свежести" || bad "порог" "${VAL[agent:tasks_fresh]:-}"

# Неудачный fetch обновляет время FETCH_HEAD, но обнуляет файл: возраст считается от последнего удачного.
mkdir -p "$tmp/seen"
reset
STATE_DIR="$tmp/seen" AGENT_TASKS_CHECKOUTS="$tmp/stale $tmp/fresh" agenthost_check
: >"$tmp/stale/.git/FETCH_HEAD"
: >"$tmp/fresh/.git/FETCH_HEAD"
reset
STATE_DIR="$tmp/seen" AGENT_TASKS_CHECKOUTS="$tmp/stale $tmp/fresh" agenthost_check
[[ ${SEV[agent:tasks_fresh]} == warn && ${VAL[agent:tasks_fresh]} == *": stale:300м" ]] && ok "неудачный fetch не освежает, один сбой не тревога" || bad "неудачный fetch" "${VAL[agent:tasks_fresh]:-}"

# Отметка прохода очереди: свежая, старая, нет файла.
touch "$tmp/tick-new"
touch -d "@$((AGENTHOST_NOW - 3600))" "$tmp/tick-old"
reset
AGENT_QUEUE_TICK_FILES="$tmp/tick-new" agenthost_check
[ "${SEV[agent:queue_tick]}" = ok ] && ok "очередь проходит" || bad "отметка ok" "${VAL[agent:queue_tick]:-}"
reset
AGENT_QUEUE_TICK_FILES="$tmp/tick-new $tmp/tick-old $tmp/tick-none" agenthost_check
[ "${SEV[agent:queue_tick]}" = warn ] && [[ ${VAL[agent:queue_tick]} == *"tick-old:60м $tmp/tick-none:нет" ]] && ok "старая и пропавшая отметка" || bad "отметка warn" "${VAL[agent:queue_tick]:-}"
reset
AGENT_QUEUE_TICK_MAX_MIN=120 AGENT_QUEUE_TICK_FILES="$tmp/tick-old" agenthost_check
[ "${SEV[agent:queue_tick]}" = ok ] && ok "свой порог отметки" || bad "порог отметки" "${VAL[agent:queue_tick]:-}"

# Версии CLI: команда подменена, ответ сохраняется между тактами.
CLI_OUT=$'codex\t0.174\t0.174.0\tok\ngrok\t2.0.13\t1.0.112\tdrift\nclaude\t-\t2.1.353\tunpinned\ngemini\t-\t-\tunknown\nagy\t1.5.32\t-\tabsent'
CLI_RC=1
agenthost_cli_run() {
  echo run >>"$tmp/cli.calls"
  printf "%s${CLI_NL-\n}" "$CLI_OUT" >"$1"
  return "$CLI_RC"
}
calls() { wc -l <"$tmp/cli.calls" | tr -d ' '; }
export AGENT_CLI_CACHE="$tmp/state/cli.cache" # каталога ещё нет: создаётся проверкой
cli() {
  reset
  AGENT_CLI_CHECK_CMD="x" agenthost_check
}
cli
[ "${SEV[agent:cli]}" = warn ] && [[ ${VAL[agent:cli]} == *": grok:1.0.112≠2.0.13; не узнать: gemini" ]] && ok "расхождение версии — warn" || bad "cli warn" "${VAL[agent:cli]:-}"
[ "$(stat -c %a "$AGENT_CLI_CACHE")" = 600 ] && ok "кэш с правами 600" || bad "права кэша" "$(stat -c %a "$AGENT_CLI_CACHE" 2>&1)"
cli
[ "$(calls)" = 1 ] && [ "${SEV[agent:cli]}" = warn ] && ok "второй такт берёт сохранённый ответ" || bad "кэш" "$(calls) ${SEV[agent:cli]:-}"
CLI_OUT=$'codex\t0.174\t0.174.0\tok\ngrok\t2.0.13\t2.0.13\tok' CLI_RC=0
touch -d "@$((AGENTHOST_NOW - 86400))" "$AGENT_CLI_CACHE"
cli
[ "${SEV[agent:cli]}" = ok ] && [ "$(calls)" = 2 ] && ok "устаревший ответ обновляется, расхождений нет — ok" || bad "cli ok" "${VAL[agent:cli]:-}"
# Часы перевели назад: файл «из будущего» не считается свежим.
touch -d "@$((AGENTHOST_NOW + 86400))" "$AGENT_CLI_CACHE"
cli
[ "$(calls)" = 3 ] && ok "кэш из будущего обновляется" || bad "будущий mtime" "$(calls)"
# Таймаут или обрыв: строка ok успела выйти, код не 0 и не 1 — в кэш не идёт, на следующем такте повтор.
rm -f "$AGENT_CLI_CACHE"
CLI_OUT=$'codex\t0.174\t0.174.0\tok' CLI_RC=124
cli
[ "${SEV[agent:cli]}" = ok ] && [[ ${VAL[agent:cli]} == *"не проверены"*"код 124"* ]] && [ ! -e "$AGENT_CLI_CACHE" ] && ok "частичный ответ при таймауте не кэшируется" || bad "таймаут" "${VAL[agent:cli]:-}"
before=$(calls)
cli
[ "$(calls)" = $((before + 1)) ] && ok "после ошибки проверка повторяется на следующем такте" || bad "повтор" "$(calls)"
# Мусор и пустой ответ: не расхождение, значения из вывода в текст не идут, кэша нет.
CLI_OUT=$'agent-run: нет профиля «versions»\n$(id)\tx\ty\tdrift' CLI_RC=1
cli
[ "${SEV[agent:cli]}" = ok ] && [[ ${VAL[agent:cli]} == *"не проверены"* ]] && [ ! -e "$AGENT_CLI_CACHE" ] && ok "мусор в ответе — не проверено, не кэшируется" || bad "cli мусор" "${SEV[agent:cli]:-} ${VAL[agent:cli]:-}"
CLI_OUT='' CLI_RC=0
cli
[ "${SEV[agent:cli]}" = ok ] && [[ ${VAL[agent:cli]} == *"не проверены"* ]] && ok "пустой ответ — не проверено" || bad "пустой ответ" "${VAL[agent:cli]:-}"
# Последняя строка без перевода строки не теряется.
rm -f "$AGENT_CLI_CACHE"
CLI_OUT=$'codex\t0.174\t0.174.0\tok\ngrok\t2.0.13\t1.0.112\tdrift' CLI_RC=1 CLI_NL=''
cli
[ "${SEV[agent:cli]}" = warn ] && [[ ${VAL[agent:cli]} == *"grok:1.0.112≠2.0.13"* ]] && ok "последняя строка без перевода строки разобрана" || bad "строка без \\n" "${SEV[agent:cli]:-} ${VAL[agent:cli]:-}"
unset CLI_NL
# Больше 20 строк — ответ неполный для разбора: не кэшируется (расхождение в 21-й строке потерялось бы).
rm -f "$AGENT_CLI_CACHE"
CLI_OUT=$(for i in $(seq 1 20); do printf 'a%s\t1\t1\tok\n' "$i"; done; printf 'grok\t2\t1\tdrift\n') CLI_RC=1
cli
[ "${SEV[agent:cli]}" = ok ] && [[ ${VAL[agent:cli]} == *"не проверены"* ]] && [ ! -e "$AGENT_CLI_CACHE" ] && ok "ответ длиннее 20 строк не кэшируется" || bad "21 строка" "${SEV[agent:cli]:-} ${VAL[agent:cli]:-}"
# Объём: ответ больше 4 КБ не принимается, длинное поле в текст проверки не идёт.
CLI_OUT=$(printf 'grok\t2.0.13\t%s\tdrift\n' "$(printf 'x%.0s' $(seq 1 200))"
  for i in $(seq 1 500); do printf 'a%s\t1\t2\tdrift\n' "$i"; done) CLI_RC=1
cli
[ "${SEV[agent:cli]}" = ok ] && [[ ${VAL[agent:cli]} == *"не проверены"* ]] && [ ! -e "$AGENT_CLI_CACHE" ] && ok "ответ больше 4 КБ не кэшируется" || bad "объём" "${VAL[agent:cli]:-}"
CLI_OUT=$(printf 'grok\t2.0.13\t%s\tdrift\ncodex\t1\t2\tdrift\n' "$(printf 'x%.0s' $(seq 1 200))") CLI_RC=1
cli
[ "${SEV[agent:cli]}" = warn ] && [[ ${VAL[agent:cli]} != *xxxxxxxxxx* ]] && ok "строка с длинным полем пропущена" || bad "длинное поле" "${VAL[agent:cli]:-}"
# Сбой копии ответа: head вернул не 0 — ответ считается неполным и не кэшируется, хотя сам он годный.
rm -f "$AGENT_CLI_CACHE"
CLI_OUT=$'codex\t0.174\t0.174.0\tok' CLI_RC=0
head() { command head "$@"; return 1; }
cli
unset -f head
[ "${SEV[agent:cli]}" = ok ] && [[ ${VAL[agent:cli]} == *"не проверены"*"код 74"* ]] && [ ! -e "$AGENT_CLI_CACHE" ] && ok "сбой копии ответа не кэшируется" || bad "сбой копии" "${SEV[agent:cli]:-} ${VAL[agent:cli]:-}"
# Настоящий запуск: зависшая команда, игнорирующая SIGTERM, не держит проверку.
unset -f agenthost_cli_run
. "$HERE/agenthost.sh"
agenthost_alive() { [ "$1" = 111 ]; }
rm -f "$AGENT_CLI_CACHE"
t0=$(date +%s)
reset
AGENT_CLI_CHECK_TIMEOUT=1 AGENT_CLI_CHECK_CMD='trap "" TERM; printf "codex\t0.174\t0.174.0\tok\n"; setsid sleep 40 & sleep 40' agenthost_check
t1=$(date +%s)
[ $((t1 - t0)) -lt 15 ] && [ "${SEV[agent:cli]}" = ok ] && [[ ${VAL[agent:cli]} == *"не проверены"* ]] && ok "зависшая команда добивается, ответ не принят" || bad "зависание" "$((t1 - t0)) с ${VAL[agent:cli]:-}"
# Потомок команды дописывает вывод после её конца: в кэш дописанное не попадает; посторонний файл рядом цел.
rm -f "$AGENT_CLI_CACHE"
touch -d '2 hours ago' "$AGENT_CLI_CACHE.backup"
reset
AGENT_CLI_CHECK_CMD='printf "codex\t1\t1\tok\n"; (sleep 0.5; printf "grok\t1\t2\tdrift\n") &' agenthost_check
sleep 1
[ "$(wc -l <"$AGENT_CLI_CACHE")" = 1 ] && ok "потомок не дописывает в кэш" || bad "дозапись в кэш" "$(cat "$AGENT_CLI_CACHE" 2>&1)"
[ -e "$AGENT_CLI_CACHE.backup" ] && ok "посторонний файл рядом с кэшем не удалён" || bad "уборка" "удалён"
[ -z "$(find "$(dirname "$AGENT_CLI_CACHE")" -name '*.tmp.*')" ] && ok "временных файлов не осталось" || bad "временные файлы" "остались"
# Отметка с знаком шаблона в пути не раскрывается.
reset
(cd "$tmp" && AGENT_QUEUE_TICK_FILES="$tmp/tick-*" agenthost_check && [[ ${VAL[agent:queue_tick]} == *"tick-*:нет"* ]]) && ok "шаблон в пути отметки не раскрывается" || bad "шаблон отметки" "раскрылся"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }

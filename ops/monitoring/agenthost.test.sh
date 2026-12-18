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
touch "$tmp/fresh/.git/FETCH_HEAD" "$tmp/main/.git/worktrees/wt/FETCH_HEAD"
touch -d "@$((AGENTHOST_NOW - 18000))" "$tmp/stale/.git/FETCH_HEAD"
echo "gitdir: $tmp/main/.git/worktrees/wt" >"$tmp/wt/.git"
reset
AGENT_TASKS_CHECKOUTS="$tmp/fresh $tmp/wt" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = ok ] && ok "свежий клон и worktree" || bad "свежесть ok" "${VAL[agent:tasks_fresh]:-}"
reset
AGENT_TASKS_CHECKOUTS="$tmp/fresh $tmp/stale $tmp/never" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = warn ] && [[ ${VAL[agent:tasks_fresh]} == *"stale:300м never:нет" ]] && ok "устаревший и без fetch" || bad "свежесть warn" "${VAL[agent:tasks_fresh]:-}"
reset
AGENT_TASKS_MAX_AGE_MIN=600 AGENT_TASKS_CHECKOUTS="$tmp/stale" agenthost_check
[ "${SEV[agent:tasks_fresh]}" = ok ] && ok "свой порог свежести" || bad "порог" "${VAL[agent:tasks_fresh]:-}"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }

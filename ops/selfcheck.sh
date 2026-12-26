#!/usr/bin/env bash
# Функции проверок вызываются косвенно, через check "$@" — shellcheck этого не видит.
# shellcheck disable=SC2317,SC2329  # SC2317 — имя этой проверки в старых shellcheck (CI на ubuntu)
# Гейт toolkit одной командой. Выход 0 — можно выпускать. Запуск из корня репо: ops/selfcheck.sh
set -euo pipefail

cd "$(dirname "$0")/.."
fail=0

check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    echo "OK   $name"
  else
    echo "FAIL $name"
    fail=1
  fi
}

versions_agree() {
  [ "$(tr -d '[:space:]' <VERSION)" = "$(node -p 'require("./package.json").version')" ]
}

shellcheck_all() {
  # xargs, а не mapfile: на macOS /usr/bin/env bash — это bash 3.2 без mapfile.
  git ls-files -z '*.sh' '.githooks/*' | xargs -0 shellcheck ops/selfcheck.sh
}

check "test:unit" npm run test:unit
check "typecheck" npm run typecheck
check "lint" npm run lint
check "build (dist)" npm run build
check "shellcheck ops/" shellcheck_all
check "ops/lib/tg.test.sh" bash ops/lib/tg.test.sh
check "ops/pin_lag.test.sh" bash ops/pin_lag.test.sh
check "ops/lightsail-wp/lightsail-wp.test.sh" bash ops/lightsail-wp/lightsail-wp.test.sh
check "ops/lightsail-wp/checks.d/wp-backup.test.sh" bash ops/lightsail-wp/checks.d/wp-backup.test.sh
check "ops/lib/llm_ledger.test.sh" bash ops/lib/llm_ledger.test.sh
check "ops/monitoring/summary.test.sh" bash ops/monitoring/summary.test.sh
check "ops/monitoring/openrouter.test.sh" bash ops/monitoring/openrouter.test.sh
check "ops/monitoring/envread.test.sh" bash ops/monitoring/envread.test.sh
check "ops/monitoring/jobs.test.sh" bash ops/monitoring/jobs.test.sh
check "ops/monitoring/runjob.test.sh" bash ops/monitoring/runjob.test.sh
check "ops/monitoring/probes.test.sh" bash ops/monitoring/probes.test.sh
check "ops/monitoring/agenthost.test.sh" bash ops/monitoring/agenthost.test.sh
check "ops/monitoring/statesink.test.sh" bash ops/monitoring/statesink.test.sh
check "ops/monitoring/pressure.test.sh" bash ops/monitoring/pressure.test.sh
check "ops/monitoring/hostload.test.sh" bash ops/monitoring/hostload.test.sh
check "ops/monitoring/alert.test.sh" bash ops/monitoring/alert.test.sh
check "ops/monitoring/checklite.test.sh" bash ops/monitoring/checklite.test.sh
check "ops/diskclean/disk-clean.test.sh" bash ops/diskclean/disk-clean.test.sh
check "VERSION = package.json" versions_agree

exit "$fail"

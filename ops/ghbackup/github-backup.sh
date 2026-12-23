#!/usr/bin/env bash
# Запуск копии от своего пользователя с настройками хоста: одинаково из юнита и руками.
#   sudo /usr/local/bin/github-backup backup | verify [снимок]
set -euo pipefail

if [ "$(id -u)" = 0 ]; then
  exec runuser -u github-backup -- "$0" "$@"
fi
set -a
# shellcheck source=/dev/null  # файл хоста, шаблон — github-backup.env.example
. "${GHBACKUP_ENV_FILE:-/etc/github-backup.env}"
set +a
# Рабочий каталог вызвавшего пользователю копии может быть закрыт, git на этом падает.
cd /
exec node --experimental-strip-types --no-warnings \
  "${GHBACKUP_LIB:-/usr/local/lib/github-backup}/github-backup.ts" "$@"

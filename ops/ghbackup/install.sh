#!/usr/bin/env bash
# Установка ночной копии GitHub. Идемпотентно, от root.
#   sudo ops/ghbackup/install.sh            поставить файлы, спросить токен, если его ещё нет; таймер НЕ включать
#   sudo ops/ghbackup/install.sh --enable   то же и включить таймер
# Откат: README.md, «Удалить».
set -euo pipefail

case "${1:-}" in '' | --enable) ;; *) echo "install.sh: есть только --enable" >&2; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { echo "install.sh: нужен root" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
TOKEN=/etc/github-backup/secrets/token

command -v git >/dev/null || { echo "install.sh: нет git" >&2; exit 1; }
id -u github-backup >/dev/null 2>&1 ||
  useradd --system --user-group --no-create-home --home-dir /var/backups/github --shell /usr/sbin/nologin github-backup
# Тот же PATH, что получит служба: node из nvm или домашнего каталога ей недоступен.
if ! runuser -u github-backup -- env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  sh -c 'cd / && node --experimental-strip-types --eval 0' >/dev/null 2>&1; then
  echo "install.sh: службе не виден Node 22.6 или новее (нужен системный, например /usr/bin/node)" >&2
  exit 1
fi

install -d -m 755 /usr/local/lib/github-backup /var/backups
install -m 644 "$HERE/github-backup.ts" "$HERE/README.md" /usr/local/lib/github-backup/
install -m 755 "$HERE/github-backup.sh" /usr/local/bin/github-backup
install -d -m 700 -o github-backup -g github-backup /var/backups/github
install -d -m 750 -g github-backup /etc/github-backup /etc/github-backup/secrets
[ -e /etc/github-backup.env ] || install -m 644 "$HERE/github-backup.env.example" /etc/github-backup.env

if [ ! -s "$TOKEN" ]; then
  # -s: токен не виден на экране и не попадает в историю команд.
  read -rsp "Вставь токен GitHub и нажми Enter: " value || true
  echo
  [ -n "${value:-}" ] || { echo "install.sh: токен пустой, ничего не включено" >&2; exit 1; }
  install -m 640 -g github-backup /dev/null "$TOKEN"
  printf '%s\n' "$value" >"$TOKEN"
fi

install -m 644 "$HERE/github-backup.service" "$HERE/github-backup.timer" /etc/systemd/system/
systemctl daemon-reload
[ -e /etc/systemd/system/alert@.service ] ||
  echo "ВНИМАНИЕ: нет alert@.service (ops/monitoring) — о сбое копии никто не узнает" >&2
if [ -d /opt/monitoring/checks.d ]; then
  install -m 640 -g monitoring "$HERE/check-github-backup.sh" /opt/monitoring/checks.d/github-backup.sh
else
  echo "ВНИМАНИЕ: нет /opt/monitoring/checks.d — пропущенную ночь никто не заметит" >&2
fi
if [ "${1:-}" = "--enable" ]; then
  systemctl enable --now github-backup.timer
  systemctl list-timers github-backup.timer --no-pager
fi
echo "Готово. Первая копия: sudo systemctl start github-backup; журнал: sudo journalctl -u github-backup -n 60 --no-pager"

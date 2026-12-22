#!/usr/bin/env bash
# Установка очистки диска. Идемпотентно, от root.
#   sudo ops/diskclean/install.sh            поставить скрипт и юниты, таймер НЕ включать, показать, что нашлось
#   sudo ops/diskclean/install.sh --enable   то же и включить еженедельный таймер
# Откат: sudo systemctl disable --now disk-clean.timer, затем удалить /usr/local/sbin/disk-clean
#        и /etc/systemd/system/disk-clean.service, disk-clean.timer, sudo systemctl daemon-reload
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
case "${1:-}" in '' | --enable) ;; *) echo "install.sh: есть только --enable" >&2; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { echo "install.sh: нужен root" >&2; exit 1; }

install -m 755 "$HERE/disk-clean.sh" /usr/local/sbin/disk-clean
install -m 644 "$HERE/disk-clean.service" "$HERE/disk-clean.timer" /etc/systemd/system/
systemctl daemon-reload
[ -e /etc/systemd/system/alert@.service ] ||
  echo "ВНИМАНИЕ: нет alert@.service (ops/monitoring) — о сбое очистки никто не узнает" >&2
if [ "${1:-}" = "--enable" ]; then
  systemctl enable --now disk-clean.timer
  systemctl list-timers disk-clean.timer --no-pager
else
  # Через systemd: те же PATH и разбор файла настроек, что у юнита.
  systemd-run --quiet --wait --pipe --collect -p EnvironmentFile=-/etc/disk-clean.env -p Nice=19 \
    -p IOSchedulingClass=idle /usr/local/sbin/disk-clean
fi

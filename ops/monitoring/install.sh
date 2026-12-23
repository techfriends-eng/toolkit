#!/usr/bin/env bash
# Установка общего мониторинга хоста из этого каталога toolkit. Идемпотентно, запускать от root.
#   sudo ops/monitoring/install.sh               всё: тревоги, проверки каждые 15 минут, runjob
#   sudo ops/monitoring/install.sh --alert-only  только тревога об отказе юнита (OnFailure=alert@%n.service):
#                                                для хоста без Postgres на самом хосте (supan8n — Postgres в Docker)
#   sudo ops/monitoring/install.sh --lite        хост агентов без Postgres (wsa100, gate02; MON-08): тревоги и проверки
#                                                каждые 7 минут, без runjob и job_schedule; в env — MONITORING_NO_DB=1
# Проверки проектов ставятся из их репо: sudo install -m 640 -g monitoring ops/checks.d/<проект>.sh /opt/monitoring/checks.d/
# /etc/monitoring.env (640 root:monitoring) заполняется руками по README.md.
set -euo pipefail

case "${1:-}" in
  '' | --lite | --alert-only) ;;
  *) echo "install.sh: неизвестный аргумент «$1», есть --lite и --alert-only" >&2; exit 2 ;;
esac
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "install.sh: нужен root" >&2; exit 1; }

getent group monitoring >/dev/null || groupadd --system monitoring
install -d -m 755 /opt/monitoring

if [ "${1:-}" = "--alert-only" ]; then
  # Слой 1 без проверок и учёта задач: им нужен Postgres на хосте (sudo -u postgres psql).
  install -m 750 -g monitoring "$HERE/alert.sh" /opt/monitoring/
  install -m 644 "$HERE/README.md" /opt/monitoring/
  install -m 644 "$HERE"/alert@.service /etc/systemd/system/
  systemctl daemon-reload
  cp "$HERE/../../VERSION" /opt/monitoring/VERSION 2>/dev/null || true
  echo "установлено (только тревоги) в /opt/monitoring, версия $(cat /opt/monitoring/VERSION 2>/dev/null || echo ?)"
  [ -r /etc/monitoring.env ] || echo "ВНИМАНИЕ: нет /etc/monitoring.env — см. README.md" >&2
  exit 0
fi
install -d -m 750 -g monitoring /opt/monitoring/checks.d
install -m 750 -g monitoring "$HERE/check.sh" "$HERE/summary.sh" "$HERE/openrouter.sh" "$HERE/envread.sh" "$HERE/jobs.sh" \
  "$HERE/agenthost.sh" "$HERE/statesink.sh" "$HERE/netprobe.sh" "$HERE/ec2idle.sh" "$HERE/tgpoll.sh" "$HERE/feeds.sh" "$HERE/pressure.sh" "$HERE/hostload.sh" \
  "$HERE/alert.sh" /opt/monitoring/
# Запускается через sudo -u от пользователя с профилем AWS, он не в группе monitoring; секретов в файле нет.
install -m 755 "$HERE/hostload-cloudwatch.sh" /opt/monitoring/
if [ "${1:-}" = "--lite" ]; then
  # Без Postgres: нет учёта задач (runjob, job_schedule). Такт 7 минут: остановленный юнит виден быстрее 620 с
  # (приёмка MON-08), и такт не совпадает с 15-минутными тактами auto08.
  [ -r /etc/monitoring.env ] && ! grep -q '^MONITORING_NO_DB=1' /etc/monitoring.env &&
    echo "ВНИМАНИЕ: в /etc/monitoring.env нет MONITORING_NO_DB=1 — check.sh будет искать Postgres" >&2
  install -m 644 "$HERE/README.md" "$HERE/req_mon.md" /opt/monitoring/
  install -m 644 "$HERE"/alert@.service "$HERE"/host-check.service "$HERE"/host-check.timer /etc/systemd/system/
  install -d -m 755 /etc/systemd/system/host-check.timer.d
  # Пустое значение сбрасывает ВЕСЬ список таймеров юнита (man systemd.timer), поэтому сброс идёт первой строкой.
  printf '[Timer]\nOnUnitActiveSec=\nOnBootSec=3min\nOnUnitActiveSec=7min\n' >/etc/systemd/system/host-check.timer.d/lite.conf
  chmod 644 /etc/systemd/system/host-check.timer.d/lite.conf
  systemctl daemon-reload
  systemctl enable --now host-check.timer >/dev/null
  systemctl restart host-check.timer
  cp "$HERE/../../VERSION" /opt/monitoring/VERSION 2>/dev/null || true
  echo "установлено (без Postgres, такт 7 минут) в /opt/monitoring, версия $(cat /opt/monitoring/VERSION 2>/dev/null || echo ?)"
  [ -r /etc/monitoring.env ] || echo "ВНИМАНИЕ: нет /etc/monitoring.env — см. README.md" >&2
  exit 0
fi
# Полный профиль после --lite: такт возвращается к 15 минутам.
was_lite=0
if [ -e /etc/systemd/system/host-check.timer.d/lite.conf ]; then
  was_lite=1
  rm -f /etc/systemd/system/host-check.timer.d/lite.conf
  rmdir /etc/systemd/system/host-check.timer.d 2>/dev/null || true
fi
install -m 755 "$HERE/runjob.sh" /opt/monitoring/
install -m 644 "$HERE/README.md" "$HERE/req_mon.md" "$HERE/job_schedule.sql" /opt/monitoring/
# Колонка job_schedule.fail_threshold (MON-03). Нет Postgres или таблицы — пропуск: jobs.sh работает и без колонки.
# shellcheck source=/dev/null  # env хоста, в репо его нет
MON_DB=$(. /etc/monitoring.env 2>/dev/null; echo "${MONITORING_DB:-stackradar}")
# Файл берётся из /opt/monitoring: клон в домашнем каталоге (0750) пользователю postgres не виден.
if sql_err=$(sudo -u postgres psql -qtAX -v ON_ERROR_STOP=1 -d "$MON_DB" -f /opt/monitoring/job_schedule.sql 2>&1 >/dev/null); then
  if [ "$(sudo -u postgres psql -qtAX -d "$MON_DB" -c "select count(*) from information_schema.columns where table_name = 'job_schedule' and column_name = 'fail_threshold'" 2>/dev/null)" = 1 ]; then
    echo "job_schedule.fail_threshold: есть в $MON_DB"
  else
    echo "job_schedule.fail_threshold: таблицы job_schedule в $MON_DB нет, пропуск (порог по умолчанию)"
  fi
else
  echo "ВНИМАНИЕ: job_schedule.sql не применён в $MON_DB — действует порог по умолчанию: ${sql_err:-нет вывода}" >&2
  echo "  вручную: sudo -u postgres psql -d $MON_DB -f /opt/monitoring/job_schedule.sql" >&2
fi
install -m 644 "$HERE"/alert@.service "$HERE"/host-check.service "$HERE"/host-check.timer /etc/systemd/system/
# Ежедневная сводка убрана в 0.8.0: тишина = норма, в Telegram только смена на warn/crit.
if [ -e /etc/systemd/system/host-summary.timer ]; then
  systemctl disable --now host-summary.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/host-summary.timer /etc/systemd/system/host-summary.service
fi
systemctl daemon-reload
systemctl enable --now host-check.timer >/dev/null
[ "$was_lite" = 0 ] || systemctl restart host-check.timer
# Версия комплекта — для сверки, что на хосте стоит то, что в репо.
cp "$HERE/../../VERSION" /opt/monitoring/VERSION 2>/dev/null || true
echo "установлено в /opt/monitoring, версия $(cat /opt/monitoring/VERSION 2>/dev/null || echo ?)"
[ -r /etc/monitoring.env ] || echo "ВНИМАНИЕ: нет /etc/monitoring.env — см. README.md" >&2

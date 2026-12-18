#!/usr/bin/env bash
# remote_writer_setup.sh — роль для чужих хостов, которые пишут свои проверки в общую базу.
# Запускается ОДИН РАЗ на хосте с базой (auto08), от пользователя с sudo.
#
#   sudo bash /opt/monitoring/remote_writer_setup.sh <tailscale-адрес-хоста> [...]
#
# Что делает:
#   1. Роль monitor_writer: login, только insert в host_checks и job_runs, select на свои строки не нужен.
#   2. Строку в pg_hba для каждого переданного адреса (scram, только база мониторинга).
#   3. Печатает строку MON_DB_URL для /etc/monitoring.env чужого хоста. Пароль печатается один раз:
#      он генерируется здесь и больше нигде не хранится.
#
# Почему роль, а не бот на каждом хосте: токен бота размножать по хостам нельзя, а тревогу за всех
# шлёт auto08 проверкой remote:<хост> (check.sh). Хост, который перестал писать, виден по возрасту
# последней строки — тишина сама по себе ничего не значит.
set -euo pipefail

DB="${MONITORING_DB:-stackradar}"
HBA="${HBA:-/etc/postgresql/16/main/pg_hba.conf}"
[ $# -ge 1 ] || { echo "нужен хотя бы один адрес: sudo bash $0 100.x.y.z [...]" >&2; exit 2; }

PASS="$(openssl rand -hex 24)"

sudo -u postgres psql -d "$DB" -v ON_ERROR_STOP=1 -q -v pass="$PASS" <<SQL
select 'create role monitor_writer' where not exists (select 1 from pg_roles where rolname = 'monitor_writer') \gexec
alter role monitor_writer with login nosuperuser nocreatedb nocreaterole noinherit connection limit 6 password :'pass';
alter role monitor_writer set statement_timeout = '15s';
grant connect on database $DB to monitor_writer;
grant usage on schema public to monitor_writer;
-- Только вставка: чужой хост не должен ни читать историю соседей, ни править свою.
grant insert on host_checks, job_runs to monitor_writer;
grant usage, select on sequence host_checks_id_seq, job_runs_id_seq to monitor_writer;
SQL

for addr in "$@"; do
  if sudo grep -q "^host *$DB *monitor_writer *$addr/32" "$HBA"; then
    echo "pg_hba: строка для $addr уже есть"
    continue
  fi
  sudo cp -p "$HBA" "$HBA.bak-$(date +%F)"
  printf '\n# Мониторинг чужих хостов: только вставка проверок, по Tailscale (%s)\nhost    %s      monitor_writer  %s/32        scram-sha-256\n' \
    "$(date +%F)" "$DB" "$addr" | sudo tee -a "$HBA" >/dev/null
  echo "pg_hba: добавлен $addr"
done
sudo systemctl reload postgresql
sleep 2
echo "ошибок в pg_hba: $(sudo -u postgres psql -Atc 'select count(*) from pg_hba_file_rules where error is not null')"

echo
echo "В /etc/monitoring.env чужого хоста (640 root:monitoring), адрес базы по Tailscale:"
echo "MON_DB_URL=postgresql://monitor_writer:$PASS@100.111.163.15:5432/$DB?sslmode=disable"
echo "MON_HOST=<короткое имя хоста>"
echo
echo "Пароль показан один раз. Потерялся — запустите скрипт снова, он выдаст новый."

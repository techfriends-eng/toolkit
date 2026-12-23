# shellcheck shell=bash
# Проверка мониторинга (ops/monitoring/check.sh, каталог /opt/monitoring/checks.d): ключ github_backup.
# OnFailure у юнита видит только сбой запуска. Копию, которая вообще не началась (таймер выключен, хост лежал),
# видно лишь по возрасту последнего полного снимка.
# shellcheck disable=SC2154  # note и grade определены в check.sh
ghb_manifest=${GHBACKUP_DIR:-/var/backups/github}/latest/manifest.json
if ghb_mtime=$(stat -c %Y "$ghb_manifest" 2>/dev/null); then
  ghb_age=$((($(date +%s) - ghb_mtime) / 3600))
  note github_backup "$(grade "$ghb_age" 30 54)" "полной копии GitHub $ghb_age ч" \
    "sudo journalctl -u github-backup -n 60 --no-pager"
else
  note github_backup crit "полной копии GitHub ещё нет" "sudo systemctl start github-backup"
fi

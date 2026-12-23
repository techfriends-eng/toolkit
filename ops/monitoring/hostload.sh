# shellcheck shell=bash
# Нагрузка хоста по часам для графика «равномерность нагрузки» (запрос владельца 22.12): процессор, ожидание диска,
# память, подкачка → health.host_load в общей базе. Тревог не даёт, ключей в state нет.
# Подключается из check.sh. Своих замеров не делает: читает готовые файлы sysstat (/var/log/sysstat/saДД), которые
# хост и так пишет. Поэтому дешёв, и пропуск такта, простой базы (ночная перезагрузка supan8n) или остановка
# мониторинга дыр не оставляют: каждый такт отдаёт часы за последние сутки заново.
#
# /etc/monitoring.env:
#   HOSTLOAD_OFF=1    выключить
#   HOSTLOAD_REMOTE   хосты без своего check.sh, записи через «;»: <имя>=<команда, запускающая bash -s на хосте>, например
#                     supan8n=sudo -n -u ubuntu ssh -o BatchMode=yes -o ConnectTimeout=5 supan8n bash -s
#                     Сервер AWS, который бывает выключен, — hostload-cloudwatch.sh (строка в его шапке).
#                     Опрашиваются раз в час; недоступный хост — не ошибка (стенд бывает выключен), часы доберутся позже.
#
# Итог — строки TSV: host, начало часа (epoch, UTC), cpu %, максимум cpu %, ожидание диска %, память %, подкачка %,
# число замеров. Нет величины — пусто. Идущий час отдаётся неполным и дополняется следующими тактами.
# Сбор идёт в самом конце check.sh, после тревог; времени на него — не больше полутора минут.
# Доставка: хост с MONITORING_STATE_SINK отдаёт SQL вместе с состоянием следующего такта; на auto08 файл $STATE_DIR/hostload
# читает надзор (bds-overseer health), как и state.

# Часы с момента $1 (epoch). Самодостаточна: на удалённый хост уходит текстом (declare -f), нужны sadf и awk.
hostload_collect() {
  local since=$1 now day f total seen=" "
  local dir=${HOSTLOAD_SA_DIR:-/var/log/sysstat} info=${HOSTLOAD_MEMINFO:-/proc/meminfo}
  command -v sadf >/dev/null 2>&1 || return 3
  now=${HOSTLOAD_NOW:-$(date +%s)}
  total=$(awk '$1 == "MemTotal:" { print $2 }' "$info" 2>/dev/null)
  # Имя файла — день по часам хоста. Старый файл с тем же числом (прошлый месяц) отсечёт граница по времени.
  for day in $(for ((f = since; f < now; f += 43200)); do date -d "@$f" +%d; done) $(date -d "@$now" +%d); do
    case $seen in *" $day "*) continue ;; esac
    seen="$seen$day "
    f=$dir/sa$day
    [ -r "$f" ] || continue
    # Раздел на каждую величину со своей строкой заголовка «# hostname;interval;timestamp;…»: колонки ищутся по
    # имени, их порядок и число зависят от версии sysstat.
    LC_ALL=C timeout -k 2 15 sadf -d -U "$f" -- -u -r -S 2>/dev/null
  done | LC_ALL=C awk -F';' -v since="$since" -v now="$now" -v total="${total:-0}" '
    /^#/ { delete c; for (i = 1; i <= NF; i++) { n = $i; sub(/^# */, "", n); c[n] = i }; next }
    /RESTART/ || NF < 5 || !("timestamp" in c) { next }
    {
      # Отметка стоит в конце интервала; замер относится к часу его середины.
      t = $(c["timestamp"]) - $(c["interval"]) / 2
      if (t < since || t > now) next
      h = t - t % 3600; h = int(h / 3600) * 3600
    }
    ("%idle" in c) {
      if (("CPU" in c) && $(c["CPU"]) != -1) next
      v = 100 - $(c["%idle"]); if (v < 0) v = 0; n1[h]++; cpu[h] += v; io[h] += $(c["%iowait"])
      if (n1[h] == 1 || v > top[h]) top[h] = v
      next
    }
    ("kbavail" in c) { if (total > 0) { nm[h]++; mem[h] += 100 - 100 * $(c["kbavail"]) / total }; next }
    ("%swpused" in c) { ns[h]++; swp[h] += $(c["%swpused"]) }
    END {
      for (h in n1)
        printf "%d\t%.1f\t%.1f\t%.1f\t%s\t%s\t%d\n", h, cpu[h] / n1[h], top[h], io[h] / n1[h],
          (nm[h] ? sprintf("%.1f", mem[h] / nm[h]) : ""), (ns[h] ? sprintf("%.1f", swp[h] / ns[h]) : ""), n1[h]
    }' | sort -n
}

# Только строки ожидаемого вида, с именем хоста первой колонкой: ответ удалённого хоста идёт в SQL.
hostload_rows() { # имя хоста; строки collect на stdin
  local line num='[0-9]{1,3}(\.[0-9])?'
  [[ $1 =~ ^[A-Za-z0-9_.-]+$ ]] || return 2
  while IFS= read -r line; do
    [[ $line =~ ^[0-9]{10}$'\t'$num$'\t'$num$'\t'($num)?$'\t'($num)?$'\t'($num)?$'\t'[0-9]{1,5}$ ]] && printf '%s\t%s\n' "$1" "$line"
  done
  return 0
}

# Собрать всё в $STATE_DIR/hostload. Удалённые хосты — раз в час, их последний ответ лежит в hostload.d/<имя>.
hostload_check() {
  local now since entry name cmd dir out t0=$SECONDS
  local -a entries
  if [ -n "${HOSTLOAD_OFF:-}" ]; then
    rm -f "$STATE_DIR/hostload" # иначе старые часы уходили бы в базу каждый такт
    return 0
  fi
  now=${HOSTLOAD_NOW:-$(date +%s)}
  since=$(((now / 3600 - 24) * 3600))
  dir=$STATE_DIR/hostload.d
  mkdir -p "$dir" || return 0
  : >"$STATE_DIR/hostload.new" || return 0
  hostload_collect "$since" | hostload_rows "${MONITORING_HOST:-$NAME}" >>"$STATE_DIR/hostload.new"
  if [ ! -s "$STATE_DIR/hostload.new" ] && [ "$(cat "$dir/.empty" 2>/dev/null)" != "$((now / 3600))" ]; then
    echo "$((now / 3600))" >"$dir/.empty" # не чаще раза в час
    logger -t monitoring "hostload: замеров sysstat за сутки нет (пакет sysstat, /var/log/sysstat)" 2>/dev/null
  fi

  IFS=';' read -r -a entries <<<"${HOSTLOAD_REMOTE:-}"
  for entry in ${entries[@]+"${entries[@]}"}; do
    entry=${entry#"${entry%%[![:space:]]*}"}
    [ -n "$entry" ] || continue
    name=${entry%%=*}
    cmd=${entry#*=}
    if ! [[ $entry == *=* && $name =~ ^[A-Za-z0-9_-]+$ && -n $cmd ]]; then
      logger -t monitoring "hostload: запись HOSTLOAD_REMOTE не разобрана" 2>/dev/null
      continue
    fi
    # Отметка — попытка, а не успех: выключенный стенд не должен добавлять ожидание к каждому такту.
    # Общий предел: после минуты сбора новых хостов в этом такте не опрашиваем.
    if [ "$(cat "$dir/$name.hour" 2>/dev/null)" != "$((now / 3600))" ] && [ $((SECONDS - t0)) -lt 60 ]; then
      echo "$((now / 3600))" >"$dir/$name.hour"
      { declare -f hostload_collect; echo "hostload_collect $since"; } | timeout -k 5 25 bash -c "$cmd" 2>/dev/null >"$STATE_DIR/hostload.remote"
      # Через файл: фоновый потомок команды держал бы канал открытым и после её выхода.
      out=$(hostload_rows "$name" <"$STATE_DIR/hostload.remote")
      rm -f "$STATE_DIR/hostload.remote"
      if [ -n "$out" ]; then printf '%s\n' "$out" >"$dir/$name"; else rm -f "$dir/$name"; fi
    fi
    [ ! -s "$dir/$name" ] || cat "$dir/$name" >>"$STATE_DIR/hostload.new"
  done
  # Повтор пары (хост, час) уронил бы весь upsert: остаётся первая строка, свой хост идёт раньше удалённых.
  # Замена целиком: надзор на auto08 читает файл в любой момент. Права — как у state.
  awk -F'\t' '!seen[$1, $2]++' "$STATE_DIR/hostload.new" >"$STATE_DIR/hostload.uniq" &&
    mv -f "$STATE_DIR/hostload.uniq" "$STATE_DIR/hostload"
  rm -f "$STATE_DIR/hostload.new"
}

# SQL для MONITORING_STATE_SINK. Час с меньшим числом замеров полный не затирает (файл sysstat обрезан или удалён).
hostload_sql() { # файл hostload
  local rows
  [ -s "$1" ] || return 1
  rows=$(awk -F'\t' '
    function v(x) { return x == "" ? "null" : x }
    { printf "%s(\047%s\047, to_timestamp(%s), %s, %s, %s, %s, %s, %s)", (NR > 1 ? ",\n" : ""), $1, $2, $3, $4, v($5), v($6), v($7), $8 }' "$1")
  cat <<SQL
insert into health.host_load as t (host, hour, cpu, cpu_max, iowait, mem, swap, samples)
select host, hour, cpu, cpu_max, iowait::real, mem::real, swap::real, samples from (values
$rows
) v (host, hour, cpu, cpu_max, iowait, mem, swap, samples)
on conflict (host, hour) do update set cpu = excluded.cpu, cpu_max = excluded.cpu_max, iowait = excluded.iowait,
  mem = excluded.mem, swap = excluded.swap, samples = excluded.samples
  where excluded.samples >= t.samples;
SQL
}

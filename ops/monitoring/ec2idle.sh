# shellcheck shell=bash
# Сторож забытого инстанса EC2 (план мониторинга 12.12, MON-09, замечание F-19): стенд progon включают на прогон
# и выключают сторожем простоя; если сторож не сработал, хост молча стоит включённым. Только сигнал:
# инстанс проверка НЕ останавливает и не включает (describe-instances хост не будит).
# Подключается из check.sh; нужны note и aws cli. Ключ ec2:<имя>.
#
# /etc/monitoring.env (пусто — проверка выключена):
#   EC2_IDLE_WATCH   записи через пробел: <имя>=<instance-id>@<регион>, например progon=i-0abc…@eu-north-1
#   EC2_IDLE_MAX_MIN сколько минут инстанс может быть включён без занятости (120)
#   EC2_IDLE_AWS_CREDENTIALS_FILE  файл ключа IAM только с ec2:DescribeInstances (600 root); пусто — окружение/роль хоста
#   EC2_IDLE_BUSY_CMD_<ИМЯ>  необязательная команда «занят ли хост» (код 0 — занят: идёт прогон или открыт ssh).
#                    Вызывается, только когда инстанс включён дольше порога. Не задана — warn по одному времени.
#   EC2_IDLE_HARD_MAX_MIN  потолок непрерывной работы в минутах: включён дольше — warn, даже если команда занятости
#                    отвечает «занят» (сломанная проверка аренды или ssh держат хост включённым молча).
#                    Пусто или 0 — потолка нет.
#   EC2_IDLE_GRACE_MIN  сколько минут после последнего ответа «занят» хост ещё считается занятым (45). Прогоны идут
#                    с паузами, ssh открывается и закрывается: без отсрочки ключ мигал ok/warn каждый такт
#                    (22.12 — семь warn за утро при работающем стенде). 0 — без отсрочки.
#                    Отметка последней занятости — $STATE_DIR/ec2idle/<имя>.busy; CHECK_DRY её не пишет.
#                    Потолок EC2_IDLE_HARD_MAX_MIN действует и в отсрочке.

# «<состояние> <LaunchTime>» инстанса. Отдельной функцией — чтобы тест подменил её.
ec2idle_describe() {
  # Переменная передаётся, только когда файл задан: пустое значение сломало бы обычный поиск ~/.aws/credentials.
  env ${EC2_IDLE_AWS_CREDENTIALS_FILE:+"AWS_SHARED_CREDENTIALS_FILE=$EC2_IDLE_AWS_CREDENTIALS_FILE"} \
    timeout 20 aws ec2 describe-instances --region "$2" --instance-ids "$1" \
    --query 'Reservations[0].Instances[0].[State.Name,LaunchTime]' --output text 2>/dev/null
}

# Занят ли хост. Отдельной функцией — чтобы тест подменил её.
ec2idle_busy() { timeout 30 bash -c "$1" >/dev/null 2>&1; }

# Минут с последнего ответа «занят» по отметке; отметки нет — пусто.
ec2idle_last_busy_min() {
  local t
  t=$(stat -c %Y "$1" 2>/dev/null) || return 0
  echo $(((${EC2IDLE_NOW:-$(date +%s)} - t) / 60))
}

ec2idle_check() {
  local entry name id region out state launched up max hard var cmd grace dir stamp ago
  local -a entries
  grace=${EC2_IDLE_GRACE_MIN:-45}
  [[ $grace =~ ^[0-9]+$ ]] || grace=45
  dir=${EC2_IDLE_STATE_DIR:-${STATE_DIR:-/var/lib/monitoring}/ec2idle}
  max=${EC2_IDLE_MAX_MIN:-120}
  [[ $max =~ ^[0-9]+$ ]] || max=120
  hard=${EC2_IDLE_HARD_MAX_MIN:-0}
  [[ $hard =~ ^[0-9]+$ ]] || hard=0
  IFS=$' \t\n' read -r -d '' -a entries <<<"${EC2_IDLE_WATCH:-}" || true
  for entry in "${entries[@]}"; do
    if ! [[ $entry =~ ^([A-Za-z0-9_.-]+)=([A-Za-z0-9-]+)@([a-z0-9-]+)$ ]]; then
      name=${entry%%=*}
      [[ $entry == *=* && $name =~ ^[A-Za-z0-9_.-]+$ ]] || name="?"
      note "ec2:$name" warn "запись EC2_IDLE_WATCH не разобрана" "проверить EC2_IDLE_WATCH в /etc/monitoring.env"
      continue
    fi
    name=${BASH_REMATCH[1]}
    id=${BASH_REMATCH[2]}
    region=${BASH_REMATCH[3]}
    stamp="$dir/$name.busy" # суффикс: имя «.» или «..» не становится самим каталогом
    state=""
    launched=""
    out=$(ec2idle_describe "$id" "$region") || out=""
    read -r state launched <<<"$out"
    if [ -z "${state:-}" ] || [ "$state" = None ]; then
      note "ec2:$name" warn "AWS не ответил на describe-instances" "aws ec2 describe-instances --region $region --instance-ids $id"
      continue
    fi
    if [ "$state" != running ]; then
      # Выключен — отметка занятости прошлого включения больше не действует.
      [ -n "${CHECK_DRY:-}" ] || rm -f "$stamp" 2>/dev/null
      note "ec2:$name" ok "$state"
      continue
    fi
    # Пустая дата у date -d — это полночь текущих суток с кодом 0, поэтому пустота проверяется отдельно.
    up=""
    [ -z "${launched:-}" ] || up=$(date -d "$launched" +%s 2>/dev/null) || up=""
    if [ -z "$up" ]; then
      note "ec2:$name" warn "включён, время запуска не разобрано" "aws ec2 describe-instances --region $region --instance-ids $id"
      continue
    fi
    up=$(((${EC2IDLE_NOW:-$(date +%s)} - up) / 60))
    if [ "$up" -lt "$max" ]; then
      note "ec2:$name" ok "включён $up мин"
      continue
    fi
    var=${name^^}
    var=EC2_IDLE_BUSY_CMD_${var//[^A-Z0-9]/_}
    cmd=${!var:-}
    if [ -n "$cmd" ] && ec2idle_busy "$cmd"; then
      if [ -z "${CHECK_DRY:-}" ] && mkdir -p "$dir" 2>/dev/null; then
        # Время отметки — «сейчас» проверки (в тестах EC2IDLE_NOW), а не часы файловой системы.
        touch -d "@${EC2IDLE_NOW:-$(date +%s)}" "$stamp" 2>/dev/null || true
      fi
      if [ "$hard" -gt 0 ] && [ "$up" -ge "$hard" ]; then
        note "ec2:$name" warn "включён $up мин подряд (потолок $hard), числится занятым" "проверить, что прогон живой, а сторож простоя и аренда работают; выключить вручную, если хост не нужен"
      else
        note "ec2:$name" ok "включён $up мин, занят"
      fi
    elif [ -n "$cmd" ] && ago=$(ec2idle_last_busy_min "$stamp") && [ -n "$ago" ] && [ "$ago" -ge 0 ] && [ "$ago" -lt "$grace" ]; then
      if [ "$hard" -gt 0 ] && [ "$up" -ge "$hard" ]; then
        note "ec2:$name" warn "включён $up мин подряд (потолок $hard), был занят $ago мин назад" "проверить, что прогон живой, а сторож простоя и аренда работают; выключить вручную, если хост не нужен"
      else
        note "ec2:$name" ok "включён $up мин, был занят $ago мин назад"
      fi
    elif [ -n "$cmd" ]; then
      note "ec2:$name" warn "включён $up мин без прогона и ssh — сторож простоя не сработал" "проверить хост и выключить вручную, если он не нужен"
    else
      note "ec2:$name" warn "включён $up мин (порог $max)" "проверить хост и выключить вручную, если он не нужен"
    fi
  done
}

#!/usr/bin/env bash
# shellcheck disable=SC1090,SC1091,SC2016,SC2154  # настройки сети и /etc/os-release подключаются на ходу
# Единый скрипт серверов WordPress на AWS Lightsail. Основа: lightsail-oregon-wp-deploy.sh v2.0 (Gemini),
# выровнен по работающему серверу Pet (25.12.2026). Всё, чем сети различаются, лежит в networks/<сеть>.conf.
#
#   lightsail-wp.sh <файл настроек> <режим>
#
# На Mac владельца:
#   provision       создать сервер, постоянный IP, порты, вход ssh (платно)
# На сервере:
#   bootstrap-host  swap, UFW, rclone, Docker (sudo)
#   deploy-stack    .env, init.sql, docker-compose.yml, sites.conf, запуск контейнеров
#   setup-sites     WordPress, тема, плагины, рубрики, страницы, пароль приложения
#   update-author   имя автора вместо логина администратора
#   write-lock      versions.lock
#   install-backup  ночная копия в rclone и cron 03:00 UTC
#   backup-now      копия сейчас
#   all             bootstrap-host, deploy-stack, setup-sites, update-author, write-lock
# Где угодно, ничего не меняет:
#   render <папка>  только собрать docker-compose.yml и sites.conf
#   check           ответы сайтов снаружи
set -euo pipefail
export AWS_PAGER=""

die() { echo "СТОП: $*" >&2; exit 1; }
CONF="${1:-}"; MODE="${2:-}"
if [ ! -f "$CONF" ] || [ -z "$MODE" ]; then die "запуск: $0 <networks/сеть.conf> <режим>"; fi
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"

# --- Общее для всех серверов. Меняется здесь, один раз для всех сетей. ---
AWS_ACCOUNT=853783831321
AWS_REGION=us-west-2
AWS_AZ=us-west-2a
BUNDLE_ID=small_3_0          # 2 ГБ, 2 vCPU, как у Pet
BUNDLE_PRICE=12.0
BLUEPRINT_ID=ubuntu_24_04
MARIADB_IMAGE=mariadb:11.4
REDIS_IMAGE=redis:7-alpine
NGINX_IMAGE=nginx:alpine
WP_FPM_IMAGE=wordpress:php8.2-fpm-alpine
WP_CLI_IMAGE=wordpress:cli-php8.2
THEME=generatepress; THEME_VER=3.6.1
REDIS_PLUGIN_VER=3.0.2; RANKMATH_VER=1.0.283; PRETTYLINKS_VER=4.0.18
RCLONE_CONF=/home/ubuntu/.config/rclone/rclone.conf
RCLONE_REMOTE=gdrive
RETENTION_DAYS=14
BLOG_PUBLIC="${BLOG_PUBLIC:-0}"   # 0: закрыто от поиска

# shellcheck source=/dev/null
. "$CONF"

# Общая папка копий у двух сетей кончилась бы удалением чужих архивов.
[ "${RCLONE_DIR##*/}" = "${BASE_DIR##*/}" ] || die "RCLONE_DIR должна кончаться на ${BASE_DIR##*/}"

CREDS_FILE="$BASE_DIR/wp-credentials.txt"
TOKENS_FILE="$BASE_DIR/wp-api-tokens.txt"
BACKUP_SCRIPT="$BASE_DIR/05-backup-to-cloud.sh"
DB_CONTAINER="${NETWORK}_mariadb"
NET="${NETWORK}_net"

# --- Сайты: всё выводится из ключа, как у Pet: wp_us_dogs, user_us_dogs, DB_PASS_US_DOGS. ---
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
opt() { local v="$1_$2"; printf '%s' "${!v:-}"; }
split_site() { IFS='|' read -r KEY DOMAIN TITLE LOCALE <<< "$1"; WP="wp_$KEY"; PASS_VAR="DB_PASS_$(upper "$KEY")"; }

# Сайт до открытия: ключ в CLOSED_SITES. Наружу 401, общий вход в wp-credentials.txt, REST открыт (свой вход).
is_closed() { [[ " ${CLOSED_SITES:-} " == *" $1 "* ]]; }

# Имя ключа уходит в SQL и имена контейнеров, домен в nginx: лишних символов быть не должно.
for s in "${SITES[@]}"; do
  split_site "$s"
  [[ "$KEY" =~ ^[a-z][a-z0-9_]*$ ]] || die "ключ сайта '$KEY': только a-z, 0-9 и _"
  [[ -z "$DOMAIN" || "$DOMAIN" =~ ^[a-z0-9.-]+$ ]] || die "домен '$DOMAIN' записан неверно"
done

docker_cmd() { if docker info >/dev/null 2>&1; then docker "$@"; else sudo -E docker "$@"; fi; }

on_server() {
  local d
  [ "$(uname -s)" = Linux ] || die "этот режим запускают на сервере, не на Mac"
  for d in /opt/*-network; do
    [ ! -e "$d" ] || [ "$d" = "$BASE_DIR" ] || die "это сервер другой сети ($d), настройки $NETWORK здесь не запускаю"
  done
}

# Из .env нужны только пароли баз. Файл читается построчно и не выполняется.
load_env() {
  local line v
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^DB_(ROOT_PASSWORD|PASS_[A-Z0-9_]+)= ]] || continue
    v="${line#*=}"; v="${v%$'\r'}"
    case "$v" in \"*\"|\'*\') v="${v:1:${#v}-2}" ;; esac
    printf -v "${line%%=*}" '%s' "$v"
  done < "$BASE_DIR/.env"
}

# ---------------------------------------------------------------- Mac
provision() {
  local got pub="" where user_data have found state att ip ports p created=0
  ls_aws() { aws lightsail --region "$AWS_REGION" "$@"; }
  export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

  echo "1. Вход AWS и цена тарифа"
  command -v aws >/dev/null || die "команда aws не найдена"
  got="$(aws sts get-caller-identity --query Account --output text)" || die "вход AWS не работает"
  [ "$got" = "$AWS_ACCOUNT" ] || die "вход в другой аккаунт AWS"
  got="$(ls_aws get-bundles --query "bundles[?bundleId=='$BUNDLE_ID' && isActive && price==\`$BUNDLE_PRICE\`].bundleId" --output text)"
  [ "$got" = "$BUNDLE_ID" ] || die "тариф $BUNDLE_ID больше не стоит $BUNDLE_PRICE \$ в месяц, ничего не создано"

  echo "2. Ключи SSH"
  if [ -n "${AGENT_PUB_FROM:-}" ]; then
    where="${AGENT_PUB_FROM#*:}"
    pub="$(ssh -n -o BatchMode=yes -o ConnectTimeout=15 "${AGENT_PUB_FROM%%:*}" "cat $where")" || die "не прочитан открытый ключ $AGENT_PUB_FROM"
    [[ "$pub" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]+)?$ ]] || die "$AGENT_PUB_FROM не похож на открытый ключ"
  fi
  mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
  have="$(ls_aws get-key-pairs --query "keyPairs[?name=='$KEY_PAIR_NAME'].name" --output text)"
  if [ ! -f "$SSH_KEY_PATH" ]; then
    [ -z "$have" ] || die "ключ $KEY_PAIR_NAME есть в AWS, а файла $SSH_KEY_PATH здесь нет: новый ключ к серверу не подойдёт"
    ssh-keygen -q -t ed25519 -N "" -C "$INSTANCE_NAME" -f "$SSH_KEY_PATH"
  fi
  [ -n "$have" ] || ls_aws import-key-pair --key-pair-name "$KEY_PAIR_NAME" \
    --public-key-base64 "$(ssh-keygen -y -f "$SSH_KEY_PATH")" >/dev/null

  echo "3. Сервер $INSTANCE_NAME"
  found="$(ls_aws get-instances --query "instances[?name=='$INSTANCE_NAME'].bundleId" --output text)"
  if [ -n "$found" ]; then
    [ "$found" = "$BUNDLE_ID" ] || die "сервер $INSTANCE_NAME уже есть, но с тарифом $found"
    echo "   уже есть, второй не создаю"
  else
    user_data="#!/bin/bash
echo '$pub' >> /home/ubuntu/.ssh/authorized_keys"
    ls_aws create-instances --instance-names "$INSTANCE_NAME" --availability-zone "$AWS_AZ" \
      --blueprint-id "$BLUEPRINT_ID" --bundle-id "$BUNDLE_ID" --key-pair-name "$KEY_PAIR_NAME" \
      --user-data "$user_data" >/dev/null
    created=1
  fi
  state=""
  for _ in $(seq 1 60); do
    state="$(ls_aws get-instance-state --instance-name "$INSTANCE_NAME" --query state.name --output text)"
    [ "$state" = running ] && break
    sleep 5
  done
  [ "$state" = running ] || die "сервер не запустился за 5 минут, повторите ту же команду с APPLY=1"

  echo "4. Постоянный IP и порты"
  # У сервера, который уже был, порты и IP только сверяются: ошибка в настройках не должна задеть работающую сеть.
  may_change() {
    [ "$created" = 1 ] || [ "${APPLY:-0}" = 1 ] || die "сервер $INSTANCE_NAME уже был, $1. Ничего не изменено. Согласны исправить: запустите с APPLY=1"
  }
  have="$(ls_aws get-static-ips --query "staticIps[?name=='$STATIC_IP_NAME'].name" --output text)"
  [ -n "$have" ] || { may_change "а IP $STATIC_IP_NAME нет"; ls_aws allocate-static-ip --static-ip-name "$STATIC_IP_NAME" >/dev/null; }
  att="$(ls_aws get-static-ip --static-ip-name "$STATIC_IP_NAME" --query staticIp.attachedTo --output text)"
  case "$att" in
    "$INSTANCE_NAME") ;;
    None|"") may_change "а IP $STATIC_IP_NAME к нему не привязан"
      ls_aws attach-static-ip --static-ip-name "$STATIC_IP_NAME" --instance-name "$INSTANCE_NAME" >/dev/null ;;
    *) die "IP $STATIC_IP_NAME занят другим сервером ($att)" ;;
  esac
  ip="$(ls_aws get-static-ip --static-ip-name "$STATIC_IP_NAME" --query staticIp.ipAddress --output text)"
  have="$(ls_aws get-instance-port-states --instance-name "$INSTANCE_NAME" \
    --query "portStates[?state=='open'].[fromPort,toPort,protocol,join(',',cidrs)]" --output text | tr -s '\t ' ' ' | sort -n | tr '\n' ';')"
  if [ "$have" != "22 22 tcp 0.0.0.0/0;80 80 tcp 0.0.0.0/0;443 443 tcp 0.0.0.0/0;" ]; then
    may_change "а порты другие: $have нужно 22, 80, 443 для всех адресов"
    ports=()
    for p in 22 80 443; do ports+=("fromPort=$p,toPort=$p,protocol=tcp"); done
    ls_aws put-instance-public-ports --instance-name "$INSTANCE_NAME" --port-infos "${ports[@]}" >/dev/null
  fi

  if ! grep -qE "^Host $SSH_ALIAS\$" "$HOME/.ssh/config" 2>/dev/null; then
    printf '\nHost %s\n    HostName %s\n    User ubuntu\n    IdentityFile %s\n    StrictHostKeyChecking accept-new\n' \
      "$SSH_ALIAS" "$ip" "$SSH_KEY_PATH" >> "$HOME/.ssh/config"
    chmod 600 "$HOME/.ssh/config"
  fi
  printf '\nГОТОВО\nСервер: %s\nIP: %s\nКлюч: %s\nВход с Mac: ssh %s\n' "$INSTANCE_NAME" "$ip" "$KEY_PAIR_NAME" "$SSH_ALIAS"
}

# ---------------------------------------------------------------- сервер
secret_files() {
  local f
  for f in "$BASE_DIR/.env" "$CREDS_FILE" "$TOKENS_FILE"; do [ -e "$f" ] || (umask 077; : > "$f"); done
}

bootstrap_host() {
  [ "$(id -u)" -eq 0 ] || die "нужен sudo"
  export DEBIAN_FRONTEND=noninteractive
  if ! grep -qx /swapfile <<< "$(swapon --show=NAME --noheadings)"; then
    fallocate -l 2G /swapfile; chmod 600 /swapfile; mkswap /swapfile; swapon /swapfile
  fi
  grep -q "^/swapfile" /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg lsb-release unzip htop ufw rclone jq openssl python3-pil libimage-exiftool-perl
  # Уже стоящий Docker не обновляется: обновление перезапустило бы контейнеры работающих сайтов.
  if ! docker compose version >/dev/null 2>&1; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
  fi
  usermod -aG docker ubuntu

  install -d -o ubuntu -g ubuntu -m 755 "$BASE_DIR" "$BASE_DIR"/{db-init,nginx,nginx/conf.d,backups,generated}
  install -d -o root -g root -m 700 "$BASE_DIR/certs"
  secret_files; chown ubuntu:ubuntu "$BASE_DIR/.env" "$CREDS_FILE" "$TOKENS_FILE"

  ufw default deny incoming
  ufw default allow outgoing
  for p in 22 80 443; do ufw allow "$p/tcp"; done
  ufw --force enable
  echo "BOOTSTRAP_OK"
}

LOGGING='    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"'

render_compose() {
  local i=0 s
  cat <<YML
services:
  db:
    image: $MARIADB_IMAGE
    container_name: $DB_CONTAINER
    restart: unless-stopped
$LOGGING
    environment:
      MARIADB_ROOT_PASSWORD: \${DB_ROOT_PASSWORD}
    volumes:
      - db_data:/var/lib/mysql
      - ./db-init/init.sql:/docker-entrypoint-initdb.d/init.sql:ro
    networks:
      - $NET

  redis:
    image: $REDIS_IMAGE
    container_name: ${NETWORK}_redis
    restart: unless-stopped
$LOGGING
    command: redis-server --maxmemory 256mb --maxmemory-policy allkeys-lru
    networks:
      - $NET
YML
  for s in "${SITES[@]}"; do
    split_site "$s"
    cat <<YML

  $WP:
    image: $WP_FPM_IMAGE
    container_name: $WP
    restart: unless-stopped
$LOGGING
    depends_on:
      - db
      - redis
    environment:
      WORDPRESS_DB_HOST: db:3306
      WORDPRESS_DB_NAME: $WP
      WORDPRESS_DB_USER: user_$KEY
      WORDPRESS_DB_PASSWORD: \${$PASS_VAR}
      PET_GA4_ID: \${PET_GA4_ID_$(upper "$WP"):-}
      WORDPRESS_CONFIG_EXTRA: |
        define('WP_REDIS_HOST', 'redis');
        define('WP_REDIS_DATABASE', $i);
        define('WP_MEMORY_LIMIT', '256M');
    volumes:
      - ${WP}_data:/var/www/html
    networks:
      - $NET
YML
    i=$((i + 1))
  done
  cat <<YML

  nginx:
    image: $NGINX_IMAGE
    container_name: ${NETWORK}_nginx
    restart: unless-stopped
$LOGGING
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./nginx/conf.d:/etc/nginx/conf.d:ro
      - ./certs:/etc/nginx/certs:ro
YML
  for s in ${NGINX_VOLUMES[@]+"${NGINX_VOLUMES[@]}"}; do echo "      - $s"; done
  for s in "${SITES[@]}"; do split_site "$s"; echo "      - ${WP}_data:/var/www/$KEY:ro"; done
  echo "    depends_on:"
  for s in "${SITES[@]}"; do split_site "$s"; echo "      - $WP"; done
  printf '    networks:\n      - %s\n\nvolumes:\n  db_data:\n' "$NET"
  for s in "${SITES[@]}"; do split_site "$s"; echo "  ${WP}_data:"; done
  printf '\nnetworks:\n  %s:\n    driver: bridge\n' "$NET"
}

render_nginx() {
  local s port first=" default_server" extra
  [ -z "${NGINX_HEAD:-}" ] || printf '%s\n\n' "$NGINX_HEAD"
  # Пароль снят только с простого пути REST. Точка или % в пути (/wp-json/../, %2e%2e) привели бы к самому сайту.
  # shellcheck disable=SC2016
  [ -z "${CLOSED_SITES:-}" ] || printf 'map $request_uri $site_closed {\n    default "Closed";\n    "~^/wp-json/[A-Za-z0-9_/-]*(\\?|$)" off;\n}\n\n'
  for s in "${SITES[@]}"; do
    split_site "$s"
    [ -n "$DOMAIN" ] || continue
    extra="$(opt NGINX_SITE "$KEY")"
    # shellcheck disable=SC2016
    if is_closed "$KEY"; then
      extra="${extra:+$extra
}    auth_basic \$site_closed;
    auth_basic_user_file /etc/nginx/conf.d/htpasswd;"
    fi
    for port in 80 443; do
      echo "server {"
      if [ "$port" = 443 ]; then echo "    listen 443 ssl$first;"; echo "    http2 on;"; else echo "    listen 80;"; fi
      echo "    server_name $DOMAIN www.$DOMAIN;"
      if [ "$port" = 443 ]; then
        printf '\n    ssl_certificate     /etc/nginx/certs/%s.pem;\n    ssl_certificate_key /etc/nginx/certs/%s.key;\n    ssl_protocols TLSv1.2 TLSv1.3;\n' "$DOMAIN" "$DOMAIN"
        first=""
      fi
      cat <<NGX

    root /var/www/$KEY;
    index index.php index.html;
    client_max_body_size 64M;
${extra:+
$extra
}
    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~ \.php\$ {
        include fastcgi_params;
        fastcgi_pass $WP:9000;
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME /var/www/html\$fastcgi_script_name;
    }

    location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|webp|woff2)\$ {
        expires 30d;
        access_log off;
    }

    location ~ /\.ht {
        deny all;
    }
}

NGX
    done
  done
}

# Пароли создаются один раз. Уже записанные строки, в том числе чужие (ботов, Gemini), не меняются.
ensure_env() {
  local s v
  secret_files
  v="DB_ROOT_PASSWORD"
  grep -q "^$v=" "$BASE_DIR/.env" || echo "$v=$(openssl rand -hex 32)" >> "$BASE_DIR/.env"
  for s in "${SITES[@]}"; do
    split_site "$s"
    grep -q "^$PASS_VAR=" "$BASE_DIR/.env" || echo "$PASS_VAR=$(openssl rand -hex 32)" >> "$BASE_DIR/.env"
  done
}

ensure_closed_login() {
  local pass f="$BASE_DIR/nginx/conf.d/htpasswd"
  if [ -z "${CLOSED_SITES:-}" ] || [ -s "$f" ]; then return 0; fi
  pass="$(openssl rand -hex 10)"
  printf 'preview:%s\n' "$(printf '%s' "$pass" | openssl passwd -apr1 -stdin)" > "$f"
  chmod 644 "$f"   # рабочий процесс nginx не root; в файле только хеш
  echo "вход до открытия сайта | user: preview | pass: $pass" >> "$CREDS_FILE"
}

# Работающий сервер не переписывается молча: сначала показать разницу, замена только с APPLY=1.
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"; REPLACED=()
install_file() {
  local new="$1" dst="$2"
  if [ -e "$dst" ] && ! cmp -s "$new" "$dst" && [ "${APPLY:-0}" != 1 ]; then
    diff -u "$dst" "$new" || true
    die "$dst на сервере другой, ничего не изменено. Согласны с разницей: запустите с APPLY=1"
  fi
  if [ -e "$dst" ] && ! cmp -s "$new" "$dst"; then
    cp -p "$dst" "$dst.bak-$STAMP"; REPLACED+=("$dst")
  fi
  cat "$new" > "$dst"
}

deploy_stack() {
  local s tmp e
  for s in "${SITES[@]}"; do
    split_site "$s"
    [ -n "$DOMAIN" ] || continue
    for e in pem key; do
      sudo test -s "$BASE_DIR/certs/$DOMAIN.$e" || die "нет сертификата Cloudflare Origin CA: $BASE_DIR/certs/$DOMAIN.$e"
    done
  done
  ensure_env
  load_env
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' RETURN
  render_compose > "$tmp/compose"; render_nginx > "$tmp/nginx"
  test_configs "$tmp"
  install_file "$tmp/compose" "$BASE_DIR/docker-compose.yml"
  install_file "$tmp/nginx" "$BASE_DIR/nginx/conf.d/sites.conf"
  ensure_closed_login
  # Файл с паролями баз читает только mariadb (UID 999). Пишется заново, потому что прежний уже не наш.
  sudo rm -f "$BASE_DIR/db-init/init.sql"
  (umask 077; init_sql > "$BASE_DIR/db-init/init.sql"); sudo chown 999 "$BASE_DIR/db-init/init.sql"

  cd "$BASE_DIR"
  if ! start_stack; then
    for e in ${REPLACED[@]+"${REPLACED[@]}"}; do cat "$e.bak-$STAMP" > "$e"; done
    [ "${#REPLACED[@]}" -eq 0 ] || start_stack || true
    die "новые настройки не заработали, прежние файлы возвращены: ${REPLACED[*]-нечего возвращать}"
  fi
  echo "STACK_DEPLOY_OK"
}

init_sql() {
  local s
  for s in "${SITES[@]}"; do
    split_site "$s"
    cat <<SQL
CREATE DATABASE IF NOT EXISTS $WP CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'user_$KEY'@'%' IDENTIFIED BY '${!PASS_VAR}';
GRANT ALL PRIVILEGES ON $WP.* TO 'user_$KEY'@'%';
SQL
  done
}

# Новые файлы проверяются в стороне, до замены рабочих.
test_configs() {
  local dir="$1" s args=()
  docker_cmd compose --project-directory "$BASE_DIR" --env-file "$BASE_DIR/.env" -f "$dir/compose" config --quiet \
    || die "docker-compose.yml с ошибкой, на сервере ничего не изменено"
  mkdir "$dir/conf.d"
  for s in "$BASE_DIR"/nginx/conf.d/*.conf; do [ ! -e "$s" ] || cp "$s" "$dir/conf.d/"; done
  cp "$dir/nginx" "$dir/conf.d/sites.conf"; chmod -R a+rX "$dir"
  for s in "${SITES[@]}"; do split_site "$s"; args+=(--add-host "$WP:127.0.0.1"); done
  for s in ${NGINX_VOLUMES[@]+"${NGINX_VOLUMES[@]}"}; do args+=(-v "${s/#.\//$BASE_DIR/}"); done
  docker_cmd run --rm --network none "${args[@]}" -v "$dir/conf.d:/etc/nginx/conf.d:ro" \
    -v "$BASE_DIR/certs:/etc/nginx/certs:ro" "$NGINX_IMAGE" nginx -t \
    || die "sites.conf с ошибкой, на сервере ничего не изменено"
}

# Вызывается из условия, где set -e не действует: каждый шаг проверяется сам.
start_stack() {
  docker_cmd compose up -d || return 1
  for _ in $(seq 1 60); do
    db_sql "SELECT 1" >/dev/null 2>&1 && break
    sleep 2
  done
  # Новый сайт в работающей сети: init.sql сам выполняется только на пустой базе.
  init_sql | db_sql || return 1
  docker_cmd exec "${NETWORK}_nginx" nginx -t && docker_cmd exec "${NETWORK}_nginx" nginx -s reload
}

# shellcheck disable=SC2016
db_sql() {
  if [ $# -gt 0 ]; then docker_cmd exec "$DB_CONTAINER" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "$1"' _ "$1"
  else docker_cmd exec -i "$DB_CONTAINER" sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'; fi
}

# wp-cli для сайта, выбранного split_site. Rank Math не загружается: на season-wp (25.12.2026) первая команда после
# его включения обрывалась молча, похоже на переход в мастер настройки. Ставить и включать его это не мешает.
wp_cli() {
  WORDPRESS_DB_PASSWORD="${!PASS_VAR}" docker_cmd run --rm --volumes-from "$WP" --network "container:$WP" \
    -e WORDPRESS_DB_HOST=db:3306 -e WORDPRESS_DB_NAME="$WP" -e WORDPRESS_DB_USER="user_$KEY" \
    -e WORDPRESS_DB_PASSWORD -e WORDPRESS_CONFIG_EXTRA="define('WP_REDIS_HOST', 'redis'); define('WP_REDIS_DATABASE', $REDIS_DB);" \
    -e HOME=/tmp "$WP_CLI_IMAGE" wp --skip-plugins=seo-by-rank-math "$@"
}

setup_one_site() {
  local pass have item title pid f mu_dir email login fresh on_site
  email="$(opt ADMIN_EMAIL "$KEY")"; email="${email:-${ADMIN_EMAIL:-}}"
  [ -n "$email" ] || die "задайте ADMIN_EMAIL_$KEY или ADMIN_EMAIL, почту администратора WordPress"
  echo "== $DOMAIN"
  for _ in $(seq 1 30); do docker_cmd exec "$WP" test -s /var/www/html/wp-config.php && break; sleep 2; done
  if ! wp_cli core is-installed 2>/dev/null; then
    # Сбой базы выглядит так же, как «WordPress не установлен». Ставить можно только в пустую базу.
    have="$(db_sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$WP'" | tail -n 1)" || die "база $WP не отвечает"
    [ "$have" = 0 ] || die "в базе $WP уже есть таблицы ($have), но WordPress не отвечает: разберитесь вручную, ничего не изменено"
    pass="$(openssl rand -hex 12)"
    wp_cli core install --url="https://$DOMAIN" --title="$TITLE" --admin_user="$ADMIN_USER" \
      --admin_password="$pass" --admin_email="$email" --skip-email
    echo "$WP | https://$DOMAIN/wp-admin/ | user: $ADMIN_USER | pass: $pass" >> "$CREDS_FILE"
    wp_cli option add lightsail_wp_setup pending
  fi
  # Отметка стоит, пока первая настройка не дошла до конца: повтор после обрыва её продолжает.
  # Без отметки сайт считается работающим, его тема и выключенные плагины не меняются никогда.
  fresh="$(wp_cli option get lightsail_wp_setup 2>/dev/null || true)"
  if [ "$fresh" = pending ]; then
    wp_cli option update blog_public "$BLOG_PUBLIC"
    [ "$LOCALE" = en_US ] || wp_cli language core install "$LOCALE" --activate
    wp_cli rewrite structure '/%postname%/' --hard
    wp_cli plugin delete hello akismet || true
    wp_cli post delete 1 2 --force || true
  fi
  if is_closed "$KEY"; then wp_cli option update blog_public 0; fi

  # Второй администратор: SECOND_ADMIN="логин|почта|имя|адрес автора". Письмо WordPress ему не отправляет.
  if [ -n "${SECOND_ADMIN:-}" ]; then
    IFS='|' read -r login email title pid <<< "$SECOND_ADMIN"
    if ! wp_cli user get "$login" --field=ID >/dev/null 2>&1; then
      pass="$(openssl rand -hex 12)"
      wp_cli user create "$login" "$email" --role=administrator --user_pass="$pass" --display_name="$title" \
        --nickname="$title" --user_nicename="$pid" --porcelain >/dev/null
      echo "$WP | https://$DOMAIN/wp-admin/ | user: $login | pass: $pass" >> "$CREDS_FILE"
    fi
  fi

  while IFS= read -r item; do
    [ -n "$item" ] || continue
    have="$(wp_cli term list category --name="$item" --format=ids)"
    [ -n "$have" ] || wp_cli term create category "$item"
  done <<< "$(opt CATEGORIES "$KEY" | tr '|' '\n')"

  wp_cli theme is-installed "$THEME" || wp_cli theme install "$THEME" --version="$THEME_VER"
  have="$(wp_cli option get stylesheet)"
  if [ "$have" != "$THEME" ]; then
    if [ "$fresh" = pending ]; then wp_cli theme activate "$THEME"; else echo "   тема $have, не меняю"; fi
  fi
  for item in "redis-cache $REDIS_PLUGIN_VER" "seo-by-rank-math $RANKMATH_VER" "pretty-link $PRETTYLINKS_VER"; do
    if ! wp_cli plugin is-installed "${item% *}"; then wp_cli plugin install "${item% *}" --version="${item#* }" --activate
    elif wp_cli plugin is-active "${item% *}"; then :
    elif [ "$fresh" = pending ]; then wp_cli plugin activate "${item% *}"
    else echo "   плагин ${item% *} выключен, не включаю"; fi
  done
  wp_cli redis enable || true

  mu_dir="${MU_PLUGINS_DIR:-$SELF_DIR/mu-plugins}"
  docker_cmd exec "$WP" mkdir -p /var/www/html/wp-content/mu-plugins
  for f in $MU_PLUGINS; do
    [ -s "$mu_dir/$f" ] || die "нет плагина $mu_dir/$f (папку задаёт MU_PLUGINS_DIR)"
    on_site="$(mktemp)"
    if docker_cmd exec "$WP" cat "/var/www/html/wp-content/mu-plugins/$f" > "$on_site" 2>/dev/null && ! cmp -s "$on_site" "$mu_dir/$f"; then
      [ "${APPLY:-0}" = 1 ] || { diff -u "$on_site" "$mu_dir/$f" || true; rm -f "$on_site"; die "$WP: $f на сайте другой, не заменён. Согласны с разницей: APPLY=1"; }
      cp "$on_site" "$BASE_DIR/backups/$WP-$f.bak-$STAMP"
    fi
    rm -f "$on_site"
    docker_cmd exec -i "$WP" sh -c 'cat > "/var/www/html/wp-content/mu-plugins/$1"' _ "$f" < "$mu_dir/$f"
  done
  docker_cmd exec "$WP" chown -R www-data:www-data /var/www/html/wp-content/mu-plugins

  # Страницы доверия создаются черновиками: пустую страницу читателю не показываем.
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    title="${item#!}"
    pid="$(wp_cli post list --post_type=page --title="$title" --post_status=any --format=ids)"
    [ -z "$pid" ] || continue
    pid="$(wp_cli post create --post_type=page --post_status=draft --post_title="$title" --porcelain)"
    [ "$item" = "$title" ] || wp_cli post meta update "$pid" rank_math_robots '["noindex"]' --format=json
  done <<< "$(opt PAGES "$KEY" | tr '|' '\n')"

  if ! grep -q "^$WP |" "$TOKENS_FILE"; then
    pass="$(wp_cli user application-password create "$ADMIN_USER" claude-pipeline --porcelain)"
    echo "$WP | https://$DOMAIN/wp-json/wp/v2 | user: $ADMIN_USER | app_pass: $pass" >> "$TOKENS_FILE"
  fi
  [ "$fresh" != pending ] || wp_cli option delete lightsail_wp_setup
  wp_cli cache flush || true
}

each_site() {
  local i=0 s
  secret_files; load_env
  for s in "${SITES[@]}"; do
    split_site "$s"; REDIS_DB=$i; i=$((i + 1))
    [ -z "$DOMAIN" ] || "$1" < /dev/null
  done
}

author_one_site() {
  wp_cli user update "$ADMIN_USER" --display_name="$AUTHOR_DISPLAY_NAME" --first_name="$AUTHOR_FIRST_NAME" \
    --last_name="$AUTHOR_LAST_NAME" --user_nicename="$AUTHOR_NICENAME" --nickname="$AUTHOR_DISPLAY_NAME" \
    --description="$(opt BIO "$KEY")" --skip-email
}

lock_one_site() {
  echo "--- $DOMAIN: WordPress $(wp_cli core version)"
  wp_cli theme list --status=active --fields=name,version
  wp_cli plugin list --status=active --fields=name,version
}

write_lock() {
  [ ! -e "$BASE_DIR/versions.lock" ] || cp -p "$BASE_DIR/versions.lock" "$BASE_DIR/versions.lock.bak-$STAMP"
  { echo "=== versions.lock ($(date -u +%F)) ==="
    docker_cmd ps --format 'table {{.Names}}\t{{.Image}}'
    docker_cmd images --digests --format '{{.Repository}}:{{.Tag}} {{.Digest}}' | grep -E '^(mariadb|redis|nginx|wordpress):' | sort -u
    each_site lock_one_site
  } | tee "$BASE_DIR/versions.lock"
}

# Копия устроена как на Pet (scripts/backup/05-backup-to-cloud.sh): неполная копия не удаляет старые.
render_backup() {
  local s all="" required=""
  for s in "${SITES[@]}"; do split_site "$s"; all="$all $WP"; [ -z "$DOMAIN" ] || required="$required $WP"; done
  cat <<HEAD
#!/bin/bash
# Создан lightsail-wp.sh install-backup, сеть $NETWORK. Править в нём, не здесь.
set -euo pipefail
BASE_DIR="$BASE_DIR"
DB_CONTAINER="$DB_CONTAINER"
ALL_SITES="${all# }"
REQUIRED_SITES=" ${required# } "
FILES_REQUIRED=".env docker-compose.yml nginx${BACKUP_FILES[*]+ ${BACKUP_FILES[*]}}"
FILES_OPTIONAL="versions.lock${BACKUP_FILES_OPTIONAL[*]+ ${BACKUP_FILES_OPTIONAL[*]}}"
RCLONE_CONF="$RCLONE_CONF"
REMOTE_DIR="$RCLONE_REMOTE:$RCLONE_DIR"
RETENTION="${RETENTION_DAYS}d"
HEAD
  cat <<'BODY'
DATE=$(date -u +%Y-%m-%d_%H-%M)
TMP_DIR="$(mktemp -d /tmp/wp-backup-XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT
MISSING=()

archive() {
  local name="$1" out="$2" rc=0
  shift 2
  "$@" > "$out" || rc=$?
  if [ "$rc" -gt 1 ] || ! gzip -t "$out"; then MISSING+=("$name (tar)")
  elif [ "$rc" -eq 1 ]; then echo "[$DATE] ВНИМАНИЕ: $name: файл сменился во время чтения, архив цел."; fi
}

echo "[$DATE] 1. Базы"
docker exec "$DB_CONTAINER" sh -c 'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --all-databases --single-transaction --quick' \
  | gzip > "$TMP_DIR/all_databases.sql.gz"
# Последняя строка есть только у выгрузки, которая дошла до конца.
grep -q 'Dump completed' <<< "$(gzip -dc "$TMP_DIR/all_databases.sql.gz" | tail -n 1)" || MISSING+=("базы (выгрузка не дошла до конца)")
TABLES="$(gzip -dc "$TMP_DIR/all_databases.sql.gz" | awk '/^-- Current Database: /{db=$4} /^CREATE TABLE/{print db}' | sort -u)"
for c in $REQUIRED_SITES; do grep -qxF "\`$c\`" <<< "$TABLES" || MISSING+=("база $c (нет таблиц)"); done
echo "[$DATE] 2. Файлы сайтов"
RUNNING="$(docker ps --format '{{.Names}}')"
for c in $ALL_SITES; do
  if grep -qx "$c" <<< "$RUNNING"; then
    archive "$c wp-content" "$TMP_DIR/${c}_wp-content.tar.gz" docker exec "$c" tar czf - -C /var/www/html wp-content
  elif [[ "$REQUIRED_SITES" == *" $c "* ]]; then MISSING+=("$c"); fi
done
echo "[$DATE] 3. Настройки"
FILES=()
for f in $FILES_REQUIRED; do if [ -e "$BASE_DIR/$f" ]; then FILES+=("$f"); else MISSING+=("$f"); fi; done
for f in $FILES_OPTIONAL; do if [ -e "$BASE_DIR/$f" ]; then FILES+=("$f"); fi; done
archive configs "$TMP_DIR/configs.tar.gz" tar czf - -C "$BASE_DIR" "${FILES[@]}"
if [ "${#MISSING[@]}" -gt 0 ]; then echo "копия неполная: ${MISSING[*]}"; else echo OK; fi > "$TMP_DIR/status.txt"
echo "[$DATE] 4. Отправка"
rclone --config "$RCLONE_CONF" copy "$TMP_DIR" "$REMOTE_DIR/$DATE"
if [ "${#MISSING[@]}" -gt 0 ]; then
  echo "[$DATE] ОШИБКА: копия неполная: ${MISSING[*]}. Старые копии не удалялись." >&2
  exit 1
fi
rclone --config "$RCLONE_CONF" delete --min-age "$RETENTION" "$REMOTE_DIR"
rclone --config "$RCLONE_CONF" rmdirs "$REMOTE_DIR" --leave-root
echo "BACKUP_OK $DATE"
BODY
}

install_backup() {
  local tmp cron all old line
  # От root: ночная копия, обновив токен Google, оставляет файл настроек за root.
  grep -qx "$RCLONE_REMOTE:" <<< "$(sudo rclone --config "$RCLONE_CONF" listremotes)" || die "в rclone нет хранилища $RCLONE_REMOTE"
  tmp="$(mktemp)"
  render_backup > "$tmp"
  install_file "$tmp" "$BACKUP_SCRIPT"
  rm -f "$tmp"; chmod +x "$BACKUP_SCRIPT"
  line="0 3 * * * $BACKUP_SCRIPT >> /var/log/$NETWORK-backup.log 2>&1"
  all="$(sudo crontab -l 2>/dev/null || true)"
  old="$(grep '05-backup-to-cloud.sh' <<< "$all" || true)"
  if [ "$old" != "$line" ]; then
    [ -z "$old" ] || [ "${APPLY:-0}" = 1 ] || die "в cron уже есть другая строка копий, не заменена: $old. Согласны заменить: APPLY=1"
    cron="$(grep -v '05-backup-to-cloud.sh' <<< "$all" || true)"
    { [ -z "$cron" ] || printf '%s\n' "$cron"; echo "$line"; } | sudo crontab -
  fi
  echo "BACKUP_CRON_OK"
}

check_sites() {
  local s code url to bad=0
  for s in "${SITES[@]}"; do
    split_site "$s"
    [ -n "$DOMAIN" ] || continue
    code="$(curl -s -o /dev/null -m 20 -w '%{http_code}' "https://$DOMAIN/" || true)"
    case "$code" in
      200) if is_closed "$KEY"; then echo "[ОШИБКА] $DOMAIN открыт, а должен быть закрыт"; bad=1; else echo "[OK] $DOMAIN: 200"; fi ;;
      401) if is_closed "$KEY"; then
             echo "[OK] $DOMAIN: 401, закрыт до открытия"
             for url in /wp-json/../ /wp-json/%2e%2e/wp-login.php /wp-json/..%2fwp-login.php /wp-login.php; do
               code="$(curl -s -o /dev/null -m 20 --path-as-is -w '%{http_code}' "https://$DOMAIN$url" || true)"
               case "$code" in 401|400|403) ;; *) echo "[ОШИБКА] $DOMAIN$url: $code, пароль обходится"; bad=1 ;; esac
             done
             continue
           fi
           echo "[ОШИБКА] $DOMAIN закрыт паролем"; bad=1 ;;
      000) echo "[ОШИБКА] $DOMAIN не отвечает: нет записи DNS в Cloudflare"; bad=1 ;;
      521|522) echo "[ОШИБКА] $DOMAIN: $code, Cloudflare не достучался до порта 443 сервера"; bad=1 ;;
      525|526) echo "[ОШИБКА] $DOMAIN: $code, Cloudflare не принял сертификат сервера"; bad=1 ;;
      *) echo "[ОШИБКА] $DOMAIN: ответ $code"; bad=1 ;;
    esac
    for url in "http://$DOMAIN/" "https://www.$DOMAIN/"; do
      to="$(curl -s -o /dev/null -m 20 -w '%{redirect_url}' "$url" || true)"
      if [ "$to" = "https://$DOMAIN/" ]; then echo "[OK] $url ведёт на https://$DOMAIN/"
      else echo "[ОШИБКА] $url ведёт на '$to'"; bad=1; fi
    done
  done
  return "$bad"
}

case "$MODE" in
  provision)      provision ;;
  bootstrap-host) on_server; bootstrap_host ;;
  deploy-stack)   on_server; deploy_stack ;;
  setup-sites)    on_server; each_site setup_one_site ;;
  update-author)  on_server; each_site author_one_site ;;
  write-lock)     on_server; write_lock ;;
  install-backup) on_server; install_backup ;;
  backup-now)     on_server; sudo bash "$BACKUP_SCRIPT" ;;
  all)            on_server; bootstrap_host
                  # Дальше от ubuntu, как в обычной работе: иначе файлы достанутся root и deploy-stack потом не запишет.
                  for m in deploy-stack setup-sites update-author write-lock; do
                    sudo -u ubuntu -H APPLY="${APPLY:-0}" BLOG_PUBLIC="$BLOG_PUBLIC" MU_PLUGINS_DIR="${MU_PLUGINS_DIR:-$SELF_DIR/mu-plugins}" bash "$SELF_DIR/$(basename "$0")" "$CONF" "$m"
                  done ;;
  render)         out="${3:?СТОП: укажите папку}"; mkdir -p "$out"
                  render_compose > "$out/docker-compose.yml"; render_nginx > "$out/sites.conf"; render_backup > "$out/05-backup-to-cloud.sh" ;;
  check)          check_sites ;;
  *)              die "неизвестный режим $MODE" ;;
esac

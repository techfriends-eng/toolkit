#!/usr/bin/env bash
# Сборка настроек и создание сервера на поддельном aws. Сети и секретов не нужно.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
cat > "$T/demo.conf" <<C
NETWORK=demo
INSTANCE_NAME=demo-wp
STATIC_IP_NAME=demo-ip
KEY_PAIR_NAME=demo-key
SSH_KEY_PATH="\$HOME/.ssh/demo"
SSH_ALIAS=demo-wp
BASE_DIR=$T/demo-network
RCLONE_DIR=backups/demo-network
BACKUP_FILES=()
BACKUP_FILES_OPTIONAL=()
SITES=("one|one.example|One|en_US" "reserve||Reserve|es_MX")
NGINX_VOLUMES=()
MU_PLUGINS=""
C
run() { bash "$HERE/lightsail-wp.sh" "$T/demo.conf" "$@"; }

run render "$T/out"
grep -q 'container_name: demo_mariadb' "$T/out/docker-compose.yml" || fail "имя контейнера"
# shellcheck disable=SC2016
grep -q 'WORDPRESS_DB_PASSWORD: ${DB_PASS_ONE}' "$T/out/docker-compose.yml" || fail "пароль не из .env"
[ "$(grep -c '^server {' "$T/out/sites.conf")" = 2 ] || fail "резервный сайт попал в nginx"
grep -q 'listen 443 ssl default_server;' "$T/out/sites.conf" || fail "нет HTTPS"
if grep -q auth_basic "$T/out/sites.conf"; then fail "сайт закрыт без CLOSED_SITES"; fi
CLOSED_SITES=one run render "$T/closed"
[ "$(grep -c 'auth_basic_user_file' "$T/closed/sites.conf")" = 2 ] || fail "CLOSED_SITES не закрыл оба порта"
# Пароль снят только с простого пути REST. Обход через .. или % вёл бы к форме входа.
rule="$(sed -n 's/^ *"~\(.*\)" off;$/\1/p' "$T/closed/sites.conf")"
[ -n "$rule" ] || fail "нет правила REST"
for u in '/wp-json/wp/v2/posts' '/wp-json/wp/v2/posts?search=a.b%20c'; do grep -qE "$rule" <<< "$u" || fail "REST закрыт: $u"; done
for u in / /wp-login.php '/wp-json/../' '/wp-json/%2e%2e/wp-login.php' '/wp-json/x/..%2f..%2fwp-login.php' '/wp-json/../?a=1'; do
  if grep -qE "$rule" <<< "$u"; then fail "пароль обходится: $u"; fi
done
sed 's/one|one.example/One;x|one.example/' "$T/demo.conf" > "$T/bad.conf"
if bash "$HERE/lightsail-wp.sh" "$T/bad.conf" render "$T/bad" >/dev/null 2>&1; then fail "неверный ключ сайта принят"; fi
sed 's#^RCLONE_DIR=.*#RCLONE_DIR=backups/other-network#' "$T/demo.conf" > "$T/bad.conf"
if bash "$HERE/lightsail-wp.sh" "$T/bad.conf" render "$T/bad" >/dev/null 2>&1; then fail "чужая папка копий принята"; fi
bash -n "$T/out/05-backup-to-cloud.sh"
grep -q '^REQUIRED_SITES=" wp_one "$' "$T/out/05-backup-to-cloud.sh" || fail "обязательные сайты в копии"

mkdir -p "$T/bin" "$T/home" "$T/s"
cat > "$T/bin/aws" <<A
#!/usr/bin/env bash
S=$T/s; echo "\$*" >> $T/log
case "\$*" in
  *get-caller-identity*) echo 853783831321 ;;
  *get-bundles*) echo "\${PLAN-small_3_0}" ;;
  *get-key-pairs*) cat \$S/key 2>/dev/null ;;
  *import-key-pair*) echo demo-key > \$S/key ;;
  *get-instances*) cat \$S/inst 2>/dev/null ;;
  *create-instances*) echo small_3_0 > \$S/inst ;;
  *get-instance-port-states*) cat \$S/ports 2>/dev/null || printf '22\t22\ttcp\t0.0.0.0/0\n80\t80\ttcp\t0.0.0.0/0\n' ;;
  *put-instance-public-ports*) printf '443\t443\ttcp\t0.0.0.0/0\n22\t22\ttcp\t0.0.0.0/0\n80\t80\ttcp\t0.0.0.0/0\n' > \$S/ports ;;
  *get-instance-state*) echo running ;;
  *get-static-ips*) cat \$S/ip 2>/dev/null ;;
  *allocate-static-ip*) echo demo-ip > \$S/ip ;;
  *attachedTo*) cat \$S/att 2>/dev/null || echo None ;;
  *attach-static-ip*) echo demo-wp > \$S/att ;;
  *ipAddress*) echo 203.0.113.7 ;;
esac
exit 0
A
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\n[ "$1" = -y ] && echo "ssh-ed25519 AAAA" || { for a; do f=$a; done; echo x > "$f"; }\n' > "$T/bin/ssh-keygen"
chmod +x "$T/bin/"*
# Скрипт сам ставит пути Homebrew вперёд, поэтому подмена задаётся функцией окружения bash.
aws() { "$T/bin/aws" "$@"; }; ssh-keygen() { "$T/bin/ssh-keygen" "$@"; }
export -f aws ssh-keygen; export T HOME="$T/home"
if PLAN="" run provision >/dev/null 2>&1; then fail "другая цена должна остановить"; fi
if grep -q create-instances "$T/log"; then fail "сервер создан при другой цене"; fi
run provision >/dev/null; run provision >/dev/null
[ "$(grep -c create-instances "$T/log")" = 1 ] || fail "повторный запуск создал второй сервер"
[ "$(grep -c put-instance-public-ports "$T/log")" = 1 ] || fail "повторный запуск переписал порты"
printf '22\t22\ttcp\t0.0.0.0/0\n8443\t8443\ttcp\t0.0.0.0/0\n' > "$T/s/ports"
if run provision >/dev/null 2>&1; then fail "чужие порты должны остановить"; fi
[ "$(grep -c put-instance-public-ports "$T/log")" = 1 ] || fail "порты работающего сервера заменены без APPLY=1"
printf '22\t22\ttcp\t198.51.100.1/32\n80\t80\ttcp\t0.0.0.0/0\n443\t443\ttcp\t0.0.0.0/0\n' > "$T/s/ports"
if run provision >/dev/null 2>&1; then fail "ssh, закрытый для чужих адресов, должен остановить"; fi
APPLY=1 run provision >/dev/null
[ "$(grep -c put-instance-public-ports "$T/log")" = 2 ] || fail "APPLY=1 не исправил порты"
rm "$HOME/.ssh/demo"
if run provision >/dev/null 2>&1; then fail "ключ есть в AWS, а файла нет: должен остановиться"; fi
[ ! -e "$HOME/.ssh/demo" ] || fail "создан ключ, которым к серверу не войти"
[ "$(grep -c '^Host demo-wp$' "$HOME/.ssh/config")" = 1 ] || fail "ssh config"
echo "PASS lightsail-wp"

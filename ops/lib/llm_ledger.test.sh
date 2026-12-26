#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают. llm_ledger.sh подключается по пути от скрипта.
# shellcheck disable=SC2015,SC1091
# Тесты ops/lib/llm_ledger.sh без базы: psql подменяется скриптом, который пишет аргументы и SQL в файл.
# Запуск: bash ops/lib/llm_ledger.test.sh   (выход 0 — все прошли)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat >"$TMP/bin/psql" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$PSQL_ARGS"
cat >"$PSQL_ARGS.sql"
printf '%s' "${PGPASSWORD:-}" >"$PSQL_ARGS.pw"
[ -z "${PSQL_HANG:-}" ] || exec sleep 30
[ -e "$PSQL_FAIL" ] && { echo "connection refused" >&2; exit 2; }
exit 0
SH
chmod +x "$TMP/bin/psql"
export PATH="$TMP/bin:$PATH" PSQL_ARGS="$TMP/args" PSQL_FAIL="$TMP/fail" TMPDIR="$TMP"
. "$HERE/llm_ledger.sh"

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
has() { grep -qxF -- "$2" "$PSQL_ARGS" && ok "$1" || bad "$1: нет '$2' в $(tr '\n' ' ' <"$PSQL_ARGS")"; }

unset LLM_LEDGER_DB_URL LLM_LEDGER_DB_URL_FILE
llm_ledger_log caption deepseek/deepseek-chat project=telegram_bds
[ ! -e "$PSQL_ARGS" ] && ok "без DSN — psql не вызывается" || bad "без DSN вызван psql"

printf 'postgresql://llm_writer.t:p%%40\\s@h:5432/postgres' >"$TMP/dsn"
export LLM_LEDGER_DB_URL_FILE="$TMP/dsn" LLM_LEDGER_PROJECT=wiki_visualizer
llm_ledger_log prompt_refine "deepseek/deepseek-chat" ref="o'reilly_kafka" prompt=120 completion=80 cost=0.0003
has "DSN из файла, пароля в аргументах нет" "postgresql://llm_writer.t@h:5432/postgres"
[ "$(cat "$PSQL_ARGS.pw")" = 'p@\s' ] && ok "пароль через PGPASSWORD, %40 раскрыт" || bad "пароль: $(cat "$PSQL_ARGS.pw")"
[ -z "${PGPASSWORD:-}" ] && ok "окружение вызывающего цело" || bad "PGPASSWORD протёк"
has "проект по умолчанию" "project=wiki_visualizer"

# DSN «ключ=значение» и пароль в параметрах адреса: в аргументах psql пароля нет ни в каком виде.
dsn_is() { # название DSN ожидаемый-адрес ожидаемый-пароль
  rm -f "$PSQL_ARGS" "$PSQL_ARGS.pw"
  LLM_LEDGER_DB_URL=$2 llm_ledger_log s m
  if [ "$(head -n 1 "$PSQL_ARGS")" = "$3" ] && [ "$(cat "$PSQL_ARGS.pw")" = "$4" ]; then ok "$1"; else bad "$1: $(head -n 1 "$PSQL_ARGS" 2>&1) / $(cat "$PSQL_ARGS.pw" 2>&1)"; fi
}
dsn_is "ключ=значение: пароль через PGPASSWORD" 'host=h password=s3cret user=u dbname=d' 'host=h user=u dbname=d' 's3cret'
dsn_is "ключ=значение: кавычки, пробелы и экранирование" "host = h  password = 'a b\\'c\\\\d' user='o k'" "host=h user='o k'" "a b'c\\d"
dsn_is "ключ=значение: пароль последним и с экранированным пробелом" 'user=u password=a\ b%40' 'user=u' 'a b%40'
dsn_is "ключ=значение без пароля не меняется" 'host=h user=u passfile=/x' 'host=h user=u passfile=/x' ''
dsn_is "пароль параметром адреса" 'postgres://h/d?sslmode=require&password=p%40x&user=u' 'postgres://h/d?sslmode=require&user=u' 'p@x'
dsn_is "пароль единственным параметром адреса" 'postgresql://u@h/d?password=p' 'postgresql://u@h/d' 'p'
dsn_is "пароль при пустом имени пользователя" 'postgresql://:s3cret@h/d' 'postgresql://@h/d' 's3cret'
dsn_is "порт и несколько хостов — не пароль" 'postgres://u@h1:1,h2:2/d' 'postgres://u@h1:1,h2:2/d' ''
dsn_is "пароль и хвостовой «&»" 'postgres://u:s3cret@h/d?sslmode=require&' 'postgres://u@h/d?sslmode=require&' 's3cret'
dsn_is "«?» в пароле" 'postgres://u:a?s3cret@h/d' 'postgres://u@h/d' 'a?s3cret'
dsn_is "«?» в имени" 'postgres://u?x:s3cret@h/d' 'postgres://u?x@h/d' 's3cret'
for good_dsn in 'postgres://h' 'postgres:///d' 'postgresql://h:5432/d?' 'postgres://u@[::1]:5432/d' 'postgres://u@%2Fvar%2Frun/d' \
  'postgres://h:5432/d?application_name=me@x&options=-c%20a=b:c' 'postgres://u@h1,h2:2?sslmode=require' \
  'postgres://u@h/d?sslmode=require&' 'postgres://h/my@db' 'postgres://u@h/my@db?sslmode=require'; do
  dsn_is "адрес без пароля не меняется: $good_dsn" "$good_dsn" "$good_dsn" ''
done
dsn_is "одно имя базы" 'ledger' 'ledger' ''
for bad_dsn in "host=h password='s3cret user=u" 'host=h PASSWORD=s3cret user=u' 'host=h sslpassword=s3cret' \
  "user=u dbname='host=h password=s3cret'" 'postgres://u@h/d?Password=s3cret' 'postgres://h/d?password=a&password=s3cret' 'postgres://u@h/d?pass%77ord=s3cret' \
  'postgres://u@h/d?sslmode=require&%70assword=s3cret' 'postgres://u:a/s3cret@h/d' 'postgres://u:a@s3cret@h/d' 'postgres://:a/s3cret@h/d' \
  'postgres://u:ab?c/s3cret@h/d' 'postgres://u:a@s3cret?x@h/d' 'postgres://u:1/a?s3cret@h/d' \
  'postgres://u:a@b/s3cret@h' 'postgres://u:a@h/s3cret@h/d' 'postgres://u@h/d?a=b&&password=s3cret&password=c'; do
  rm -f "$PSQL_ARGS"
  out=$(LLM_LEDGER_DB_URL=$bad_dsn llm_ledger_log s m 2>&1)
  [ ! -e "$PSQL_ARGS" ] && [[ $out == *"не разобран"* && $out != *s3cret* ]] && ok "неразобранный DSN: psql не вызван, пароль не напечатан (${bad_dsn//s3cret/…})" || bad "неразобранный DSN $bad_dsn: $out"
done
llm_ledger_log prompt_refine "deepseek/deepseek-chat" ref="o'reilly_kafka" prompt=120 completion=80 cost=0.0003
has "ref с кавычкой — переменной, не в SQL" "ref=o'reilly_kafka"
has "токены" "prompt=120"
has "стоимость" "cost=0.0003"
grep -q "insert into llm.calls" "$PSQL_ARGS.sql" && ok "SQL — insert в llm.calls" || bad "SQL"
grep -q "o'reilly" "$PSQL_ARGS.sql" && bad "значение попало в текст SQL" || ok "значения не в тексте SQL"

llm_ledger_log write m project=bds-satellites cached=true cost=0.5
has "кэш — cost 0" "cost=0"
has "кэш — cached true" "cached=true"
has "проект из ключа сильнее умолчания" "project=bds-satellites"

touch "$PSQL_FAIL"
out="$(llm_ledger_log write m 2>&1; echo "rc=$?")"
rm -f "$PSQL_FAIL"
[[ "$out" == *"запись не удалась: connection refused"* ]] && ok "сбой базы — строка в stderr" || bad "сбой базы: $out"
[[ "$out" == *"rc=0" ]] && ok "сбой базы — код 0" || bad "сбой базы: код не 0"

SECONDS=0
out="$(PSQL_HANG=1 LLM_LEDGER_TIMEOUT=1 llm_ledger_log write m 2>&1; echo "rc=$?")"
[ "$SECONDS" -lt 10 ] && [[ $out == *"rc=0" ]] && ok "база молчит — не ждём" || bad "база молчит: $SECONDS с, $out"
cat >"$TMP/strict.sh" <<'SH'
set -euo pipefail
. "$1"
_llm_ledger_dsn() { return 1; }
llm_ledger_log write m
echo жив
SH
out="$(bash "$TMP/strict.sh" "$HERE/llm_ledger.sh" 2>&1)" || true
[[ $out == *жив ]] && ok "DSN не прочитан — скрипт под set -e жив" || bad "DSN не прочитан: $out"

rm -f "$PSQL_ARGS"
llm_ledger_log "" m
[ ! -e "$PSQL_ARGS" ] && ok "без stage — не пишем" || bad "без stage записали"

cat >"$TMP/resp.json" <<'JSON'
{"model":"openai/gpt-4o-mini","choices":[{"message":{"content":"x"}}],
 "usage":{"prompt_tokens":500,"completion_tokens":60,"cost":0.00012,"completion_tokens_details":{"reasoning_tokens":7}}}
JSON
llm_ledger_from_openrouter prompt_refine "$TMP/resp.json" ref=kafka
has "openrouter: фактическая модель ответа" "model=openai/gpt-4o-mini"
has "openrouter: provider" "provider=openrouter"
has "openrouter: reasoning" "reasoning=7"
has "openrouter: cost" "cost=0.00012"
has "openrouter: ok" "ok=true"
has "openrouter: доп. ключ" "ref=kafka"

echo '{"error":{"message":"no balance"}}' >"$TMP/err.json"
llm_ledger_from_openrouter image "$TMP/err.json"
has "ответ без choices — ok false" "ok=false"
has "ответ без модели — unknown" "model=unknown"

[[ $fails -eq 0 ]] && echo "llm_ledger: все проверки прошли" || { echo "llm_ledger: провалов $fails"; exit 1; }

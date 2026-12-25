#!/bin/sh
# Synthetic material in the disposable container tmpfs; no database is contacted.
set -eu
test "$(stat -f -c '%T' /run/core)" = tmpfs
umask 077
export CORE_PUBLIC_HOST=localhost
runtime=/app/script/core/runtime
for file in core_tls_cert core_tls_key core_tls_ca db_ca db_cert db_key; do echo synthetic > "/run/core/$file"; done
printf '%064d' 0 > /run/core/core_session_key
url() {
  printf 'postgresql://%s@core-db:5432/booeluo_core?sslmode=%s&sslrootcert=/run/core/db_ca&sslcert=/run/core/db_cert&sslkey=/run/core/db_key' \
    "$1" "$2" > /run/core/core_database_url
}
reject() {
  expected=$1
  shift
  if "$@" >/tmp/rejection 2>&1 || ! grep -q "$expected" /tmp/rejection; then
    cat /tmp/rejection >&2
    exit 1
  fi
}
url core_runtime verify-full
"$runtime" --validate
CORE_RUNTIME_STRICT=1 "$runtime" true
reject 'dedicated database client certificate' "$runtime" --migrate
reject 'takes no arguments' "$runtime" --migrate extra
url core_runtime require
reject 'verified TLS' "$runtime" true
url core_migrator require
reject 'verified TLS' "$runtime" --migrate
url core_migrator verify-full
reject 'dedicated database client certificate' "$runtime" --validate
reject 'dedicated database client certificate' env CORE_RUNTIME_STRICT=1 "$runtime" true
for file in core_session_key core_tls_cert core_tls_key core_tls_ca; do
  mv "/run/core/$file" /run/core/absent
  reject "Missing runtime material: $file" "$runtime" true
  mv /run/core/absent "/run/core/$file"
done
rm -f /run/core/*
echo "Runtime contract: material, strict role, migrator role and verified TLS checks passed."

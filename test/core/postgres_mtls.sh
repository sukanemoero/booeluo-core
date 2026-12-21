#!/bin/sh
# Synthetic only: isolated network namespace, certificates and DB in tmpfs.
set -eu
test "$(stat -f -c %T /pgdata)" = tmpfs
umask 077
mkdir /pgdata/tls
cd /pgdata/tls
issue_ca() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$1" \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=keyCertSign,cRLSign' \
    -keyout "$1.key" -out "$1.crt" 2>/dev/null
}
issue() {
  name=$1 ca=$2 cn=$3 usage=$4
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$cn" \
    -keyout "$name.key" -out "$name.csr" 2>/dev/null
  printf 'subjectAltName=DNS:localhost\nextendedKeyUsage=%s\n' "$usage" > "$name.ext"
  openssl x509 -req -in "$name.csr" -CA "$ca.crt" -CAkey "$ca.key" -CAcreateserial \
    -days 1 -extfile "$name.ext" -out "$name.crt" 2>/dev/null
}
issue_ca old
issue_ca new
issue_ca other
issue server-old old localhost serverAuth
issue server-new new localhost serverAuth
issue client old core_runtime clientAuth
issue wrong-peer old other_user clientAuth
issue untrusted other core_runtime clientAuth
cp server-old.crt db.crt
cp server-old.key db.key
cat old.crt new.crt > overlap.crt

initdb -D /pgdata/db -U core_runtime --no-locale --encoding=UTF8 \
  --auth-local=reject --auth-host=reject >/dev/null
printf '%s\n' 'hostssl postgres core_runtime 127.0.0.1/32 cert' 'hostnossl all all all reject' > pg_hba.conf
cat >> /pgdata/db/postgresql.conf <<'CONFIG'
listen_addresses = '127.0.0.1'
unix_socket_directories = ''
ssl = on
ssl_min_protocol_version = 'TLSv1.2'
ssl_cert_file = '/pgdata/tls/db.crt'
ssl_key_file = '/pgdata/tls/db.key'
ssl_ca_file = '/pgdata/tls/old.crt'
hba_file = '/pgdata/tls/pg_hba.conf'
CONFIG
pg_ctl -D /pgdata/db -l /pgdata/postgres.log -w -t 10 start >/dev/null
trap 'pg_ctl -D /pgdata/db -m fast -w -t 10 stop >/dev/null' EXIT

check() {
  psql -XAt -v ON_ERROR_STOP=1 "host=localhost hostaddr=127.0.0.1 port=5432
    dbname=postgres user=core_runtime connect_timeout=2 $*" \
    -c "SELECT ssl, current_user FROM pg_stat_ssl WHERE pid = pg_backend_pid()"
}
cert_args() {
  printf 'sslmode=verify-full sslrootcert=%s/%s.crt sslcert=%s/%s.crt sslkey=%s/%s.key' \
    "$PWD" "$1" "$PWD" "$2" "$PWD" "$2"
}
reject() {
  expected=$1
  shift
  if check "$@" >/pgdata/rejection 2>&1 || ! grep -Eiq "$expected" /pgdata/rejection; then
    cat /pgdata/rejection >&2
    exit 1
  fi
}

test "$(check "$(cert_args old client)")" = 't|core_runtime'
reject 'rejects connection|no pg_hba.conf entry' 'sslmode=disable'
reject 'requires a valid client certificate' "sslmode=verify-full sslrootcert=$PWD/old.crt sslcertmode=disable"
reject 'certificate authentication failed' "$(cert_args old wrong-peer)"
reject 'unknown ca|certificate verify failed' "$(cert_args old untrusted)"
test "$(check "$(cert_args overlap client)")" = 't|core_runtime'
cp server-new.crt db.crt
cp server-new.key db.key
pg_ctl -D /pgdata/db reload >/dev/null
for attempt in 1 2 3 4 5; do
  if [ "$(check "$(cert_args new client)" 2>/dev/null)" = 't|core_runtime' ]; then break; fi
  if [ "$attempt" -eq 5 ]; then cat /pgdata/postgres.log >&2; exit 1; fi
  sleep 1
done
test "$(check "$(cert_args overlap client)")" = 't|core_runtime'
reject 'certificate verify failed|unable to get local issuer' "$(cert_args old client)"
echo 'PostgreSQL mTLS: authorized identity, plaintext rejection, missing/wrong/untrusted clients and server trust rotation verified.'

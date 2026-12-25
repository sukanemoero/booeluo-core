#!/bin/sh
# Synthetic certificates are generated inside the disposable container tmpfs.
set -eu
test "$(id -u)" -eq 1000
test "$(stat -f -c '%T' /run/core)" = tmpfs
test "$PGHOST" = /socket
test "$DATABASE_URL" = 'postgresql:///core_acceptance?user=coretest'
export CORE_RUNTIME=1 CORE_PUBLIC_HOST=localhost CORE_ALLOWED_HOSTS=core.internal,127.0.0.1
cd /run/core
umask 077
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=synthetic-ca -days 1 -keyout ca-key -out core_tls_ca 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost -keyout core_tls_key -out server.csr 2>/dev/null
printf 'subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n' > server.ext
openssl x509 -req -in server.csr -CA core_tls_ca -CAkey ca-key -CAcreateserial -days 1 -extfile server.ext -out core_tls_cert 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj /CN=synthetic-edge -keyout client-key -out client.csr 2>/dev/null
printf 'extendedKeyUsage=clientAuth\n' > client.ext
openssl x509 -req -in client.csr -CA core_tls_ca -CAkey ca-key -CAcreateserial -days 1 -extfile client.ext -out client-cert 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=synthetic-wrong-ca -days 1 -keyout wrong-key -out wrong-cert 2>/dev/null
cd /app
bundle exec puma -C config/puma.rb > /tmp/puma.log 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :' EXIT
reject() {
  if "$@" >/dev/null 2>&1; then
    echo "Unexpectedly accepted an invalid TLS request" >&2
    exit 1
  fi
}
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  if curl --noproxy '*' -sSf --max-time 2 --cacert /run/core/core_tls_ca --cert /run/core/client-cert --key /run/core/client-key https://localhost:8443/up >/dev/null 2>&1; then
    break
  fi
  if [ "$attempt" -eq 10 ]; then cat /tmp/puma.log; exit 1; fi
  sleep 1
done
reject curl --noproxy '*' -sSf --max-time 2 --cacert /run/core/core_tls_ca https://localhost:8443/up >/dev/null
reject curl --noproxy '*' -sSf --max-time 2 --cacert /run/core/core_tls_ca --cert /run/core/wrong-cert --key /run/core/wrong-key https://localhost:8443/up >/dev/null
reject curl --noproxy '*' -sSf --max-time 2 --cacert /run/core/core_tls_ca --cert /run/core/client-cert --key /run/core/client-key https://127.0.0.1:8443/up >/dev/null
reject curl --noproxy '*' -sSf --max-time 2 http://localhost:8443/up >/dev/null
host_status() {
  curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 2 --cacert /run/core/core_tls_ca --cert /run/core/client-cert --key /run/core/client-key -H "Host: $1" https://localhost:8443/up
}
for host in localhost:8443 core.internal:8443 127.0.0.1:8443; do test "$(host_status "$host")" = 200; done
for host in 127.0.0.2 sub.core.internal core.internal.example.invalid; do test "$(host_status "$host")" = 403; done
if CORE_ALLOWED_HOSTS=.internal bundle exec ruby -e 'require "./config/application"' >/tmp/hosts.log 2>&1 ||
  ! grep -q 'Invalid CORE_ALLOWED_HOSTS' /tmp/hosts.log; then
  echo "Unexpectedly accepted a wildcard host" >&2
  exit 1
fi
echo "Host authorization: public host and exact aliases accepted; other names and wildcards rejected."
echo "Puma mTLS: valid client accepted; missing client, wrong client CA, hostname mismatch and cleartext rejected."

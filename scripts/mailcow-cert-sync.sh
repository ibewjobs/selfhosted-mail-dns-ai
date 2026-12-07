#!/usr/bin/env bash
# Copies Caddy's certificate for MAIL_HOST into Mailcow when it changes.
set -euo pipefail
. /opt/stack/site.env
CRT=$(find /var/lib/caddy/.local/share/caddy/certificates -name "$MAIL_HOST.crt" | head -1)
[ -n "$CRT" ] || { echo "no certificate yet for $MAIL_HOST"; exit 1; }
DST=/opt/mailcow-dockerized/data/assets/ssl
cmp -s "$CRT" "$DST/cert.pem" && exit 0
cp "$CRT" "$DST/cert.pem"; cp "${CRT%.crt}.key" "$DST/key.pem"
cd /opt/mailcow-dockerized && docker compose restart postfix-mailcow dovecot-mailcow nginx-mailcow
echo "$(date -Is) mailcow certificate updated"

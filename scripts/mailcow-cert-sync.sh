#!/usr/bin/env bash
# Copies Caddy's certificate for MAIL_HOST into Mailcow when it changes.
set -euo pipefail
. /opt/stack/site.env
CRT=$(find /var/lib/caddy/.local/share/caddy/certificates -name "$MAIL_HOST.crt" | head -1)
[ -n "$CRT" ] || { echo "no certificate yet for $MAIL_HOST"; exit 1; }
DST=/opt/mailcow-dockerized/data/assets/ssl
cmp -s "$CRT" "$DST/cert.pem" && exit 0
install -m 644 "$CRT" "$DST/cert.pem"; install -m 600 "${CRT%.crt}.key" "$DST/key.pem"   # key root-only, as Mailcow's own acme does
cd /opt/mailcow-dockerized && docker compose restart postfix-mailcow dovecot-mailcow nginx-mailcow
echo "$(date -Is) mailcow certificate updated"

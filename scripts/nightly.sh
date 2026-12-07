#!/usr/bin/env bash
# Runbook 8.1: nightly local backup, zone export to git, encrypted offsite copy with restic.
set -euo pipefail
set -a; . /opt/stack/site.env; . /opt/stack/secrets.env; set +a
B=/var/backups/stack; mkdir -p "$B/mailcow"
# Mailcow: mail, database, keys, settings (mailcow backup docs)
cd /opt/mailcow-dockerized
MAILCOW_BACKUP_LOCATION="$B/mailcow" ./helper-scripts/backup_and_restore.sh backup all --delete-days 3
cp mailcow.conf "$B/"
# PowerDNS: database snapshot plus plain-text zones in git
sqlite3 /var/lib/powerdns/pdns.sqlite3 ".backup '$B/pdns.sqlite3'"
for d in $MAIL_DOMAINS $SITE_DOMAINS; do pdnsutil list-zone "$d" > "/opt/stack/zones/$d.zone"; done
cd /opt/stack && git add -A && { git commit -qm "nightly $(date -I)" || true; }
# Websites: Postgres dump and uploaded files for each site that has them
for s in /opt/stack/sites/*/; do
  [ -d "$s" ] || continue
  n=$(basename "$s")
  if grep -qs 'image: postgres' "$s/compose.yml"; then
    (cd "$s" && docker compose exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"') > "$B/$n-db.sql"
  fi
  if grep -qs ':/app/media' "$s/compose.yml"; then
    (cd "$s" && docker compose exec -T app tar -C /app -cf - media) > "$B/$n-media.tar"
  fi
done
cp /opt/stack/secrets.env "$B/"
# Offsite, encrypted
restic backup "$B" /opt/stack /etc/nftables.conf /etc/nftables.d /etc/powerdns \
  /etc/ssh/sshd_config.d /etc/sudoers.d/claw-tools /home/claw/.openclaw --tag nightly
restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
curl -fsS -m 10 --retry 3 "$HC_URL" >/dev/null

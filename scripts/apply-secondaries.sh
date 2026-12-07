#!/usr/bin/env bash
# Writes the PowerDNS transfer ACL and the nftables set from one list.
set -euo pipefail
LIST=/opt/stack/pdns/secondaries.txt
mapfile -t ALL    < <(sed 's/#.*//' "$LIST" | awk 'NF{print $1}')
mapfile -t NOTIFY < <(sed 's/#.*//' "$LIST" | awk '$2=="notify"{print $1}')
join() { local IFS=,; echo "$*"; }
V4=(); V6=()
for ip in "${ALL[@]}"; do if [[ $ip == *:* ]]; then V6+=("$ip"); else V4+=("$ip"); fi; done
{
  echo 'table inet host {'
  echo '  set dns_xfr4 {'; echo '    type ipv4_addr'; echo '    flags interval'
  if ((${#V4[@]})); then echo "    elements = { $(join "${V4[@]}") }"; fi
  echo '  }'
  echo '  set dns_xfr6 {'; echo '    type ipv6_addr'; echo '    flags interval'
  if ((${#V6[@]})); then echo "    elements = { $(join "${V6[@]}") }"; fi
  echo '  }'
  echo '}'
} > /etc/nftables.d/00-sets.nft
{
  echo "allow-axfr-ips=$(join 127.0.0.0/8 ::1 "${ALL[@]}")"
  echo "also-notify=$(join "${NOTIFY[@]}")"
} > /etc/powerdns/pdns.d/20-secondaries.conf
nft -f /etc/nftables.conf
systemctl restart pdns
echo "applied: ${#ALL[@]} transfer addresses, ${#NOTIFY[@]} notify targets"

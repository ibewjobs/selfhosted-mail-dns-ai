#!/usr/bin/env bash
# RUNBOOK 7.7: trim what the agent can reach. Run as root: bash /opt/stack/scripts/openclaw-7.7.sh
# Undo: as claw, `openclaw config unset tools.deny` and
#       `openclaw plugins enable $(cat /opt/stack/openclaw-plugins-before-7.7.txt)`;
#       as root, rm -r /etc/systemd/system/user@1001.service.d && systemctl daemon-reload && systemctl restart user@1001
#       (the full pre-7.7 config is at /root/openclaw.json.before-7.7).
set -euo pipefail
KEEP='anthropic|telegram|memory-core|talk-voice'
OFF=$(grep -vxE "$KEEP" /opt/stack/openclaw-plugins-before-7.7.txt | tr '\n' ' ')

echo "== Part A: tool denies and plugins (as claw), then gateway restart"
machinectl shell -q claw@ /bin/bash -lc "export PATH=\$HOME/.openclaw/bin:\$PATH
set -e
openclaw config set tools.deny '[\"group:web\",\"group:ui\",\"group:automation\",\"group:nodes\"]' --strict-json
openclaw plugins disable $OFF
openclaw gateway restart; sleep 10
echo \"tools.deny: \$(openclaw config get tools.deny)\"
echo \"enabled plugins: \$(openclaw plugins list --enabled | awk -F'│' 'NF>3 && \$3 ~ /[a-z]/ {gsub(/ /,\"\",\$3); print \$3}' | tr -d '\r' | tr '\n' ' ')\"
echo \"gateway: \$(systemctl --user is-active openclaw-gateway)\"" | tr -d '\r'

echo "== Part B: cgroup delegation for claw's user manager (restarts the gateway again)"
mkdir -p /etc/systemd/system/user@1001.service.d
printf '[Service]\nDelegate=cpu cpuset io memory pids\n' > /etc/systemd/system/user@1001.service.d/delegate.conf
systemctl daemon-reload && systemctl restart user@1001.service && sleep 15
echo "controllers: $(cat /sys/fs/cgroup/user.slice/user-1001.slice/user@1001.service/cgroup.controllers)"   # expect cpuset cpu io memory pids
journalctl _UID=1001 --since "-2min" --no-pager | grep -i 'isolation' || echo "no isolation warning"
echo "gateway after restart: $(machinectl shell -q claw@ /bin/bash -lc 'systemctl --user is-active openclaw-gateway' | tr -d '\r')"

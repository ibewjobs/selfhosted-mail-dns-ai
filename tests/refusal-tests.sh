#!/usr/bin/env bash
# Runbook 7.6: exercise the wrappers as the agent's user. Run as root on the server.
# Every line must behave as its comment says, and every OK or refusal must send a Telegram message.
# Refusals exit 2 and print "refused: <reason>"; the script keeps going past them.
set -uo pipefail
set -a; . /opt/stack/site.env; . /opt/stack/secrets.env; set +a
D=$PRIMARY_DOMAIN
mc() { curl -s --resolve "$MAIL_HOST:443:127.0.0.1" -H "X-API-Key: $MAILCOW_API_KEY" "https://$MAIL_HOST/api/v1/$1"; }
t() { echo "== expect $1: ${*:2}"; sudo -u claw "${@:2}"; echo "   exit $?"; }

# an alias the agent didn't create
OLD=$(sudo -u claw mail-alias list | grep -v '\[openclaw\]' | grep -vE '^(postmaster|abuse|dmarc|hostmaster|webmaster)@' | head -1 | cut -d' ' -f1)

t OK          mail-alias add "test1@$D"
echo "   private_comment: $(mc get/alias/all | jq -r --arg a "test1@$D" '.[] | select(.address==$a) | .private_comment')"   # openclaw
t "refused (exists)"            mail-alias add "test1@$D"
t "refused (domain)"            mail-alias add someone@gmail.com
t "refused (protected)"         mail-alias remove "postmaster@$D"
[ -n "$OLD" ] && t "refused (not created by openclaw)" mail-alias remove "$OLD"
t OK                            mail-alias remove "test1@$D"

t "refused (underscore)"        dns-record add _acme-challenge "$D" TXT x
t "refused (protected name)"    dns-record add mx "$D" A 192.0.2.50
t "refused (not openclaw's)"    dns-record add www "$D" AAAA 2001:db8::50
t OK                            dns-record add test "$D" A 192.0.2.50
t "refused (same type exists)"  dns-record add test "$D" A 192.0.2.51
t OK                            dns-record add test "$D" AAAA 2001:db8::50
t "refused (CNAME sharing)"     dns-record add test "$D" CNAME "www.$D"
t OK                            dns-record add test2 "$D" CNAME "www.$D"
t "refused (name is a CNAME)"   dns-record add test2 "$D" A 192.0.2.50
for i in $(seq 30); do r=$(dig +short "test.$D" @ns2.he.net); [ -n "$r" ] && { echo "   HE serves test.$D after $((i*30))s"; break; }; sleep 30; done
t OK                            dns-record remove test "$D" A
t OK                            dns-record remove test "$D" AAAA
t OK                            dns-record remove test2 "$D" CNAME

echo "== expect Permission denied: reading secrets.env as claw"
sudo -u claw cat /opt/stack/secrets.env
tail -n 25 /var/log/stack-tools.log      # every attempt logged, tagged (by claw)

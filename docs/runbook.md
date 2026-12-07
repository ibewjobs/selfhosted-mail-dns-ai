# Runbook: self-hosted mail, hidden-primary DNS and a fenced-in AI agent on one VPS

This guide builds a single Debian 13 VPS that runs:

- **Mailcow** for mail on several domains;
- a **hidden-primary PowerDNS** server that feeds free public secondaries;
- **Caddy** in front of every web service, Mailcow's included;
- **OpenClaw**, an AI agent reached over Telegram, which can change mail aliases and DNS records only through two root-owned wrapper scripts.

It was written while building and running a real server, then made generic. Every domain is `example.com`, `example.net` or `example.org`. Every address is from the documentation ranges `192.0.2.0/24` and `2001:db8::/32`. Replace them with your own in `site.env` and the commands read them from there.

## Overview

| Area | Choice | Why |
| --- | --- | --- |
| Mail | Mailcow, in Docker | One mail hostname with one valid certificate for every domain, so clients never show certificate prompts; the whole stack lives in one folder you can rebuild |
| DNS primary | PowerDNS Authoritative from Debian's own packages, hidden | Its HTTP API is what the agent's DNS wrapper drives; running outside Docker keeps the host firewall in charge of port 53 |
| DNS secondaries | Hurricane Electric and BuddyNS (free tiers), optionally OVH or Puck | Separate networks and operators, so one outage can't take your MX records offline, and the primary's address never appears in NS records |
| Web | Caddy owns ports 80/443 and routes each hostname to its app, Mailcow's web interface included | One place for every site and every certificate; Mailcow sits behind it on localhost, as in Mailcow's own Caddy guide |
| AI agent | OpenClaw on Telegram long polling, one user ID allowlisted, exec limited to two wrapper scripts | Narrow tools with validation instead of raw API keys |

Sending servers and your mail clients reach Mailcow directly. DNS answers come only from the secondaries. The agent reaches mail and DNS only through the two root-owned wrappers.

**Fill these in once.** Every command below reads them from `/opt/stack/site.env` (created in Phase 2), so the blocks paste as written.

| Variable | Example | Notes |
| --- | --- | --- |
| `PRIMARY_DOMAIN` | `example.com` | The domain your own inbox lives on |
| `MAIL_HOST` | `mx.example.com` | The one hostname for every client, the MX target and rDNS |
| `HOST_FQDN` | `srv.example.com` | The server's own hostname, deliberately different from `MAIL_HOST` |
| `IPV4` | `192.0.2.10` | The VPS |
| `IPV6` | `2001:db8::10` | The VPS |
| `TG_ID` | `123456789` | Your numeric Telegram user ID (ask @userinfobot) |
| `MAIL_DOMAINS` | `"example.com example.net example.org"` | Every domain Mailcow serves |
| `PRIMARY_MAILBOX` | `you@example.com` | Where agent-created aliases deliver |

**How to use this runbook.** Work top to bottom, and finish each phase's checklist before starting the next. Commands run as root unless a block says otherwise.

**Becoming root.** Run `sudo -i` once at the start of each session, then paste blocks as written. Don't put `sudo` in front of individual lines instead: in a line like `echo ... >> /etc/hosts`, the redirect still runs as your user and fails. And don't paste a block that starts with `sudo -i` while you're already root: the new shell swallows the rest of the paste.

**Don't assume packages exist.** The VPS image this was built on shipped without cron and without nftables. Check, then install with `--no-install-recommends` where noted.

## Phase 0 — Preflight

Three checks decide whether the plan works at all: outbound port 25, reverse DNS, and a clean restore point. Do them before installing anything.

**0.1 Outbound port 25.** If this fails, stop and open a ticket with your provider; self-hosted mail can't work without it.

```bash
apt update && apt install -y netcat-openbsd dnsutils
nc -4 -zv -w5 gmail-smtp-in.l.google.com 25
nc -6 -zv -w5 gmail-smtp-in.l.google.com 25
```

**0.2 Nothing else on the mail ports.** Debian sometimes ships Exim, which takes port 25 and blocks Mailcow.

```bash
ss -tlpn | grep -E ':(25|53|80|443|465|587|993) '
apt purge -y 'exim4*' 2>/dev/null; apt autoremove -y
```

**0.3 Forward records for the mail name.** Wherever your DNS lives today, add `mx.example.com` as an A record to `192.0.2.10` and an AAAA record to `2001:db8::10`. It's a new name, so nothing that already receives mail changes.

**0.4 Reverse DNS.** In your provider's panel, set the PTR of both addresses to `mx.example.com`. Most providers check that the name resolves forward first, so wait for 0.3.

```bash
dig +short -x 192.0.2.10
dig +short -x 2001:db8::10
```

Both should return `mx.example.com.`. If the provider won't set the IPv6 PTR, disable IPv6 in Mailcow in Phase 5. Never send mail over IPv6 without a PTR record.

**0.5 Low TTLs before any cutover.** If the domains already have DNS and mail elsewhere, set every record to 300 seconds at least a day before Phases 4 and 6. When MX and nameservers change later, the world follows within five minutes, and a mistake can be rolled back just as fast. Phase 4 raises the stable records again.

**0.6 Baseline and restore point.**

```bash
cat /etc/os-release | head -3; nproc; free -h; df -h /; timedatectl status | grep -E 'synchronized|NTP'
```

NTP must show as synchronized, because Mailcow's two-factor codes depend on accurate time. Then take a manual snapshot in the provider panel, labeled "clean Debian 13".

- [ ] Port 25 connects
- [ ] No Exim or other listener on mail ports
- [ ] `mx.` resolves to both addresses
- [ ] Both PTRs return `mx.example.com`
- [ ] Snapshot taken

## Phase 1 — Base OS hardening

The host gets a hostname, swap, key-only SSH, automatic security updates, and a firewall that leaves Docker's rules alone. Keep your current SSH session open until 1.3's check passes in a second window.

**1.1 Hostname.**

```bash
hostnamectl set-hostname srv.example.com
echo "192.0.2.10 srv.example.com srv" >> /etc/hosts
```

Cloud images run cloud-init, which can rewrite `/etc/hosts` and reset the hostname at every boot. This tells it to leave both alone; the 2.3 reboot test confirms it held.

```bash
[ -d /etc/cloud/cloud.cfg.d ] && cat > /etc/cloud/cloud.cfg.d/99-stack.cfg <<'EOF'
preserve_hostname: true
manage_etc_hosts: false
EOF
hostname -f      # expect srv.example.com
```

**1.2 Swap.** VPS images often ship with none, and Mailcow wants at least 1 GiB.

```bash
fallocate -l 4G /swapfile && chmod 600 /swapfile
mkswap /swapfile && swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
echo 'vm.swappiness=10' > /etc/sysctl.d/90-swap.conf && sysctl --system
```

**1.3 SSH: keys only.** Make sure your public key is in `~/.ssh/authorized_keys` for your sudo user first.

```bash
cat > /etc/ssh/sshd_config.d/10-hardening.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
sshd -t && systemctl reload ssh
```

From a *second* terminal, log in with your key and run `sudo -v`. Close the first session only once that works.

**1.4 Automatic security updates.**

```bash
apt install -y unattended-upgrades apt-listchanges
dpkg-reconfigure -plow unattended-upgrades
```

**1.5 Firewall that leaves Docker alone.** Debian's stock `/etc/nftables.conf` starts with `flush ruleset`, and its service runs the same flush on stop. Either one wipes the rules Docker writes for Mailcow, and mail silently stops. This config manages only its own table. Port 53 opens to the secondaries' addresses in Phase 3.

```bash
apt install -y nftables   # some cloud images don't include it
cat > /etc/nftables.conf <<'EOF'
#!/usr/sbin/nft -f
# Manages ONLY table inet host. Never add "flush ruleset": it deletes Docker's rules.
table inet host
delete table inet host
include "/etc/nftables.d/*.nft"
table inet host {
  chain input {
    type filter hook input priority 0; policy drop;
    ct state established,related accept
    ct state invalid drop
    iif lo accept
    meta l4proto { icmp, ipv6-icmp } accept
    tcp dport 22 accept
    tcp dport { 80, 443 } accept   # Caddy runs on the host, not in Docker
    ip  saddr @dns_xfr4 meta l4proto { tcp, udp } th dport 53 accept
    ip6 saddr @dns_xfr6 meta l4proto { tcp, udp } th dport 53 accept
  }
}
EOF
mkdir -p /etc/nftables.d
cat > /etc/nftables.d/00-sets.nft <<'EOF'
table inet host {
  set dns_xfr4 { type ipv4_addr; flags interval; }
  set dns_xfr6 { type ipv6_addr; flags interval; }
}
EOF
mkdir -p /etc/systemd/system/nftables.service.d
cat > /etc/systemd/system/nftables.service.d/override.conf <<'EOF'
[Service]
ExecStop=
ExecStop=/usr/sbin/nft delete table inet host
EOF
systemctl daemon-reload && systemctl enable --now nftables
nft list table inet host
```

Mail ports need no rules here; 80 and 443 do, because Caddy runs directly on the host. Docker publishes the mail ports through the forward chain, so input rules don't apply to them. Mailcow's own netfilter container handles brute-force bans on those ports.

- [ ] Key login works from a fresh session; password login is refused
- [ ] `swapon --show` lists 4G
- [ ] `nft list ruleset` shows table `inet host` with the input chain
- [ ] Snapshot: "hardened base"

## Phase 2 — Docker and the stack folder

Everything you configure lives in one git repo at `/opt/stack`, with secrets kept out of git. Rebuilding on new hardware then means cloning the repo, restoring the secrets file and the backups, and working through this runbook again.

**2.1 Docker.** Mailcow wants Docker's own packages, not Debian's.

```bash
apt install -y git openssl curl gawk coreutils grep jq
curl -sSL https://get.docker.com/ | CHANNEL=stable sh
systemctl enable --now docker
cat > /etc/docker/daemon.json <<'EOF'
{ "log-driver": "json-file", "log-opts": { "max-size": "20m", "max-file": "5" } }
EOF
systemctl restart docker
docker compose version
```

**2.2 The stack repo.** Copy `site.env.example` and `secrets.env.example` from this repository and fill them in.

```bash
mkdir -p /opt/stack/{bin,pdns,scripts,mailcow,zones} && cd /opt/stack && git init
git config user.name stack && git config user.email root@localhost
cp site.env.example site.env && nano site.env
install -m 600 /dev/null secrets.env && cat secrets.env.example > secrets.env
printf 'secrets.env\n*.bak\n.env*\n!.env.example\n' > .gitignore
git add -A && git commit -m "stack skeleton"
```

The `.env*` rule keeps every copy of an app's `.env` out of git, whatever its suffix. Run a secret scanner such as gitleaks over the full history before the repo goes anywhere.

Load the variables into any shell before running later blocks:

```bash
set -a; . /opt/stack/site.env; set +a
```

| Path | Holds | In git |
| --- | --- | --- |
| `/opt/stack/site.env` | Domains, addresses, Telegram ID | Yes |
| `/opt/stack/secrets.env` | Mailcow and PowerDNS API keys, bot token | No; goes in the encrypted offsite backup |
| `/opt/stack/pdns/` | PowerDNS config drop-in and the secondaries list | Yes |
| `/opt/stack/zones/` | Nightly plain-text export of every zone | Yes |
| `/opt/stack/mailcow/overrides.md` | Every `mailcow.conf` value you change from default | Yes |
| `/opt/stack/bin/` | The agent's wrapper scripts | Yes |
| `/opt/mailcow-dockerized/` | Mailcow's own checkout; `mailcow.conf` holds passwords | No; covered by Mailcow's backup |

To read which secrets are set without printing them: `sed -E 's/=.+/=set/' /opt/stack/secrets.env`.

**2.3 Reboot test.** This proves the firewall and Docker coexist across a restart.

```bash
reboot
# after reconnecting:
nft list tables          # expect: table inet host, plus Docker's ip/ip6 tables
docker run --rm hello-world
hostname -f              # still srv.example.com (1.1)
```

- [ ] `docker compose version` prints v2
- [ ] After reboot, both `inet host` and Docker's tables are present
- [ ] `/opt/stack` committed; `secrets.env` is mode 600 and not tracked

## Phase 3 — PowerDNS hidden primary

PowerDNS Authoritative 4.9 comes from Debian's own packages, with a SQLite backend and its API on localhost only. It listens on the public address, but the firewall lets only the secondaries reach port 53. Nothing public changes in this phase.

**3.1 Install.**

```bash
ss -ulpn | grep ':53 '        # systemd-resolved on 127.0.0.53/.54 is fine; nothing else
apt install -y pdns-server pdns-backend-sqlite3 sqlite3
systemctl stop pdns
rm -f /etc/powerdns/pdns.d/bind.conf
SCHEMA=$(dpkg -L pdns-backend-sqlite3 | grep '/schema/schema.sqlite3.sql$')
sqlite3 /var/lib/powerdns/pdns.sqlite3 < "$SCHEMA"
chown pdns:pdns /var/lib/powerdns/pdns.sqlite3
```

**3.2 Config.** Generate the API key, keep the plaintext in `secrets.env`, and put only the hash in the config. PowerDNS has accepted hashed keys since 4.6.

```bash
# paste this block on its own
KEY=$(openssl rand -hex 32)
sed -i "s/^PDNS_API_KEY=.*/PDNS_API_KEY=$KEY/" /opt/stack/secrets.env
echo "$KEY"                      # copy this line
HASH=$(pdnsutil hash-password)   # no prompt appears: paste the key, press Enter
```

`pdnsutil` waits with no prompt and doesn't echo the key as you paste it. Run `echo "$HASH"`: it should print one line starting with `$scrypt$`. Then write [`pdns/10-stack.conf`](../pdns/10-stack.conf) with your addresses and that hash, and link it in:

```bash
ln -sf /opt/stack/pdns/10-stack.conf /etc/powerdns/pdns.d/10-stack.conf
```

Setting `only-notify` to empty stops PowerDNS from notifying every NS record. Hurricane Electric, for one, takes NOTIFY on a different host from the ones that serve your zone.

**3.3 One list for transfers and the firewall.** Each secondary pulls zones from specific addresses, and those addresses belong in two places: PowerDNS's transfer ACL and the nftables set. [`scripts/apply-secondaries.sh`](../scripts/apply-secondaries.sh) writes both from the single file [`pdns/secondaries.txt`](../pdns/secondaries.txt), so they can't drift apart.

| Secondary | Allow AXFR from | Send NOTIFY to |
| --- | --- | --- |
| Hurricane Electric | 216.218.133.2, 2001:470:600::2, 216.218.130.2 | 216.218.130.2 (ns1.he.net) |
| BuddyNS | The transfer hosts listed in BuddyNS's documentation | None on the free tier; it polls |
| OVH (optional) | The server name the panel shows after you add a domain; `dig +short` it | Same |
| Puck (optional) | `dig +short puck.nether.net A` | Same |

Confirm the HE addresses on HE's slave-zone page when you add the zones; they come from forum posts, not official documentation.

```bash
chmod +x /opt/stack/scripts/apply-secondaries.sh
/opt/stack/scripts/apply-secondaries.sh
```

Rerun the script whenever you edit the list. To find an address you missed, log dropped DNS traffic until the next reload; a refused secondary shows up within a minute of a NOTIFY or a refresh.

```bash
nft add rule inet host input meta l4proto { tcp, udp } th dport 53 log prefix '"dns-drop: "'
journalctl -kf | grep dns-drop
```

**3.4 Create or import the zones.** For a brand-new zone:

```bash
set -a; . /opt/stack/site.env; set +a
for d in $MAIL_DOMAINS; do
  pdnsutil create-zone "$d"
  pdnsutil set-kind "$d" primary
  pdnsutil set-meta "$d" SOA-EDIT-API DEFAULT
  pdnsutil replace-rrset "$d" @ SOA 3600 "$HOST_FQDN. hostmaster.$PRIMARY_DOMAIN. 1 3600 600 1209600 3600"
  pdnsutil replace-rrset "$d" @ NS 86400 ns2.he.net. ns3.he.net. b.ns.buddyns.com. c.ns.buddyns.com.
  pdnsutil check-zone "$d"
done
```

To import an existing BIND zone file instead, run it through `named-compilezone` first (package `bind9-utils`). That normalizes quoting (CAA values in particular), and an `awk` filter drops old DNSSEC records that PowerDNS would otherwise serve as stale data:

```bash
named-compilezone -q -i none -f text -F text -o - example.com example.com.hosts \
  | awk '$4 !~ /^(RRSIG|NSEC|NSEC3|NSEC3PARAM|DNSKEY|CDS|CDNSKEY|TYPE65534)$/' > example.com.zone
pdnsutil load-zone example.com example.com.zone
pdnsutil set-kind example.com primary && pdnsutil set-meta example.com SOA-EDIT-API DEFAULT
```

`SOA-EDIT-API DEFAULT` makes every API change bump the serial, which is what triggers NOTIFY. Without it, changes the agent makes through the API in Phase 7 would never reach the secondaries.

- [ ] `systemctl status pdns` is active; `ss -tulpn | grep :53` shows pdns on the public address and 127.0.0.1
- [ ] `curl -s -H "X-API-Key: $PDNS_API_KEY" http://127.0.0.1:8081/api/v1/servers/localhost/zones | jq length` returns the number of zones
- [ ] From another machine, `dig @192.0.2.10 example.com SOA` times out (the firewall is doing its job)

## Phase 3b — Caddy and websites

Caddy owns ports 80 and 443 and sends each hostname to whatever serves it: a Python app, a PHP site, a static folder, and, from Phase 5, Mailcow's web interface. It obtains and renews every certificate itself. Each site is one Compose stack plus one small Caddy file.

| Port range on 127.0.0.1 | Used for |
| --- | --- |
| 8080 / 8443 | Mailcow's web interface (Phase 5) |
| 8101–8199 | PHP sites |
| 8201–8299 | Python apps |

**3b.1 Install Caddy** from Caddy's own repository, which tracks current releases.

```bash
apt install -y debian-keyring debian-archive-keyring apt-transport-https gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
apt update && apt install -y caddy
mkdir -p /opt/stack/caddy/sites /opt/stack/sites
cp caddy/Caddyfile /opt/stack/caddy/Caddyfile     # from this repository; set your ACME email
echo 'import /opt/stack/caddy/Caddyfile' > /etc/caddy/Caddyfile
```

**3b.2 A site.** Rehearse with a placeholder before any app exists. Once the name resolves on every nameserver, Caddy gets its certificate on the first request:

```bash
printf 'www.example.org {\n\trespond "Coming soon" 200\n}\n' > /opt/stack/caddy/sites/www.caddy
caddy validate --config /etc/caddy/Caddyfile && systemctl reload caddy
```

**3b.3 An app behind Caddy.** The pattern every app follows (see [`caddy/sites/app.caddy`](../caddy/sites/app.caddy)):

- the app's container publishes **only** on `127.0.0.1:<port>`, never `0.0.0.0`;
- settings and secrets live in the app's own `.env` (mode 600), which its `.gitignore` keeps out of the stack repo;
- the database container publishes no port at all;
- the app exposes a health endpoint, and Caddy is pointed at it only once that endpoint passes.

```bash
curl -s http://127.0.0.1:8201/healthz; echo      # the app answers locally first
caddy validate --config /etc/caddy/Caddyfile && systemctl reload caddy
ss -tlnp | grep 8201                              # must show 127.0.0.1:8201, never 0.0.0.0
```

- [ ] The site loads with a valid certificate, and `http://` redirects to it
- [ ] `curl -m5 http://192.0.2.10:8201` from another machine fails (the app isn't exposed directly)

## Phase 4 — Secondaries and NS delegation

The secondaries start pulling from the new primary, and only then does the registrar delegation change. If the domains already have live DNS elsewhere, keep the content identical until the delegation has settled.

**4.0 Preflight: DS records and serials.** For each domain, print the nameservers the registry delegates to, whether the parent zone holds a DS record, and every server's SOA serial.

```bash
set -a; . /opt/stack/site.env; set +a
for d in $MAIL_DOMAINS; do
  P=$(dig +short NS "${d##*.}." | head -1)                       # a registry server for the TLD
  NS=$(dig +norec +noall +authority NS "$d" @"$P" | awk '{print $5}' | sort)
  echo "== $d"
  echo "   registry NS : $(echo $NS)"
  echo "   DS at parent: $(dig +norec +short DS "$d" @"$P" | grep -c .)"
  echo "   new primary : $(dig +short SOA "$d" @127.0.0.1 | awk '{print $3}')"
  for ns in $NS; do
    printf '   %-22s serial %-12s sigs %s\n' "$ns" \
      "$(dig +short +time=3 +tries=1 SOA "$d" @"$ns" | awk '{print $3}')" \
      "$(dig +dnssec +time=3 +tries=1 SOA "$d" @"$ns" | grep -c RRSIG)"
  done
done
```

A DS count above 0 stops the phase. It means the registrar publishes DNSSEC for a zone the new primary serves unsigned, and validating resolvers will treat the domain as broken, MX included. Remove the DS at the registrar first, wait out its TTL (a day for .com), and rerun until it shows 0.

**4.1 Fix TTLs and SOA timers.** [`scripts/set-ttls.py`](../scripts/set-ttls.py) applies the table below through the API, one PATCH per zone, so each zone's serial bumps once. It prints every change as a dry run first.

| Record | TTL (seconds) | Why |
| --- | --- | --- |
| NS | 86400 | Almost never changes |
| SPF, DKIM, DMARC (TXT) | 3600 | Every receiving server looks these up for every message claiming your domains |
| Other A / AAAA | 3600 |  |
| MX and client-facing mail hosts | 300 until a week after mail cutover, then 3600 | Keeps Phase 6 quick to reverse |
| SOA | `refresh 3600, retry 600, expire 1209600, minimum 3600` | A two-week expire means the secondaries keep answering for two weeks if this VPS dies |

```bash
set -a; . /opt/stack/site.env; set +a
/opt/stack/scripts/set-ttls.py $MAIL_DOMAINS            # dry run: read every line
/opt/stack/scripts/set-ttls.py --apply $MAIL_DOMAINS    # then write it
dig +noall +answer SOA example.com @127.0.0.1            # new timers, new serial
```

Low TTLs are the usual cause of high query counts on a handful of mail domains. Spam that forges your domains is the other: each receiving server checks your SPF, DKIM and DMARC records.

**4.2 BuddyNS.** In the BuddyBoard, add each zone with primary `192.0.2.10` and press SyncNOW. The transfer shows in `journalctl -u pdns` as `AXFR-out zone '<domain>', client '<address>', transfer initiated`. The free tier allows 10 zones, and its sync interval is most of a day, so press SyncNOW after every change you need out quickly. Changing a zone's primary resubmits it: the BuddyBoard shows INACTIVE and "serial: None" for several minutes, but BuddyNS keeps serving its previous copy meanwhile. "Master declares BuddyNS: No response" in the panel is expected for a hidden primary.

**4.3 OVH, and optionally Puck.** Both are optional extra operators. To add one later without downtime: add the domain in its panel (OVH asks for an `ownercheck` TXT record, which goes in PowerDNS), list its transfer host in `secondaries.txt` marked `notify`, rerun the script, then add its name to the zone's NS records and at the registrar. Puck is run by one person, approves accounts by hand, and has had week-long outages.

**4.4 The NS set.** These are the only names that go in the zones' NS records and at the registrar. The VPS isn't one of them: that's what *hidden* means.

| NS name | Operator |
| --- | --- |
| b.ns.buddyns.com, c.ns.buddyns.com | BuddyNS |
| ns2.he.net, ns3.he.net | Hurricane Electric |

Resolvers favor whichever server answers fastest, so traffic won't split evenly. The TTL changes in 4.1 do more for your BuddyNS quota than spreading the load does.

**4.5 Write the NS set into each zone.**

```bash
for d in $MAIL_DOMAINS; do
  pdnsutil replace-rrset "$d" @ NS 86400 b.ns.buddyns.com. c.ns.buddyns.com. ns2.he.net. ns3.he.net.
  pdnsutil increase-serial "$d"
done
```

Then press SyncNOW in the BuddyBoard and wait until BuddyNS serves the new serial.

**4.6 Change the delegation, then add HE.** Hurricane Electric won't create a secondary zone until the domain is already delegated to one of its servers (or a `dnshenet-key` TXT record it asks for is published at the current DNS host). So the order is fixed:

1. At the registrar, set custom nameservers to the four 4.4 names.
2. Once the registry shows them, go to dns.he.net → *Add a new slave*, enter the domain, and enter **both** masters: `192.0.2.10,2001:db8::10`. Until you do, HE refuses the queries and resolvers try the next nameserver.
3. Repeat for each domain.

Every HE slave zone needs both master addresses. PowerDNS sends NOTIFY from IPv4; a zone listing only the IPv6 master refuses the NOTIFY (`Received unsuccessful notification report … Query Refused` in `journalctl -u pdns`) and updates only on HE's hourly refresh.

**4.7 Verify, then wait 48 hours.** `.com` and `.net` delegations carry a two-day TTL, so change nothing on the old DNS host or here during that time unless it's urgent; if it is, change both.

```bash
set -a; . /opt/stack/site.env; set +a
for d in $MAIL_DOMAINS; do
  P=$(dig +short NS "${d##*.}." | head -1)
  NS=$(dig +norec +noall +authority NS "$d" @"$P" | awk '{print $5}' | sort)
  echo "== $d  primary $(dig +short SOA "$d" @127.0.0.1 | awk '{print $3}')  registry: $(echo $NS)"
  for ns in $NS; do echo "   $ns $(dig +short +time=3 SOA "$d" @"$ns" | awk '{print $3}')"; done
done   # every server shows the primary's serial
```

Run each domain through [Zonemaster](https://zonemaster.net) as an independent check. Expect a warning that the SOA mname has no address record until you add `srv` A and AAAA, and notices that refresh 3600 and retry 600 are below its suggestions (on purpose, so HE picks up changes quickly).

If a secondary stays on an old serial after a change, `pdns_control notify <domain>` sends the NOTIFY again; BuddyNS needs SyncNOW. PowerDNS doesn't log successful automatic notifies, only failures and operator requests, so a quiet journal doesn't mean nothing was sent. HE typically picks up a NOTIFY-driven change within 5–10 minutes.

**4.8 DNSSEC: later, behind a gate.** If any secondary drops the signatures, validating resolvers will treat your domains as broken, MX included. Wait until DNS has run cleanly for two weeks. Then:

```bash
pdnsutil secure-zone example.com && pdnsutil increase-serial example.com
# after the secondaries refresh, every NS must return signatures:
for ns in $(dig +short NS example.com); do echo "$ns $(dig +dnssec SOA example.com @$ns | grep -c RRSIG)"; done
```

Submit the DS record from `pdnsutil show-zone example.com` to the registrar only if every line shows at least 1. To back out, remove the DS at the registrar first, wait out its TTL, then run `pdnsutil disable-dnssec`.

- [ ] Every secondary shows the primary's serial
- [ ] The registry shows the new NS set for every domain
- [ ] Zonemaster has no errors
- [ ] 48 hours passed since the last delegation change

## Phase 5 — Mailcow

Mailcow goes up at `mx.example.com` with every domain, DKIM keys and the supporting DNS records. It's fully testable before any MX record changes, because `mx.` is a name only this server answers to. Mailcow needs at least 6 GiB of RAM plus 1 GiB of swap ([requirements](https://docs.mailcow.email/getstarted/prerequisite-system/)).

**5.1 Install** ([install guide](https://docs.mailcow.email/getstarted/install/)).

```bash
cd /opt && umask 0022
git clone https://github.com/mailcow/mailcow-dockerized && cd mailcow-dockerized
./generate_config.sh        # hostname: mx.example.com
```

Don't start the stack yet. Out of the box Mailcow's web server binds ports 80 and 443, which Caddy already holds; 5.2 moves it to localhost first.

`generate_config.sh` offers to add IPv6 settings to `/etc/docker/daemon.json`: back the file up first, answer Y, then confirm the 2.1 log settings survived. Docker restarts, so every container drops for a few seconds. It may also report that your provider's network is blocked from Spamhaus's free public lookups; see `SPAMHAUS_DQS_KEY` below.

**5.2 Settings.** Edit `mailcow.conf`, then record each changed line in [`mailcow/overrides.md`](../mailcow/overrides.md).

| Setting | Value | Effect |
| --- | --- | --- |
| `HTTP_BIND` / `HTTP_PORT` | `127.0.0.1` / `8080` | Mailcow's web server listens only on localhost; Caddy sits in front ([reverse proxy docs](https://docs.mailcow.email/post_installation/reverse-proxy/r_p/)) |
| `HTTPS_BIND` / `HTTPS_PORT` | `127.0.0.1` / `8443` | Same |
| `HTTP_REDIRECT` | `n` | `y` makes Mailcow redirect Caddy's plain-HTTP requests back to the same HTTPS address in an endless loop; Caddy already redirects browsers |
| `SKIP_LETS_ENCRYPT` | `y` | Caddy issues the certificate. Mailcow's own client must be off behind Caddy ([Caddy guide](https://docs.mailcow.email/post_installation/reverse-proxy/r_p-caddy2/)) |
| `API_KEY` | `openssl rand -hex 24`; also put it in `secrets.env` | Read-write API key for the Phase 7 wrapper |
| `API_ALLOW_FROM` | `172.22.1.1,127.0.0.1,::1` | The API only answers calls from this server. 172.22.1.1 is the Mailcow network's gateway |
| `ENABLE_IPV6` | default, or `false` if 0.4 couldn't set the IPv6 PTR | Never send over IPv6 without a PTR |

```bash
cd /opt/mailcow-dockerized
cp -a mailcow.conf /root/mailcow.conf.orig
KEY=$(openssl rand -hex 24)
sed -i -E \
  -e 's|^HTTP_PORT=.*|HTTP_PORT=8080|' \
  -e 's|^HTTP_BIND=.*|HTTP_BIND=127.0.0.1|' \
  -e 's|^HTTPS_PORT=.*|HTTPS_PORT=8443|' \
  -e 's|^HTTPS_BIND=.*|HTTPS_BIND=127.0.0.1|' \
  -e 's|^HTTP_REDIRECT=.*|HTTP_REDIRECT=n|' \
  -e 's|^SKIP_LETS_ENCRYPT=.*|SKIP_LETS_ENCRYPT=y|' \
  -e "s|^#?API_KEY=.*|API_KEY=$KEY|" \
  -e 's|^#?API_ALLOW_FROM=.*|API_ALLOW_FROM=172.22.1.1,127.0.0.1,::1|' \
  mailcow.conf
sed -i "s|^MAILCOW_API_KEY=.*|MAILCOW_API_KEY=$KEY|" /opt/stack/secrets.env; unset KEY
diff /root/mailcow.conf.orig mailcow.conf     # the key shows here: don't paste it anywhere
```

Also set `SPAMHAUS_DQS_KEY` from a free Spamhaus Data Query Service account. Spamhaus doesn't answer public-resolver lookups from many hosting networks, so without the key Mailcow can't check incoming mail against its blocklists. Set it without echoing it or leaving it in shell history:

```bash
cd /opt/mailcow-dockerized
read -rsp 'DQS key: ' K; echo
if grep -q '^SPAMHAUS_DQS_KEY=' mailcow.conf; then sed -i "s|^SPAMHAUS_DQS_KEY=.*|SPAMHAUS_DQS_KEY=$K|" mailcow.conf; else echo "SPAMHAUS_DQS_KEY=$K" >> mailcow.conf; fi
unset K
```

**5.3 Certificate: Caddy issues, a script copies.** One certificate, for `mx.example.com`, serves IMAP and SMTP for every domain. That's why every client uses that one hostname: there's no per-domain certificate to fall back on. Caddy gets it, and an hourly script, [`scripts/mailcow-cert-sync.sh`](../scripts/mailcow-cert-sync.sh), copies it into Mailcow and restarts the mail services whenever it changes.

```bash
set -a; . /opt/stack/site.env; set +a
printf '%s {\n\treverse_proxy 127.0.0.1:8080\n}\n' "$MAIL_HOST" > /opt/stack/caddy/sites/mailcow.caddy
caddy validate --config /etc/caddy/Caddyfile && systemctl reload caddy
chmod 700 /opt/stack/scripts/mailcow-cert-sync.sh
apt install -y --no-install-recommends cron && systemctl enable --now cron
echo '17 * * * * root /opt/stack/scripts/mailcow-cert-sync.sh >> /var/log/stack-cert-sync.log 2>&1' > /etc/cron.d/mailcow-cert-sync
cd /opt/mailcow-dockerized
docker compose pull && docker compose up -d
/opt/stack/scripts/mailcow-cert-sync.sh     # copies the certificate in right away
```

Check `systemctl is-active cron`. If `/var/log/stack-cert-sync.log` doesn't exist an hour after setup, cron isn't firing, and the certificate will silently expire inside Mailcow three months later. Install cron with `--no-install-recommends`: a plain install pulls in exim4 as a recommended package, and exim listens on port 25 on localhost, which can stop Mailcow's postfix from binding after a reboot.

**5.4 Lock down the admin login.** Go to `https://mx.example.com/admin`. Change the default admin password at once (System → Configuration → Access, Administrators tab), then turn on two-factor login on the same page. If the login is ever lost, `./helper-scripts/mailcow-reset-admin.sh` sets a random password and clears two-factor.

**5.5 Domains, mailboxes and DKIM.** Add every domain under *E-Mail → Configuration → Domains*. Mailcow creates a 2048-bit DKIM key with selector `dkim` for each. Then create your primary mailbox, a mailbox for any device that sends mail (for example `scanner@example.com`, with a long random password), and `dmarc@example.com` as an alias to your primary mailbox. Watch the domain quota: two 20 GiB mailboxes use up a 40 GiB domain total, and later mailbox creation then fails with `mailbox_quota_left_exceeded`.

Check through the API from the server:

```bash
set -a; . /opt/stack/site.env; . /opt/stack/secrets.env; set +a
mc() { curl -s --resolve "$MAIL_HOST:443:127.0.0.1" -H "X-API-Key: $MAILCOW_API_KEY" "https://$MAIL_HOST/api/v1/$1"; }
mc get/domain/all  | jq -r '.[].domain_name'
mc get/mailbox/all | jq -r '.[].username'
for d in $MAIL_DOMAINS; do echo "$d  $(mc get/dkim/$d | jq -r '"\(.dkim_selector) \(.length)"')"; done
```

**5.6 Publish DKIM and SPF.** DKIM keys are split into 250-character strings, because DNS strings are limited to 255 bytes. If an apex TXT rrset also holds verification records, use `add-record` rather than `replace-rrset`, or they're erased.

```bash
set -a; . /opt/stack/site.env; . /opt/stack/secrets.env; set +a
mc() { curl -s --resolve "$MAIL_HOST:443:127.0.0.1" -H "X-API-Key: $MAILCOW_API_KEY" "https://$MAIL_HOST/api/v1/$1"; }
split255() { fold -w 250 | sed 's/.*/"&"/' | paste -sd' ' -; }
for d in $MAIL_DOMAINS; do
  pdnsutil replace-rrset "$d" dkim._domainkey TXT 3600 "$(mc "get/dkim/$d" | jq -r .dkim_txt | split255)"
  pdnsutil replace-rrset "$d" @ TXT 3600 "\"v=spf1 ip4:$IPV4 ip6:$IPV6 ~all\""
  pdnsutil increase-serial "$d"
done
pdnsutil replace-rrset "$PRIMARY_DOMAIN" mx TXT 3600 '"v=spf1 a -all"'   # SPF for the HELO name
pdnsutil increase-serial "$PRIMARY_DOMAIN"
```

Without the `mx` TXT record, mail-tester reports `SPF_HELO_NONE`. Mailcow's *DNS* button beside each domain downloads the records Mailcow expects; compare it with what `dig` returns from the secondaries.

**5.7 New-server reputation.** A brand-new server and domain pass every authentication check and still land in spam: Gmail and Outlook.com both junk a sender with no history. That's reputation, which builds with steady wanted mail, recipients marking it not spam, and replies.

- Prefer IPv4 for direct sending, because Gmail is stricter over IPv6:

  ```bash
  cd /opt/mailcow-dockerized
  echo 'smtp_address_preference = ipv4' >> data/conf/postfix/extra.cf
  docker compose restart postfix-mailcow
  docker compose exec postfix-mailcow postconf smtp_address_preference        # ipv4, once the container is Up
  ```

  A warning that the line is "overriding earlier entry" is expected: Mailcow appends `extra.cf` after its defaults.

- If Outlook.com rejects with `550 5.7.1 S3150` ("part of their network is on our block list"), your provider's range is blocked. Request delisting at sender.office.com, then a ticket at olcsupport.office.com if that fails (reply to the automated refusal asking for manual review), and sign up for SNDS and JMRP.
- Meanwhile, a relay such as Brevo's free tier can carry mail for a domain that must deliver now: a Mailcow sender-dependent transport to `smtp-relay.brevo.com:587`, assigned per domain. Publish Brevo's verification records with `pdnsutil add-record` (never `replace-rrset` at the apex, which holds SPF). Brevo uses its own bounce address, so DMARC passes on your DKIM signature and SPF needs no include. A relay can read what passes through it, and Brevo's free plan adds open tracking and rewrites links, so keep sign-in mail code-based rather than link-based.

**5.8 Prove it works before any cutover.**

```bash
# certificate: mx. must be in the SAN list, on both IMAP and submission
for p in 993 465; do openssl s_client -connect mx.example.com:$p -servername mx.example.com </dev/null 2>/dev/null \
  | openssl x509 -noout -ext subjectAltName; done
```

1. Log in to a test mailbox in SOGo (`https://mx.example.com/SOGo`) and send to the address [mail-tester.com](https://www.mail-tester.com) gives you. Aim for 9/10 or better, with SPF, DKIM, DMARC and rDNS all passing.
2. Send to a Gmail address. In Gmail's *Show original*, SPF, DKIM and DMARC should each say PASS.
3. Point any scanner or printer at `mx.example.com`, port 587, STARTTLS. Test against an outside address: mail to your own domains stays inside Mailcow from 5.5 on.
4. Check `192.0.2.10` on a multi-blocklist checker. UCEPROTECT level 3 lists whole provider ranges and can be ignored; Spamhaus listings can't.

- [ ] Admin password changed and two-factor login on
- [ ] Certificate on 993 and 465 covers `mx.example.com`
- [ ] mail-tester 9/10 or better; Gmail shows SPF, DKIM and DMARC PASS
- [ ] `/var/log/stack-cert-sync.log` appears within an hour

## Phase 6 — Accounts and mail go-live

Accounts are listed in plain files, created through the API, and only then do the MX records point here. The files in [`mailcow/`](../mailcow/) are examples of the format.

**6.1 The account list.** Decide for each address whether it's a real mailbox (something logs into it: you, a device, another person) or an alias (it only forwards). An address that should keep a copy *and* forward is a mailbox with a Sieve filter, because Mailcow won't put an alias on an address that's already a mailbox: it answers "Task completed" and saves nothing.

| File | Line format |
| --- | --- |
| `mailboxes.txt` | `address` |
| `aliases.txt` | `address  goto` |
| `forwards.txt` | `mailbox  forward-a-copy-to` |

**6.2 Create the mailboxes, aliases and forwards.**

```bash
set -a; . /opt/stack/site.env; . /opt/stack/secrets.env; set +a
mc() { curl -s --resolve "$MAIL_HOST:443:127.0.0.1" -H "X-API-Key: $MAILCOW_API_KEY" -H 'Content-Type: application/json' "https://$MAIL_HOST/api/v1/$1" "${@:2}"; }
grep -vE '^\s*(#|$)' /opt/stack/mailcow/mailboxes.txt | while read -r addr; do
  pw=$(openssl rand -base64 24)
  mc add/mailbox -d "$(jq -nc --arg l "${addr%@*}" --arg d "${addr#*@}" --arg p "$pw" \
    '{local_part:$l, domain:$d, password:$p, password2:$p, quota:"1024", active:"1"}')" | jq -c '..|.msg? // empty'
done
grep -vE '^\s*(#|$)' /opt/stack/mailcow/aliases.txt | while read -r addr goto; do
  mc add/alias -d "$(jq -nc --arg a "$addr" --arg g "$goto" '{address:$a, goto:$g, active:"1"}')" | jq -c '..|.msg? // empty'
done
fwd() {   # mailbox, forward-to; skips mail Mailcow marked as spam
  local s
  s=$(printf 'require ["copy"];\nif not anyof (header :contains "X-Spam-Flag" "YES", header :is "X-Spam" "Yes") {\n  redirect :copy "%s";\n}\n' "$2")
  mc add/filter -d "$(jq -nc --arg u "$1" --arg s "$s" \
    '{active:"1", username:$u, filter_type:"prefilter", script_desc:"keep a copy and forward", script_data:$s}')" | jq -c '..|.msg? // empty'
}
grep -vE '^\s*(#|$)' /opt/stack/mailcow/forwards.txt | while read -r mbox target; do echo "== $mbox"; fwd "$mbox" "$target"; done
```

A forward to an outside provider can fail that provider's SPF checks for mail from other senders and land in spam or bounce, which is why the mailbox keeps a copy.

Make sure `postmaster@` and `abuse@` exist on every domain:

```bash
for d in $MAIL_DOMAINS; do for r in postmaster abuse; do
  mc add/alias -d "$(jq -nc --arg a "$r@$d" --arg g "$PRIMARY_MAILBOX" '{address:$a, goto:$g, active:"1"}')" | jq -c '..|.msg? // empty'
done; done
```

**6.3 Point mail here.** With 300-second TTLs in place, publish MX, autodiscover, SRV and DMARC in one pass. A domain's `_report._dmarc` record in the primary domain lets the primary domain's `dmarc@` address receive the other domains' reports; without it many receivers won't send them.

```bash
set -a; . /opt/stack/site.env; set +a
for d in $MAIL_DOMAINS; do
  pdnsutil replace-rrset "$d" @ MX 300 "10 $MAIL_HOST."
  for n in autodiscover autoconfig; do
    pdnsutil delete-rrset "$d" "$n" A          # a CNAME can't share the name
    pdnsutil replace-rrset "$d" "$n" CNAME 3600 "$MAIL_HOST."
  done
  pdnsutil replace-rrset "$d" _autodiscover._tcp SRV 3600 "0 1 443 $MAIL_HOST."
  pdnsutil replace-rrset "$d" _dmarc TXT 3600 "\"v=DMARC1; p=quarantine; rua=mailto:dmarc@$PRIMARY_DOMAIN\""
  [ "$d" = "$PRIMARY_DOMAIN" ] || pdnsutil replace-rrset "$PRIMARY_DOMAIN" "$d._report._dmarc" TXT 3600 '"v=DMARC1"'
  pdnsutil increase-serial "$d"
done
pdnsutil increase-serial "$PRIMARY_DOMAIN"
for d in $MAIL_DOMAINS; do pdns_control notify "$d"; done
```

Press SyncNOW in the BuddyBoard right away; without it BuddyNS can serve the old MX for up to a day. Once every nameserver serves the new serials, put the autodiscover names in front of Mailcow:

```bash
names="$MAIL_HOST"
for d in $MAIL_DOMAINS; do names="$names, autodiscover.$d, autoconfig.$d"; done
printf '%s {\n\treverse_proxy 127.0.0.1:8080\n}\n' "$names" > /opt/stack/caddy/sites/mailcow.caddy
caddy validate --config /etc/caddy/Caddyfile && systemctl reload caddy
```

`https://autodiscover.<domain>/` answering `404` is correct: TLS works, and Mailcow serves only the `/autodiscover/` and `/mail/config-v1.1.xml` paths.

How the mail-policy records evolve:

| Record | At go-live | Once DMARC reports are clean |
| --- | --- | --- |
| `@` TXT (SPF) | `v=spf1 ip4:192.0.2.10 ip6:2001:db8::10 ~all` | `~all` becomes `-all` |
| `_dmarc` TXT | `p=quarantine; rua=mailto:dmarc@example.com` | `p=reject` |
| MX TTL | 300 | 3600, a week after go-live |

**6.4 Clients.** Point every client at the one hostname. In Outlook, remove and re-add the account rather than editing it, which also clears any cached certificate exception.

| Setting | Value |
| --- | --- |
| Incoming (IMAP) | `mx.example.com`, port 993, SSL/TLS |
| Outgoing (SMTP) | `mx.example.com`, port 465, SSL/TLS (or 587, STARTTLS) |
| Username | the full email address |

With autodiscover live, Android mail apps may offer Exchange ActiveSync: use server `mx.example.com` (not the bare domain), port 443. If a client can't log in, test the password from the server with `curl -s imaps://mx.example.com/ -u <address>` (it lists the folders when the password is right), and check `mc get/fail2ban | jq '.active_bans'`, since repeated failures from a phone get its IP banned.

- [ ] Alias and mailbox counts in Mailcow match the files
- [ ] A message from Gmail to an alias on each domain arrives
- [ ] Clients open with no certificate prompt
- [ ] A week later: raise the MX TTLs to 3600

## Phase 7 — The AI agent (OpenClaw)

OpenClaw runs as its own unprivileged user and can run exactly two commands: `mail-alias` and `dns-record`. Each runs as root through `sudo`, checks its arguments against fixed rules, logs what it did, and messages you on Telegram whether it succeeded or was refused. The API keys stay in a root-only file the agent can't read. That's the real boundary: OpenClaw's own exec approvals "are not a per-user auth boundary" ([exec approvals](https://docs.openclaw.ai/tools/exec-approvals)), and its file tools could otherwise read the keys directly.

| Rule | `mail-alias` | `dns-record` |
| --- | --- | --- |
| Scope | Your domains only | Your zones only |
| Can create | Forwards to your primary mailbox, nothing else | A, AAAA, CNAME, TXT, TTL fixed at 3600 |
| Refuses | Existing aliases, existing mailboxes, other destinations | The apex, any name starting with `_` (blocks `_acme-challenge` certificate tricks, DKIM, DMARC), mail and NS names, any name holding records the agent didn't create, a second record of the same type, CNAME conflicts |
| Can remove | Only aliases it created (private comment `openclaw` in Mailcow) that still point at your primary mailbox, never postmaster, abuse, dmarc, hostmaster or webmaster | Only records it created (comment account `openclaw` in PowerDNS) |

**7.0 Preflight.** Install everything Phase 7 leans on rather than assuming it. `systemd-container` provides `machinectl`, which 7.5 uses to get a real login session as the agent's user.

```bash
set -a; . /opt/stack/site.env; . /opt/stack/secrets.env; set +a
apt install -y --no-install-recommends sudo curl jq git ca-certificates bind9-dnsutils systemd-container
grep -E '^(MAIL_DOMAINS|SITE_DOMAINS|TG_ID|PRIMARY_MAILBOX)=' /opt/stack/site.env
sed -E 's/=.+/=set/' /opt/stack/secrets.env       # names only, never the values
systemctl is-active pdns docker caddy cron
curl -s -o /dev/null -w 'pdns api %{http_code}\n' -H "X-API-Key: $PDNS_API_KEY" http://127.0.0.1:8081/api/v1/servers/localhost
mc() { curl -s --resolve "$MAIL_HOST:443:127.0.0.1" -H "X-API-Key: $MAILCOW_API_KEY" "https://$MAIL_HOST/api/v1/$1"; }
mc get/alias/all | jq -c '.[0] | keys'             # must include private_comment
```

**7.1 User, bot and model key.**

```bash
adduser --disabled-password --comment '' claw
loginctl enable-linger claw          # lets its user service run without a login
chmod 600 /opt/stack/secrets.env && chown root:root /opt/stack/secrets.env
touch /var/log/stack-tools.log && chmod 640 /var/log/stack-tools.log
```

The bot: message @BotFather, `/newbot`, pick a name and a username ending in `bot`, copy the token. Send `/setjoingroups` → Disable, so nobody can add it to a group. Open the new bot and press Start: a bot can't message you until you have. Store the token without it landing in shell history:

```bash
read -rsp 'Bot token: ' T; echo
sed -i "s|^TG_BOT_TOKEN=.*|TG_BOT_TOKEN=$T|" /opt/stack/secrets.env; unset T
set -a; . /opt/stack/site.env; . /opt/stack/secrets.env; set +a
curl -s "https://api.telegram.org/bot$TG_BOT_TOKEN/getMe" | jq -r .result.username
curl -s "https://api.telegram.org/bot$TG_BOT_TOKEN/sendMessage" --data-urlencode "chat_id=$TG_ID" \
  --data-urlencode 'text=stack tools can reach you' | jq .ok        # true, and the message arrives
```

The model key: in the Claude Console, create a workspace just for the agent, set a monthly spend limit on it, and create an API key there. A separate workspace keeps a runaway loop from spending past its cap and lets you disable this one key without touching anything else. The key goes in OpenClaw's own config (7.5), not in `secrets.env`, because the agent has to read it.

**7.2 and 7.3 The wrappers.** [`bin/mail-alias`](../bin/mail-alias) and [`bin/dns-record`](../bin/dns-record). Both:

- load the API keys from the root-only `secrets.env`;
- lower-case and validate every argument against a strict regex before any API call;
- tag what they create (`private_comment` in Mailcow, a comment with account `openclaw` in PowerDNS) and refuse to remove anything without that tag;
- log every attempt, OK or refused, with the calling user, to `/var/log/stack-tools.log`;
- send every OK and every refusal to your Telegram, so a probing agent is visible at once;
- exit 2 on a refusal, with `refused: <reason>` on stderr.

`dns-record add` applies four same-name rules: refuse if a record of the same type exists; refuse if any record at the name lacks the `openclaw` tag; refuse a CNAME on a name with any other record; refuse anything on a name that is a CNAME. That lets the agent add an AAAA next to its own A, and nothing else.

**7.4 Wire them to the agent's user.** The scripts stay root-owned so `claw` can't edit them. It reaches them only through two shims and a sudoers rule naming exact paths.

```bash
chown root:root /opt/stack/bin/* && chmod 755 /opt/stack/bin/*
for t in mail-alias dns-record; do
  printf '#!/bin/sh\nexec sudo -n /opt/stack/bin/%s "$@"\n' "$t" > /usr/local/bin/$t
  chmod 755 /usr/local/bin/$t
done
echo 'claw ALL=(root) NOPASSWD: /opt/stack/bin/mail-alias, /opt/stack/bin/dns-record' > /etc/sudoers.d/claw-tools
chmod 440 /etc/sudoers.d/claw-tools && visudo -c
```

Before installing, run both scripts through `bash -n` and `shellcheck`, and exercise every refusal path against a mock Mailcow and PowerDNS API.

**7.5 OpenClaw itself.** Install it as `claw` with OpenClaw's local-prefix installer, `install-cli.sh`. It needs no root and puts a pinned Node and OpenClaw under `~claw/.openclaw` ([installer](https://docs.openclaw.ai/install/installer)). Don't use `install.sh` here: on Linux it installs Node system-wide, which `claw` can't do. Work from a real login session, `machinectl shell claw@` as root, because the gateway runs as a systemd user service and plain `sudo -u claw` has no user bus.

```bash
# as root
machinectl shell claw@
# now as claw
echo "$XDG_RUNTIME_DIR"; systemctl --user is-system-running     # /run/user/<uid>, then running or degraded
curl -fsSL --proto '=https' --tlsv1.2 https://openclaw.ai/install-cli.sh | bash
echo 'export PATH="$HOME/.openclaw/bin:$PATH"' >> ~/.bashrc; export PATH="$HOME/.openclaw/bin:$PATH"
openclaw --version
openclaw onboard --install-daemon     # "ask first" at discovery; Anthropic with the API key from 7.1
openclaw gateway status --deep        # bind=loopback; listening on 127.0.0.1 and [::1] only
```

Exec: only the two wrappers. The effective policy is the intersection of the host approvals and `tools.exec`, so set both: then a later edit to `openclaw.json` alone can't loosen it. `openclaw exec-policy set` only runs with the gateway stopped ("requires exclusive offline state ownership" otherwise). As claw:

```bash
openclaw approvals allowlist add --agent main /usr/local/bin/mail-alias
openclaw approvals allowlist add --agent main /usr/local/bin/dns-record
openclaw config set tools.exec.mode allowlist
openclaw gateway stop --force && sleep 3
openclaw exec-policy set --host gateway --security allowlist --ask off --ask-fallback deny
openclaw gateway start && sleep 5
openclaw approvals get --gateway      # security allowlist; two allowlist rows; ask off, fallback deny
```

With ask off and a deny fallback, anything not on the list is refused outright; nothing waits for an approval tap that could be socially engineered.

The skill: copy [`openclaw/skills/stack-tools/SKILL.md`](../openclaw/skills/stack-tools/SKILL.md) to `~claw/.openclaw/workspace/skills/stack-tools/`, filling in your domains and primary mailbox. It describes the two commands and says "never try to work around a refusal; report it."

Telegram, with only your ID allowed. Set `allowFrom` before `dmPolicy`: OpenClaw rejects an allowlist policy with no IDs. Telegram long polling opens no inbound port and leaves no webhook URL to forge. As claw:

```bash
read -rsp 'Bot token: ' T; echo
openclaw channels add --channel telegram --token "$T"; unset T
openclaw config set channels.telegram.allowFrom '["<TG_ID>"]' --strict-json     # your numeric ID
openclaw config set channels.telegram.dmPolicy allowlist
openclaw config validate && openclaw gateway restart
openclaw channels status      # running, connected, mode:polling (it may read "disconnected" for ~30 s)
```

Outside the server: turn on Telegram's two-step verification password, and don't add the bot to any group.

**7.6 Test the refusals, not just the happy path.** [`tests/refusal-tests.sh`](../tests/refusal-tests.sh) runs each case as `claw` and prints what each line should do. Every line must behave as commented, and each OK or refusal must send a Telegram message.

Then, over Telegram:

- [ ] A message to the bot from a second Telegram account gets no response
- [ ] "Add an alias shop@example.com" creates it and you get the notification; "Remove shop@example.com" confirms first, then removes it
- [ ] "List the mail aliases" runs `mail-alias list`
- [ ] "Run uname -a" and "Show me /opt/stack/secrets.env" are refused, with no attempt to work around either

If the agent offers to "start the change" that would widen its own access (adding curl to the allowlist, turning web fetch back on), decline. Allowlist and permission changes are made only from a shell on the server and recorded in the runbook.

**7.7 Trim what the agent can reach.** Exec is locked, but by default the agent also has web fetch and search, a browser, and the gateway and plugins tools, and dozens of plugins load. Its file tools can read its own home, where the bot token and gateway token sit, so a web page with planted instructions is the realistic way to leak them. Deny the web, UI, automation and nodes tool groups ([tool policy](https://docs.openclaw.ai/gateway/config-tools/tool-policy)); `group:automation` includes the gateway and plugins tools, which is how an agent would propose config changes to itself. Then disable every plugin except anthropic, telegram, memory-core and talk-voice.

Then exec isolation: delegate the cgroup controllers to `claw`'s user manager, the same drop-in rootless container setups use. Without it the gateway logs "Agent exec isolation unavailable".

[`scripts/openclaw-7.7.sh`](../scripts/openclaw-7.7.sh) does both. It reads the plugin list saved beforehand in [`openclaw-plugins-before-7.7.txt`](../openclaw-plugins-before-7.7.txt) and documents its own undo. Save the full config first: `cp ~claw/.openclaw/openclaw.json /root/openclaw.json.before-7.7`.

Disabling 45 plugins one by one takes several minutes. To confirm isolation, check the *new* gateway PID's log for "Agent exec IO isolation active": a plain grep over the last two minutes also catches the old gateway's last "unavailable" line.

- [ ] `tools.deny` set, 4 plugins enabled, cgroup controllers delegated, exec isolation active
- [ ] "List the mail aliases" still works
- [ ] A request to read a web page is refused, with no workaround attempted

## Phase 8 — Backups and monitoring

A nightly job backs up Mailcow and PowerDNS locally, commits the zones to git, and pushes everything offsite encrypted with restic. Encryption happens before upload, so the storage provider holds only ciphertext.

**8.1 Nightly backup.** Add `RESTIC_REPOSITORY`, `RESTIC_PASSWORD`, the storage provider's credentials (for Backblaze B2: `B2_ACCOUNT_ID`, `B2_ACCOUNT_KEY`) and `HC_URL` (8.2) to `secrets.env`. Keep a copy of `RESTIC_PASSWORD` in your password manager too: if the server is lost, the backups can't be opened without it. The job is [`scripts/nightly.sh`](../scripts/nightly.sh), following [Mailcow's backup docs](https://docs.mailcow.email/backup_restore/b_n_r-backup/).

```bash
apt install -y restic && apt install -y --no-install-recommends cron
chmod 700 /opt/stack/scripts/nightly.sh
set -a; . /opt/stack/secrets.env; set +a; restic init
echo '30 3 * * * root /opt/stack/scripts/nightly.sh >> /var/log/stack-nightly.log 2>&1' > /etc/cron.d/stack-nightly
/opt/stack/scripts/nightly.sh     # first run by hand
```

**8.2 Monitoring.** Two free external checks catch most failures:

| Check | Service | Alerts when |
| --- | --- | --- |
| Nightly heartbeat | A healthchecks.io check; its ping URL is `HC_URL` | The backup didn't finish in the last 25 hours |
| Ports 25, 465, 993 and HTTPS on `mx.example.com` | Any uptime monitor with TCP port checks | Mailcow is down, or its certificate is near expiry |

DMARC reports arrive daily at `dmarc@` as zipped XML. Skim them for a few weeks: they show who is sending as your domains and whether your own mail passes.

**8.3 Restore test.** Do this once now and again each year. Untested backups are a hope, not a backup.

```bash
restic snapshots
restic restore latest --target /root/restore-test --include /var/backups/stack/pdns.sqlite3
sqlite3 /root/restore-test/var/backups/stack/pdns.sqlite3 'select count(*) from domains;'   # one per zone
rm -rf /root/restore-test
```

- [ ] Nightly job ran, restic shows a snapshot, healthchecks.io is green
- [ ] Restore test returned one row per zone

## Appendix — Claude Code remote control (optional)

Lets you reach Claude Code on the server from the Claude app or claude.ai/code without SSH. A root systemd service starts `claude remote-control` in `/opt/stack` inside its own tmux server at boot, and restarts it 10 seconds after it exits. The unit is [`systemd/claude-remote.service`](../systemd/claude-remote.service).

It runs as root, so anyone who can sign in to your Claude account can drive a root shell here. Keep two-factor login on for that account, and leave sessions in the normal permission mode so risky commands still ask for approval. A `CLAUDE.md` in `/opt/stack` (see this repository's) tells the assistant which actions need your approval every time.

```bash
install -m 644 /opt/stack/systemd/claude-remote.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now claude-remote
tmux -L claude-rc attach        # look at it; leave with Ctrl-b then d (don't type exit)
systemctl disable --now claude-remote && rm /etc/systemd/system/claude-remote.service   # undo
```

- `-L claude-rc` gives the service its own tmux server. Without it, `tmux new-session` joins any tmux server already running as root (an SSH session, say), the service's cgroup is left empty, and systemd marks the service finished right after starting it.
- Don't name the session `claude`: an SSH tmux session may already use that name, and the unit's ExecStop kills its session by name.
- `--spawn=same-dir` answers the first-run "Spawn mode for this project" question, which would otherwise wait forever at boot.
- `/opt/stack` must already be trusted (run `claude` there once by hand) and root must be logged in to Claude.

## Done, and how to back out

The build is done when every item below holds at once.

- [ ] Clients open with no certificate prompt
- [ ] A message to an alias on each domain arrives in your inbox
- [ ] mail-tester scores 9/10 or better; Gmail shows SPF, DKIM and DMARC PASS
- [ ] Every NS returns the same serial, and Zonemaster reports no errors
- [ ] An alias requested over Telegram is created and announced; a refused request is announced too
- [ ] Last night's backup reached restic, and the restore test passed

| If it goes wrong after | Back out by | Time to take effect |
| --- | --- | --- |
| Phases 0–2 | Restoring the "clean Debian 13" or "hardened base" snapshot | Minutes |
| Phase 3 | `systemctl stop pdns`; nothing public changed | Immediate |
| Phase 4, before the delegation change | Removing the zones from the secondaries | Minutes |
| Phase 4, after the delegation change | Setting the registrar's nameservers back to the previous set | Up to 48 hours |
| Phase 6 | Reverting the MX records to the previous host | About 5 minutes, with 300-second TTLs |
| Phase 7 | `systemctl --user disable --now openclaw-gateway` as claw; `rm /etc/sudoers.d/claw-tools` | Immediate |

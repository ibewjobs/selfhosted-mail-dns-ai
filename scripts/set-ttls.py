#!/usr/bin/env python3
"""Phase 4.1: apply the runbook's TTL table and SOA timers through the PowerDNS API.
Dry run by default; add --apply to write. One PATCH per zone, so each zone's serial
bumps once (SOA-EDIT-API). Usage: set-ttls.py [--apply] domain ..."""
import json, os, sys, urllib.request

API = "http://127.0.0.1:8081/api/v1/servers/localhost/zones/"
KEY = next(l.split("=", 1)[1].strip() for l in open("/opt/stack/secrets.env")
           if l.startswith("PDNS_API_KEY="))
SOA_MNAME = os.environ["HOST_FQDN"] + "."
SOA_RNAME = "hostmaster." + os.environ["PRIMARY_DOMAIN"] + "."
SOA_TIMERS = ["3600", "600", "1209600", "3600"]          # refresh retry expire minimum
MAIL_NAMES = {"mail", "mx", "imap", "smtp", "pop", "pop3", "webmail", "autodiscover",
              "autoconfig", "_autodiscover", "_imap", "_imaps", "_pop3", "_pop3s",
              "_submission", "_submissions", "_smtp"}

def call(method, zone, body=None):
    req = urllib.request.Request(API + zone, method=method,
                                 headers={"X-API-Key": KEY, "Content-Type": "application/json"},
                                 data=json.dumps(body).encode() if body is not None else None)
    with urllib.request.urlopen(req) as r:
        raw = r.read()
    return json.loads(raw) if raw else None

def ttl_for(name, rtype, zone):
    if rtype == "NS":
        return 86400 if name == zone else 3600
    if rtype == "MX":
        return 300                                    # back to 3600 a week after mail cutover
    first = name[:-len(zone)].rstrip(".").split(".")[0] if name != zone else "@"
    if rtype in ("A", "AAAA", "CNAME", "SRV") and first in MAIL_NAMES:
        return 300
    return 3600

def main():
    apply = "--apply" in sys.argv
    for d in [a for a in sys.argv[1:] if a != "--apply"]:
        zone = d.rstrip(".") + "."
        z = call("GET", zone)
        patch = []
        for rr in z["rrsets"]:
            ttl = ttl_for(rr["name"], rr["type"], zone)
            recs = [{"content": r["content"], "disabled": r["disabled"]} for r in rr["records"]]
            if rr["type"] == "SOA":
                p = recs[0]["content"].split()
                recs[0]["content"] = " ".join([SOA_MNAME, SOA_RNAME, p[2]] + SOA_TIMERS)
            if ttl != rr["ttl"] or recs != [{"content": r["content"], "disabled": r["disabled"]}
                                            for r in rr["records"]]:
                patch.append({"name": rr["name"], "type": rr["type"], "ttl": ttl,
                              "changetype": "REPLACE", "records": recs})
                note = f"  -> {recs[0]['content']}" if rr["type"] == "SOA" else ""
                print(f"{zone:18} {rr['name']:34} {rr['type']:6} {rr['ttl']:>6} -> {ttl:<6}{note}")
        if not patch:
            print(f"{zone:18} already matches")
        elif apply:
            call("PATCH", zone, {"rrsets": patch})
            serial = call("GET", zone)["serial"]
            print(f"{zone:18} applied {len(patch)} rrsets, serial now {serial}")
        else:
            print(f"{zone:18} {len(patch)} rrsets would change (dry run)")

main()

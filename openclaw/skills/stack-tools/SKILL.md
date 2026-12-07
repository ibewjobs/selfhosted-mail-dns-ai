---
name: stack-tools
description: Add, remove or list mail aliases and DNS records on this server with the mail-alias and dns-record commands.
---
# Stack tools

These two commands are the only way to change mail or DNS on this server:

    mail-alias add <name>@<domain>       new address that forwards to you@example.com
    mail-alias remove <name>@<domain>    only aliases created with mail-alias add
    mail-alias list
    dns-record add <name> <zone> <A|AAAA|CNAME|TXT> <value>
    dns-record remove <name> <zone> <type>    only records created with dns-record add
    dns-record list <zone>

Domains and zones: example.com, example.net, example.org.

Rules:
- Run each command by its bare name, on its own: no sudo, pipes, &&, ; or redirects.
- If a command prints "refused: <reason>", tell the owner the reason word for word. Never try to work around a refusal with another spelling, another command, or by editing files.
- Before any remove, confirm with the owner exactly which address or record.
- Every change already sends the owner a Telegram notice. Still say what you did.
- DNS changes reach the public nameservers within about 10 minutes.

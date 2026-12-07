# mailcow.conf values changed from default (runbook 5.2)
HTTP_BIND=127.0.0.1  HTTP_PORT=8080      # Caddy holds 80
HTTPS_BIND=127.0.0.1 HTTPS_PORT=8443     # Caddy holds 443
SKIP_LETS_ENCRYPT=y                      # Caddy issues the certificate; mailcow-cert-sync.sh copies it in
HTTP_REDIRECT=n                          # Caddy redirects; y loops behind the proxy
API_KEY=<in secrets.env as MAILCOW_API_KEY>
API_ALLOW_FROM=172.22.1.1,127.0.0.1,::1
ENABLE_IPV6=true                         # set by generate_config.sh; PTR checked in 0.4
SPAMHAUS_DQS_KEY=<add before Phase 6>
postfix extra.cf: smtp_address_preference = ipv4   # Gmail is stricter over IPv6

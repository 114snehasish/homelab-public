#!/usr/bin/env bash
#
# edge-check.sh — does the public edge answer like a client expects? (#40, PR C)
#
# Runs ON THE GITHUB RUNNER (az logged in), after a deploy. It must see what a
# client sees, so it runs from outside the node. The same checks as
# _resume.yml's "Edge HTTPS + certificate" step, extracted so deploy-apps.yml can
# run them too; PR D points _resume.yml at this file.
#
#   ZONE=<dns zone> RG=<rg> edge-check.sh
#
#   1. https://test.<zone>/ answers 200 `caddy edge ok` with a verified chain,
#      within 5 minutes (--resolve pins the IP, so it passes even while the NS
#      delegation is absent after a destroy.yml);
#   2. the certificate's SAN is exactly the wildcard (R6);
#   3. the NS delegation answers (a warning, not a failure).
#
# No wildcard record means no public_edge node, so nothing to check: exit 0.
# Appends to $GITHUB_STEP_SUMMARY when set. Exit 1 if 1 or 2 fails.

set -uo pipefail

: "${ZONE:?ZONE (the DNS zone name) is required}"
rg="${RG:-homelab-rg}"
s="${GITHUB_STEP_SUMMARY:-/dev/null}"

target="$(az network dns record-set a show -g "$rg" -z "$ZONE" -n '*' --query targetResource.id -o tsv 2>/dev/null || true)"
if [[ -z "$target" ]]; then
  echo "- No wildcard record: no public_edge node in the fleet, so no edge to check." | tee -a "$s"
  exit 0
fi
ip="$(az network public-ip show --ids "$target" --query ipAddress -o tsv)"
host="test.${ZONE}"

body=""
for _ in $(seq 1 30); do
  body="$(curl -fsS --max-time 10 --resolve "${host}:443:${ip}" "https://${host}/" 2>/dev/null || true)"
  [[ "$body" == "caddy edge ok" ]] && break
  sleep 10
done
san="$(openssl s_client -connect "${ip}:443" -servername "$host" </dev/null 2>/dev/null |
  openssl x509 -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr -d ' ')"

fail=0
echo "### Edge" >>"$s"
if [[ "$body" == "caddy edge ok" ]]; then
  echo "- HTTPS: 200 \`caddy edge ok\`, certificate chain verified" | tee -a "$s"
else
  echo "- HTTPS: **FAILED** after 5 min — \`docker logs caddy\` on the edge node" | tee -a "$s"
  fail=1
fi
# R6: exactly the wildcard. Anything more specific leaked a hostname into a
# public CT log.
if [[ "$san" == "DNS:*.${ZONE}" ]]; then
  echo "- Certificate SAN: wildcard only" | tee -a "$s"
else
  echo "- Certificate SAN: **unexpected** — check the Caddyfile for a second site block" | tee -a "$s"
  fail=1
fi
if [[ -z "$(dig +short NS "$ZONE" @1.1.1.1)" ]]; then
  echo "- **NS delegation absent** — the lab was destroyed, not parked. Run deploy.yml (or deploy-cloudflare.yml) to restore public DNS." | tee -a "$s"
  echo "::warning::NS delegation for the zone is absent; public DNS will not resolve until infra/cloudflare is applied."
else
  echo "- NS delegation: present" | tee -a "$s"
fi
exit "$fail"

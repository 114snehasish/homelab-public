#!/usr/bin/env bash
#
# apps-deploy.sh — bring /data/apps on a node in line with git (#40, PR C).
#
# Executed ON A NODE, as root, through Azure managed Run Command, by
# .github/workflows/deploy-apps.yml. Never SSH, and never custom_data: editing it
# never replaces a VM. scripts/lifecycle/apps-payload.sh prepends three
# variables to this file before it is shipped:
#
#   APPS_PAYLOAD_B64  base64 tar.gz of the tracked apps/ tree, each app's env
#                     file already rendered from its template (identifiers only)
#   APPS_ORDER        space-separated app names, the edge router last, so Caddy
#                     never starts routing to an app that is not up yet
#   DEPLOY_SHA        the commit being deployed
#
# and Run Command sets one protected parameter as an environment variable:
#
#   RESTIC_PASSWORD   optional. Written to /data/.restic-password ONLY if that
#                     file is absent (a fresh or restored disk). Never overwritten,
#                     never printed: a different password does not re-key the
#                     repository, it makes every existing snapshot unreadable.
#
# It is idempotent, and it deploys every app every time — a reconcile, not a
# diff. An app whose files are unchanged gets `compose pull` + `up -d`, which
# recreates it only if its image changed. An app whose files changed is
# force-recreated: rsync replaces files by rename, and a single-file bind mount
# (Caddy's Caddyfile) keeps the old inode, so a plain `up -d` would keep serving
# the old config.
#
# Output: one line per step on stdout, `deploy=ok` last (Run Command returns the
# last 4 KB). Exit 1 on the first FATAL.

set -euo pipefail

DATA="${HOMELAB_DATA:-/data}" # overridable for tests only
APPS="${DATA}/apps"
APP_USER="${HOMELAB_APP_USER:-azureuser}"
PW_FILE="${DATA}/.restic-password"

fatal() {
  printf 'FATAL %s\n' "$*"
  exit 1
}
ok() { printf 'OK    %s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*"; }

: "${APPS_PAYLOAD_B64:?no payload}"
: "${APPS_ORDER:?no app order}"
: "${DEPLOY_SHA:?no commit}"

printf 'apps-deploy %s on %s\n' "${DEPLOY_SHA:0:12}" "$(hostname)"

# 1. /data must be the pet disk, mounted and past its guard (#99). Anything
#    written while it is not would land on the OS disk and vanish on resume —
#    exactly the 2026-10-06 failure this layout exists to prevent.
mountpoint -q "$DATA" || fatal "${DATA} is not a mountpoint; refusing to write apps onto the OS disk"
systemctl is-active --quiet homelab-persist.target ||
  fatal "homelab-persist.target is not active (the data-guard has not passed); see docs/runbooks/data_guard.md"
ok "persist: ${DATA} mounted and guarded"

# 2. Docker. A deploy straight after a resume can land while docker.service is
#    still starting (cloud-init starts it --no-block), the same race #288 fixed
#    in node-health.sh.
waited=0
while [[ "$(systemctl is-active docker.service || true)" != "active" ]]; do
  ((waited >= 300)) && fatal "docker: docker.service is $(systemctl is-active docker.service || true) after ${waited}s"
  sleep 5
  waited=$((waited + 5))
done
ok "docker: active (waited ${waited}s)"

command -v rsync >/dev/null || fatal "rsync is not installed on this node"

# 3. The restic repository password (R13). Only ever written to an absent file.
if [[ -s "$PW_FILE" ]]; then
  if [[ -z "${RESTIC_PASSWORD:-}" ]]; then
    warn "restic password: present, not compared (no RESTIC_PASSWORD secret in this run)"
  elif [[ "$(cat "$PW_FILE")" == "${RESTIC_PASSWORD%$'\n'}" ]]; then
    ok "restic password: present, matches the secret"
  else
    # Left alone on purpose. The file on the disk is the one that encrypted
    # the snapshots; the secret is the copy that is wrong.
    warn "restic password: present but DIFFERS from the RESTIC_PASSWORD secret; the file was kept. Fix the secret from the password manager, or a fresh disk will get the wrong one"
  fi
elif [[ -n "${RESTIC_PASSWORD:-}" ]]; then
  (
    umask 077
    printf '%s\n' "${RESTIC_PASSWORD%$'\n'}" >"${PW_FILE}.tmp"
  )
  chown root:root "${PW_FILE}.tmp"
  chmod 0600 "${PW_FILE}.tmp"
  mv "${PW_FILE}.tmp" "$PW_FILE"
  ok "restic password: written to ${PW_FILE} (absent before: fresh or restored disk)"
else
  fatal "restic password: ${PW_FILE} is absent and this run has no RESTIC_PASSWORD secret. Backups cannot run. Add the secret, never a new password: see docs/runbooks/restic_backup.md"
fi
unset RESTIC_PASSWORD

# 4. Once-per-disk setup (apps/README.md Steps 0 and 1), now idempotent.
install -d -o "$APP_USER" -g "$APP_USER" -m 0755 "$APPS"
if ! docker network inspect web >/dev/null 2>&1; then
  docker network create web >/dev/null
  ok "network: created web"
fi

# 5. Unpack beside its destination, so nothing half-written is ever deployed.
stage="$(mktemp -d "${APPS}/.staging.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
base64 -d <<<"$APPS_PAYLOAD_B64" | tar -xz --no-same-owner -C "$stage"

# 6. Each app, edge last.
for app in $APPS_ORDER; do
  src="${stage}/apps/${app}"
  dst="${APPS}/${app}"
  [[ -f "${src}/docker-compose.yml" ]] || fatal "${app}: not in the payload"
  install -d -o "$APP_USER" -g "$APP_USER" -m 0755 "$dst"

  # Content and permissions only, by checksum: payload mtimes differ every run,
  # and counting those as changes would recreate every app on every deploy.
  # The env file is excluded here (so --delete never removes it) and installed
  # separately below with 0600.
  changes="$(rsync -rlpD --checksum --delete --itemize-changes \
    --chown="${APP_USER}:${APP_USER}" --exclude='/.env' "${src}/" "${dst}/")"
  if [[ -f "${src}/.env" ]] && ! cmp -s "${src}/.env" "${dst}/.env"; then
    install -m 0600 -o "$APP_USER" -g "$APP_USER" "${src}/.env" "${dst}/.env"
    changes+=$'\n'"env file updated"
  fi

  recreate=()
  [[ -n "$changes" ]] && recreate=(--force-recreate)
  if ! out="$(cd "$dst" && docker compose pull --quiet 2>&1 &&
    docker compose up -d ${recreate[@]+"${recreate[@]}"} --remove-orphans --quiet-pull 2>&1)"; then
    printf '%s\n' "$out" | tail -n 12
    fatal "${app}: docker compose pull/up failed (output above); on the node: cd ${dst} && docker compose up -d"
  fi

  # Every service running, and still running a few seconds later.
  want="$(cd "$dst" && docker compose config --services | wc -l | tr -d ' ')"
  have=0
  for _ in $(seq 1 24); do
    have="$(cd "$dst" && docker compose ps --services --status running | wc -l | tr -d ' ')"
    [[ "$have" == "$want" ]] && break
    sleep 5
  done
  [[ "$have" == "$want" ]] || fatal "${app}: ${have}/${want} services running after 120s; docker compose -f ${dst}/docker-compose.yml logs"

  if [[ -n "$changes" ]]; then
    ok "${app}: files changed, recreated (${have}/${want} running)"
  else
    ok "${app}: unchanged, up to date (${have}/${want} running)"
  fi
done

# 7. Apps on the node that git no longer has are reported, never removed:
#    removing one is a decision about its data, not a deploy step.
for d in "$APPS"/*/; do
  [[ -d "$d" ]] || continue
  name="$(basename "$d")"
  case " ${APPS_ORDER} " in
    *" ${name} "*) ;;
    *) warn "${name}: in ${APPS} but not in git; left as it is. Remove it by hand (docker compose down) if it is retired" ;;
  esac
done

printf '%s\n' "$DEPLOY_SHA" >"${APPS}/.deployed-sha"
chown "${APP_USER}:${APP_USER}" "${APPS}/.deployed-sha"
printf 'deploy=ok sha=%s apps=%s\n' "$DEPLOY_SHA" "$(tr ' ' ',' <<<"$APPS_ORDER")"

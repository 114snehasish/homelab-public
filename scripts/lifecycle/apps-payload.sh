#!/usr/bin/env bash
#
# apps-payload.sh — build the script deploy-apps.yml ships to a node (#40, PR C).
#
# Runs ON THE GITHUB RUNNER, from the repo root.
#
#   apps-payload.sh <out-script> <edge-app>
#
# Writes <out-script>: three variable assignments (APPS_PAYLOAD_B64, APPS_ORDER,
# DEPLOY_SHA) followed by scripts/lifecycle/apps-deploy.sh verbatim, ready for
# run-on-node.sh. Prints a short report to stdout: the app order, each rendered
# env file's KEY NAMES (never values) and the payload size.
#
# What goes in the tarball: every app's TRACKED files only (`git ls-files`), so a
# stray local file can never ship, plus each app's env file rendered from its
# committed template. Rendering is an explicit allowlist: a template line `K=`
# is filled from the runner variable APPENV_K and from nothing else, so a
# template cannot pull an unrelated runner variable (a token, the restic
# password) into a file on the node. A key that is still empty after rendering
# fails the build. Values are identifiers, never secrets (apps/README.md): the
# payload is part of the Run Command script, which ARM stores until
# run-on-node.sh deletes it.
#
# Order: every app except <edge-app> alphabetically, then <edge-app>, so the
# router comes up last and only routes to apps that are already running.
#
# DEPLOY_SHA comes from $GITHUB_SHA, or `git rev-parse HEAD` locally.

set -euo pipefail

out="${1:?output script path}"
edge="${2:?edge app name, e.g. caddy}"
deploy_script="scripts/lifecycle/apps-deploy.sh"
sha="${GITHUB_SHA:-$(git rev-parse HEAD)}"

[[ -f "$deploy_script" ]] || {
  echo "::error::run from the repo root (no ${deploy_script})" >&2
  exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

apps=()
for f in apps/*/docker-compose.yml; do
  [[ -f "$f" ]] || continue
  apps+=("$(basename "$(dirname "$f")")")
done
((${#apps[@]} > 0)) || {
  echo "::error::no apps/*/docker-compose.yml" >&2
  exit 1
}

order=""
for a in "${apps[@]}"; do
  [[ "$a" == "$edge" ]] || order+="${a} "
done
case " ${apps[*]} " in
  *" ${edge} "*) order+="$edge" ;;
  *)
    echo "::error::edge app '${edge}' has no apps/${edge}/docker-compose.yml" >&2
    exit 1
    ;;
esac
order="${order% }"

# Tracked files only, copied with their modes.
git ls-files -z -- apps | while IFS= read -r -d '' f; do
  mkdir -p "${work}/$(dirname "$f")"
  cp -p "$f" "${work}/${f}"
done

fail=0
for a in "${apps[@]}"; do
  tmpl="apps/${a}/.env.example"
  [[ -f "$tmpl" ]] || continue
  rendered="${work}/apps/${a}/.env"
  : >"$rendered"
  keys=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      '' | '#'*)
        printf '%s\n' "$line" >>"$rendered"
        continue
        ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ || "$line" != *=* ]]; then
      echo "::error file=${tmpl}::not a KEY=value line: ${key}" >&2
      fail=1
      continue
    fi
    src="APPENV_${key}"
    if [[ -n "${!src:-}" ]]; then val="${!src}"; fi
    if [[ -z "$val" ]]; then
      echo "::error file=${tmpl}::${key} is empty and the workflow sets no APPENV_${key}" >&2
      fail=1
    fi
    printf '%s=%s\n' "$key" "$val" >>"$rendered"
    keys+=("$key")
  done <"$tmpl"
  # The template itself is not needed on the node.
  rm -f "${work}/apps/${a}/.env.example"
  echo "env ${a}: ${keys[*]+${keys[*]}}"
done
((fail == 0)) || exit 1

b64="$(tar -C "$work" -czf - apps | base64 | tr -d '\n')"
{
  printf "APPS_PAYLOAD_B64='%s'\n" "$b64"
  printf "APPS_ORDER='%s'\n" "$order"
  printf "DEPLOY_SHA='%s'\n" "$sha"
  cat "$deploy_script"
} >"$out"

echo "order: ${order}"
echo "payload: ${#b64} base64 chars; script: $(wc -c <"$out" | tr -d ' ') bytes"

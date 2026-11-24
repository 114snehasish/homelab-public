# Runbook: Deploying the Apps Layer

## The pattern

`apps/` is one directory per app. On the VM, each one lives at **`/data/apps/<app>`** — on the pet
disk, never the OS disk (#101; why below). Each app directory holds:

- A `docker-compose.yml` — one service (or a small related group), joined to the shared external
  `web` Docker network.
- Persistent state under `/data/<app>` on the VM's data disk — never inside the container, never
  on the OS disk. `apps/caddy` writes to `/data/caddy`; a future app writes to `/data/<its-name>`.
- A route added inside Caddy's **one** wildcard site block in `apps/caddy/Caddyfile` — never a new
  Caddy site block of its own. See that file's header comment for why (risk R6: the repo is
  force-mirrored to a public GitHub repo on every push to `main`, and a second site block would
  leak that app's hostname into public Certificate Transparency logs).

`apps/caddy` is the first app in this layer, and it is special: it is the edge every other app's
traffic passes through, so it exists before any real app does (E03.3, `#39`). Real apps land in
E03.5/E03.6.

## How apps deploy: merge to `main`

**A merge to `main` that touches `apps/**` deploys it, with no manual step** (`deploy-apps.yml`,
#40 PR C). This is the repo's one deliberate exception to dispatch-gated applies. A deploy can only
replace containers, and a revert undoes it. The run goes check → publish → deploy:

1. **Check:** `apps-check.yml`, the same checks a PR gets.
2. **Publish:** `apps-image.yml` publishes any image tag that is not published yet.
3. **Deploy:** `scripts/lifecycle/apps-deploy.sh` runs on the edge node through Azure Run Command,
   so there is no SSH, no deploy key and no NSG rule. It:
   - refuses unless `/data` is the mounted, guarded pet disk;
   - creates `/data/apps` and the `web` network if they are missing;
   - writes each app's env file from its `.env.example` and the workflow's `APPENV_*` values;
   - writes `/data/.restic-password` from the `RESTIC_PASSWORD` secret, **only if the file is
     absent**;
   - reconciles **every** app, Caddy last. An app whose files changed is force-recreated.
4. **Verify:** `node-health.sh`, then the edge HTTPS and SAN check. A deploy that breaks the edge
   turns the run red.

A parked lab has no node. The run says so and succeeds, and the change reaches the node on the next
resume (PR D). Apps on the node that git no longer has are reported and left running; retiring one
is a decision about its data, so it is done by hand.

**The rest of this file is the break-glass path.** Use it when CI cannot reach the node, or to
debug by hand. CI deploys exactly what Steps 0–3 describe, so the two never disagree.

**`apps/**` is also checked on every PR.** `apps-check.yml` (#40, PR A) runs on every PR that
touches `apps/**`, and `deploy-apps.yml` runs it again before every deploy. For every app it checks that the compose file parses, builds
the image if the app has a Dockerfile, and enforces the house rules below. For the edge it checks
that Caddy accepts the Caddyfile and that every app has a route. It also checks R6: Caddy's adapted
config must name the zone wildcard as its only site and only certificate subject, with no on-demand
TLS (`scripts/ci/check-caddy-r6.sh`). A second site block fails the PR, so the rule in the
Caddyfile's header is now enforced as well as written down. A green check is still not a working
deploy: nothing in it talks to Azure, IMDS or ACME, and the steps below remain the only way to ship.

## What Caddy needs before it can run

Caddy authenticates to Azure DNS for the ACME DNS-01 challenge as the VM's attached **user-assigned
managed identity** (`homelab-edge-dns-identity`, created by `infra/identity`, granted `DNS Zone
Contributor` on the `az.snehasish-chakraborty.com` zone only — see ADR-0013). There is no
Cloudflare token and no service-principal secret involved: `az.snehasish-chakraborty.com` is
delegated away from Cloudflare to Azure DNS, so a Cloudflare-authenticated DNS-01 challenge would
write the ACME TXT record somewhere Let's Encrypt never looks. `compute/vm` attaches this identity
only to the instance with `public_edge = true` — the edge node's Terraform plan must show that
identity attached before Caddy is deployed here, or the container has nothing to authenticate as.

## Why `/data/apps`, not the home directory

Since `#99` Docker's storage lives on `/data`, so containers, images and the `web` network survive a
park/resume and Docker restarts every `restart: unless-stopped` container by itself. Until `#101` the
one thing that did **not** survive was each app's *bind sources*: `./Caddyfile` and `.env` sat in
`/home/azureuser/apps` on the OS disk, which every resume replaces. Docker then recreated the missing
`Caddyfile` as a **root-owned directory** (with root-owned parents), Caddy exited 127, and the next
`rsync` failed with `Permission denied` — exactly what happened on 2026-10-06.

With the tree on `/data/apps`, a resume needs **no app step at all**: the bind sources come back with
the disk and Docker restarts the containers, and `resume.yml` checks that it did (ADR-0009 §5). Two
consequences worth knowing: each app's `.env` is now inside the restic backup set (identifiers only,
so that is fine), and the tree is the *deployed copy* — git stays the source of truth and a deploy
updates it.

## Step 0 — the apps directory (once per disk)

```bash
ssh azureuser@<public_ip> 'sudo install -d -o azureuser -g azureuser -m 0755 /data/apps'
```

Once per **disk**, not per VM: it lives on `/data`, so it survives every park.

## Step 1 — create the shared network (once per disk)

```bash
ssh azureuser@<public_ip> 'docker network create web'
```

Idempotent-ish: if it already exists, Docker errors with `network with name web already exists`,
which is fine — nothing to do. Since `#99` the network lives in Docker's storage on `/data`, so it
survives a resume; only a fresh or restored disk (#206) needs it again. Every app's compose file,
including Caddy's, declares `web` as `external: true` rather than creating it, so exactly one app
doesn't get to own the network's lifecycle.

## Step 2 — copy `.env` onto the VM (first deploy, or after rotating a value)

`apps/caddy/.env` is never committed — `.gitignore` excludes `apps/**/*.env` (with a
`!apps/**/*.env.example` negation for the committed template). Copy `.env.example`, fill in the
**two** identifiers, and get it onto the VM out-of-band of `rsync` (which this repo's `.gitignore`
pattern for `apps/**/*.env` will otherwise correctly, and unhelpfully, also make `rsync --exclude`
redundant to think about — just `scp` it directly instead):

```bash
cp apps/caddy/.env.example apps/caddy/.env
# Fill in one value (AZURE_DNS_RESOURCE_GROUP is already set):
#   AZURE_SUBSCRIPTION_ID  az account show --query id -o tsv
ssh azureuser@<public_ip> 'install -d -m 0755 /data/apps/caddy'
scp apps/caddy/.env azureuser@<public_ip>:/data/apps/caddy/.env
ssh azureuser@<public_ip> 'chmod 600 /data/apps/caddy/.env'
```

**The edge VM must carry exactly one user-assigned identity, and no setting in this file changes
that** (#285). The DNS plugin asks IMDS for a token without naming a client id and never reads
`AZURE_CLIENT_ID`, so with two identities attached IMDS refuses the request. Nothing breaks at deploy
time: Caddy starts, serves the certificate it already has from `/data/caddy`, and looks entirely
healthy. It breaks **at renewal**, long after the change that caused it merged. An older `.env` that
still sets `AZURE_CLIENT_ID` is harmless, because the plugin ignores it.

**Assert:** `ssh azureuser@<public_ip> 'stat -c "%a %n" /data/apps/caddy/.env'` prints
`600 /data/apps/caddy/.env`. This file holds identifiers, not a secret — but it stays out
of the public mirror on principle, same as every other `.env` in this repo.

## Step 3 — deploy (this is the repeatable loop)

```bash
rsync -av --exclude='.env' apps/caddy/ azureuser@<public_ip>:/data/apps/caddy/
ssh azureuser@<public_ip> 'cd /data/apps/caddy && docker compose pull && docker compose up -d'
```

**The node pulls, it never builds** (#40, PR B). `apps-image.yml` builds `apps/caddy/Dockerfile` in
CI and publishes it to `ghcr.io/114snehasish/homelab-caddy` at exactly the tag the compose file
names. A pull takes seconds; the old on-node `--build` compiled for ~4 minutes and left 2.36 GB of
build cache behind. Two preconditions:

- **The tag must already be published.** After a merge that bumps it, wait for the `Apps image`
  run on `main` to go green before running Step 3, or `pull` fails with `manifest unknown`.
- **The package must be public.** The first push creates it private, because this repo is private.
  Flip it once in the package's settings on GitHub (*Package settings → Change visibility →
  Public*). Until then an anonymous pull fails with `denied`. Never fix that with a
  `docker login` on the VM: the edge node holds no registry credential, by design.

`--exclude='.env'` is belt-and-suspenders: `.env` is gitignored so a plain `rsync -av` of a local
checkout would not send it anyway, but excluding it explicitly means this command is still correct
run from a directory where that assumption ever stops holding.

## Step 4 — watch it obtain the certificate

```bash
ssh azureuser@<public_ip> 'cd /data/apps/caddy && docker compose logs -f caddy'
```

**When it goes wrong:**

- **`unable to get ACME account`, or the DNS provider errors with an auth failure** — the identity
  isn't attached, or the role assignment hasn't propagated yet (a few minutes after `infra/identity`
  apply, occasionally). Confirm from a container on the same network Caddy runs on:
  `docker run --rm --network web curlimages/curl -s -H "Metadata:true" 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://management.azure.com/'`
  should return a JSON blob with an `access_token` field, not an error.
- **Stuck waiting on the DNS-01 TXT record to propagate** — Azure DNS is typically fast (seconds),
  but Let's Encrypt's own resolvers add their own delay. Give it a minute before assuming it hung.
- **`no such host` / IMDS unreachable at all from inside the container** — this would mean the
  container can't reach `169.254.169.254`, which was verified working on the `web` network before
  this file was written. If it now fails, something changed about the network setup (e.g. a
  non-default Docker network driver) — do not switch to `network_mode: host` to route around it,
  that breaks every app's ability to sit behind Caddy on the shared network. Fix the route instead.

## Step 5 — verify

```bash
ls /data/caddy/data/caddy/certificates/          # wildcard cert + key present
curl -v https://test.az.snehasish-chakraborty.com  # 200 "caddy edge ok", TLS verifies, no -k needed
```

The R6 proof — that this is genuinely one wildcard cert and not a per-host one — is in the
certificate itself, not just in `curl` succeeding:

```bash
openssl s_client -connect test.az.snehasish-chakraborty.com:443 -servername test.az.snehasish-chakraborty.com </dev/null 2>/dev/null \
  | openssl x509 -noout -text | grep -A1 "Subject Alternative Name"
```

Expect exactly `DNS:*.az.snehasish-chakraborty.com`. Anything more specific means a hostname leaked
into the cert — check the Caddyfile for an accidental second site block before anything else.

**Certificate-renewal check** (#285, caught now rather than when the certificate expires). The first
command makes the request Caddy's DNS plugin makes, with no client id, and prints a count rather than
the token:

```bash
ssh azureuser@<public_ip> "docker exec caddy wget -qO- --header 'Metadata: true' 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://management.azure.com/' | grep -c access_token"
ssh azureuser@<public_ip> 'cd /data/apps/caddy && docker compose logs caddy' | grep -E 'renewing certificate|certificate renewed successfully|could not get certificate from issuer|obtaining certificate'
```

Expect `1` from the first command; `0` usually means a second identity is attached. In the logs,
`could not get certificate from issuer` with no later `certificate renewed successfully` is a failing
renewal, and `node-health.sh` reports it as FATAL. `renewing certificate` is routine. `obtaining
certificate` is a fresh ACME order, which after a redeploy is a failure signal, not a nuisance
(ADR-0009 §5).

**Persistence check** (cheap version — a full VM-recreate check is the `verify-persistence` skill):

```bash
ssh azureuser@<public_ip> 'cd /data/apps/caddy && docker compose down && docker compose up -d'
ssh azureuser@<public_ip> 'cd /data/apps/caddy && docker compose logs caddy' | grep -i acme
```

Expect the cert to load from `/data` with no new ACME order — Caddy logs loading an existing
certificate, not requesting one.

**After a VM recreate (a resume): nothing to do.** The container, its image, the `web` network and
— since `#101` — its bind sources all live on `/data`, so Docker restarts Caddy by itself, and
`resume.yml` verifies it (HTTPS 200, wildcard-only SAN, no ACME order and no unresolved renewal
failure since boot).

## One-time migration from `~/apps` (#101)

A node deployed before `#101` has a Caddy container whose bind sources point at
`/home/azureuser/apps/caddy`. On the first resume after `#101` that container fails to start (it
exited 127 once, with `RestartCount` 0, and stayed `exited` — not a restart loop) and `resume.yml`'s
health check fails — expected, once. Migrate:

```bash
ssh azureuser@<public_ip> 'docker rm -f caddy && sudo rm -rf /home/azureuser/apps'   # /data/caddy is untouched
# then Step 0, Step 2 and Step 3 above
```

`docker rm -f` removes only the container; every byte that matters is in `/data/caddy`, a different
bind mount. After `compose up` from `/data/apps/caddy` the container's bind sources are on the pet
disk, and every later resume is hands-off. Re-run the failed verify job to confirm.

## Adding a real app

**CI picks the new directory up by itself.** `apps-check.yml` discovers every `apps/*/` that holds a
`docker-compose.yml` and gives it its own check, so adding an app needs no workflow edit. That check
enforces the house rules (`scripts/ci/check-app-conventions.sh`), and a PR that breaks one fails
with a message saying what to change:

- every service joins the `web` network, declared `external: true`;
- bind sources sit only under `/data/<name>/` (state) or inside `apps/<name>/` (config shipped with
  the app), never the home directory or anywhere else on the OS disk;
- every service sets `restart: unless-stopped`;
- no `build:`, because the node never builds; every image has an exact tag or a digest, never
  `latest` or no tag;
- an app with its own `Dockerfile` names `ghcr.io/114snehasish/homelab-<name>:<tag>` as its main
  service's image. `apps-image.yml` publishes exactly that reference. **Bump the tag whenever the
  Dockerfile changes**: tags are immutable, and the PR fails until the tag is bumped;
- no `ports:`, because only the edge publishes ports;
- `container_name` equals the directory name; sidecars are `<name>-<role>`, for example
  `miniflux-db`.

Per-app config linting goes in an optional, executable `apps/<name>/check.sh`. CI runs it after
the house rules, with the built image's tag in `$APP_IMAGE` when the app has a Dockerfile.

1. `mkdir apps/<name>`, add its `docker-compose.yml` (join network `web`, mount its state under
   `/data/<name>`). It deploys to `/data/apps/<name>` on the VM, never the home directory.
2. Add a `handle` block to the **existing** wildcard site in `apps/caddy/Caddyfile`, keyed by a
   `host` matcher for `<name>.az.snehasish-chakraborty.com` — proxying to the app's container name
   on the `web` network (e.g. `reverse_proxy <name>:8080`). Do not add a new top-level site block.
   **This route is required, and CI checks it.** The edge job fails a PR that adds an app with no
   `reverse_proxy <name>:<port>` route ("deployed but unreachable"). It also fails a route whose
   upstream no app's compose file defines, and any second site block (R6).
3. Deploy the app's own compose stack (Step 3's pattern, its own directory), then redeploy Caddy so
   the new route takes effect, with `docker compose up -d --force-recreate caddy`. A plain
   `up -d` is **not** enough. `rsync` replaces the Caddyfile with a new file rather than editing it
   in place. Docker's single-file bind mount stays on the old file, and Compose sees no config
   change, so the container keeps serving the old routes.
4. Verify the same way as Step 5 above, plus that the wildcard cert's SAN is unchanged — adding a
   route must never add a hostname to the certificate.

# Runbook: the restic backup service (Tier 2)

What backs `/data` up, how to read it when it fails, how to restore — including from a laptop with
no VM at all — and where the repository password lives. Design and rationale:
[ADR-0009 §6](../adr/0009-tiered-persistence-park-resume.md#6-tier-2-mechanics) and its
[2026-09-28 amendment](../adr/0009-tiered-persistence-park-resume.md#amendment-2026-09-28-100--the-dedicated-backup-account-returns-in-the-persist-rg).
Source: `compute/vm/backup/`, assembled into `custom_data` by `compute/vm/cloud-init.tf`
([#100](https://github.com/114snehasish/homelab/issues/100)).

This is the **logical** backup tier. It is not the disk itself — losing the VM loses nothing, because
the disk survives (RPO 0). This tier exists for the case where the *disk* is lost, corrupted or
wrongly formatted, where RPO is the last nightly snapshot.

## The shape of it

| Thing | Where |
|---|---|
| Repository | `azure:restic:/` in storage account `homelabpersistbackupsa`, container `restic` |
| Account | RG `homelab-persist-rg`, `southindia` — co-regional with the disk and the VM |
| Credential | **none on the VM.** The VM's one UAMI, `homelab-edge-dns-identity`, holding `Storage Blob Data Contributor` on that container only (its other grant is Caddy's, on the DNS zone) |
| Repository password | `/data/.restic-password`, root-owned `0600`. Copies: password manager, the `secret-files` container of `listeninfratfstatesa`, and the `RESTIC_PASSWORD` GitHub Actions secret (#40). `deploy-apps.yml` writes the secret to a fresh disk **only if the file is absent**, and reports a mismatch rather than overwriting. Paste it in from the password manager, and never generate a new one |
| Config | `/etc/homelab/restic.env`, rendered per node by Terraform. Identifiers only |
| Entrypoint | `/usr/local/sbin/restic-backup [init\|nightly\|final]` |
| Timers | `homelab-restic-backup.timer` (nightly 02:30 UTC), `homelab-restic-check.timer` (Sun 04:00 UTC) |

**There is no alerting.** Scope item 4 of #100 specified a Telegram ping on failure and it was
deferred whole to E08 ([#65](https://github.com/114snehasish/homelab/issues/65)). Today a failed run
is a failed systemd unit and nothing else — so `systemctl --failed` is the check, and it is on you to
run it. This is a known, recorded gap, not an oversight.

## Status: the first three commands

```bash
systemctl list-timers 'homelab-restic-*'          # both armed, and when they last ran
systemctl --failed                                 # the only failure signal that exists today
journalctl -u homelab-restic-backup.service -n 50 --no-pager
```

Then the repository itself:

```bash
sudo restic snapshots            # nightly history; `restic` reads /etc/homelab/restic.env? No — see below
```

`restic` invoked bare does **not** pick up the environment: the config is sourced by the wrapper
scripts, not exported system-wide (see *One identity on this VM*). For ad-hoc restic commands on the
VM:

```bash
sudo bash -c 'set -a; . /etc/homelab/restic.env; set +a; restic snapshots'
```

## The chain, and what gates it

```
homelab-persist.target  (from #99: disk prepared, mounted, data-guard passed)
        │ Requires= + After=
        ▼
homelab-restic-backup.service  ──ExecStart──▶  /usr/local/sbin/restic-backup nightly
        ▲
homelab-restic-backup.timer    (OnCalendar=*-*-* 02:30:00, Persistent=true)
```

**The gate is the whole point, and it is why #99 blocked #100.** With `homelab-persist.target` down —
no disk, a disk that failed its marker check, a half-mounted `/data` — the backup unit does not run
at all and ends in `Dependency failed`. A clean-looking snapshot of the wrong filesystem is worse than
no snapshot, because it is a backup you would trust. `ConditionPathIsMountPoint=/data` is a second
check behind that one; the script re-checks the mount and the `.homelab-persist` marker again, because
it is also invoked by hand.

`homelab-restic-check.service` deliberately does **not** require the target: it reads the repository in
blob storage and never touches `/data`. It is the one part of this service that still works while the
data disk is unavailable — which is exactly when you want to know whether the backups are readable.

## First run on a new VM

Cloud-init installs restic and enables both timers, but it cannot create the repository or place the
password. Two manual steps, once per *repository* — not once per VM, because both live on the pet
disk or in blob and survive a park.

```bash
# 1. The password. Generate it ONCE, ever. Regenerating it orphans every existing snapshot.
#    On your laptop:
openssl rand -base64 48 > restic-password
scp restic-password azureuser@<public_ip>:/tmp/restic-password
ssh azureuser@<public_ip> 'sudo install -m 0600 -o root -g root /tmp/restic-password /data/.restic-password && rm -f /tmp/restic-password'

#    Then put the two copies somewhere that is not the disk it protects (R13):
az storage blob upload --account-name listeninfratfstatesa --container-name secret-files \
  --name homelab-restic-password --file restic-password --auth-mode login
#    ...and into the password manager. Then delete the local file.
rm -f restic-password

# 2. The repository.
ssh azureuser@<public_ip> 'sudo /usr/local/sbin/restic-backup init'
```

`init` is a separate mode on purpose. An "initialise if missing" branch inside the backup path would
hide the one failure that matters most — a misconfigured repository URL — by silently creating a
second, empty repository and reporting success every night.

**The password copies are deliberately in a different storage account from the repository.**
`secret-files` lives in `listeninfratfstatesa`; the repository lives in `homelabpersistbackupsa`. One
account compromise therefore never yields both the ciphertext and the key that opens it. Interim
until Key Vault ([#49](https://github.com/114snehasish/homelab/issues/49) /
[#50](https://github.com/114snehasish/homelab/issues/50)); a GitHub Actions copy arrives with apps CI
([#40](https://github.com/114snehasish/homelab/issues/40)).

**That upload needs a data-plane role on `secret-files`, and Owner is not one** — the same trap as the
restore path below. `infra/identity` grants the operator a role on the `restic` container, but
`secret-files` is in the *other* account and outside every module's scope, so it is a one-time
out-of-band grant. Recorded here rather than left as folklore, because R13 recovery must not depend
on an account key:

```bash
ME=$(az ad signed-in-user show --query id -o tsv)
az role assignment create --assignee-object-id "$ME" --assignee-principal-type User \
  --role "Storage Blob Data Contributor" \
  --scope "/subscriptions/<sub>/resourceGroups/do-not-delete/providers/Microsoft.Storage/storageAccounts/listeninfratfstatesa/blobServices/default/containers/secret-files"
```

Container-scoped, like every other grant in this lab. It takes a minute or so to propagate.

## FATAL line → cause → recovery

| The line says | Cause | Recovery |
|---|---|---|
| `Dependency failed for ...restic-backup` | `homelab-persist.target` is down — the disk is missing or failed its guard | This is the gate working. Fix the disk first: [`data_guard.md`](data_guard.md). Never bypass it to "get a backup" |
| `/data is not a mountpoint` | Invoked by hand while the disk is unmounted | As above |
| `no repository password at /data/.restic-password` | Fresh disk, or the file was lost | Restore it from the password manager or `secret-files` (above). **Do not generate a new one** — it would orphan every snapshot |
| `no repository at azure:restic:/` | Never initialised, or `RESTIC_REPOSITORY` is wrong | `sudo /usr/local/sbin/restic-backup init`, but first confirm the URL — if a repository does exist, creating a second one is the failure this message prevents |
| `Fatal: unable to open config file ... AuthorizationPermissionMismatch` | The identity has no data-plane role, or the wrong identity was selected | `az role assignment list --assignee <edge principal> --all` should show exactly two rows: `DNS Zone Contributor` on the zone and `Storage Blob Data Contributor` scoped to `/containers/restic`. Then check `AZURE_CLIENT_ID` in `/etc/homelab/restic.env` matches `terraform -chdir=infra/identity output -raw edge_dns_client_id` |
| `ManagedIdentityCredential ... multiple user-assigned identities` | A second user-assigned identity is attached to the VM | The VM must carry exactly one. Remove the extra entry from `compute/vm`'s `identity_ids`; a client id cannot fix this for Caddy — see below |
| `repository is already locked` | A previous run was killed (park timeout, OOM, reboot) | The script runs `restic unlock` every time, which clears **stale** locks automatically. If it persists, a run is genuinely still going: `ps aux \| grep restic` |
| `pre-hook ... failed` | An app's consistency hook returned non-zero | The run aborted deliberately rather than take an inconsistent snapshot. Fix the hook; `/etc/homelab/backup-pre.d/README` has the contract |
| `restic backup reported no summary snapshot_id` | The backup did not complete | Treat as failed. The exit status is non-zero, so #101's park will abort before destroying anything |

## One identity on this VM

The edge VM carries **exactly one** user-assigned managed identity since #285:
`homelab-edge-dns-identity`. It holds `DNS Zone Contributor` on the zone (Caddy's DNS-01, ADR-0013)
and `Storage Blob Data Contributor` on the `restic` container (this service).

`AZURE_CLIENT_ID` in `/etc/homelab/restic.env` names it for restic. The wrapper scripts source that
file rather than the unit declaring an `EnvironmentFile`, so a manual run and the timer see the same
environment.

Do not attach a second identity for backups. #100 did, and pinned `AZURE_CLIENT_ID` for Caddy, but
Caddy's DNS plugin (`libdns/azure`) never reads that variable and asks IMDS for a token without naming
a client id. IMDS refuses that request when two identities are attached. Nothing breaks at deploy
time: it surfaces at renewal, as a certificate that does not renew. Splitting the identities again
needs #286's plugin fork first. ADR-0009 §6a records what sharing one identity costs.

## Restore

### A single file, on the VM

```bash
sudo bash -c 'set -a; . /etc/homelab/restic.env; set +a; \
  restic restore latest --target /tmp/restore --include /data/caddy/data'
```

### From a laptop, with no VM at all

This is the path that actually matters, and the one
[#206](https://github.com/114snehasish/homelab/issues/206) drills. Two prerequisites, both easy to
get wrong:

**1. You need a blob data role. Subscription Owner is not enough.** Owner is a *control-plane* role
and confers no blob data access; the failure is `AuthorizationPermissionMismatch`, which names
neither the missing role nor the irrelevance of Owner. `infra/identity` grants
`Storage Blob Data Contributor` on the container to whoever applies it
(`var.grant_operator_blob_access`). A different operator needs their own grant first.

**2. There is no account key.** The account sets `shared_access_key_enabled = false`, so there is no
`AZURE_ACCOUNT_KEY` path and no fallback to one. If a SAS is ever needed it must be a
**user-delegation** SAS (Entra-signed) — an account SAS is signed with the key and cannot be minted.

```bash
az login
export AZURE_ACCOUNT_NAME=homelabpersistbackupsa
export RESTIC_REPOSITORY=azure:restic:/
export RESTIC_PASSWORD_FILE=./restic-password        # from the password manager or secret-files

restic snapshots
restic restore latest --target ./restore
```

After restoring onto a **fresh filesystem**, the data-guard will refuse the disk: the restored marker
carries the old `fs_uuid` while the new filesystem has a new one. That is the guard working as
designed. Re-bless it deliberately:

```bash
sudo /usr/local/sbin/write-persist-marker.sh --mount /data --created-by restore --force
```

## What is and is not backed up

Everything under `/data` except `/etc/homelab/restic-excludes`:

- **Excluded:** `/data/docker` and `/data/containerd` (image layers, re-pullable, enormous),
  `/data/.cache` (restic's own cache), `/data/.restic-password` (circular — it would be encrypted
  with itself), `/data/lost+found`.
- **Included, and deliberately so:** `/data/caddy` (certificates and the ACME account),
  `/data/<app>` state, and `/data/k8s-pv` ([#103](https://github.com/114snehasish/homelab/issues/103))
  — a k3s persistent volume is a directory on the pet disk and inherits this backup set by design.

The rule is *exclude what is reproducible or circular, never what is merely large.*

## Retention, and why prune runs nightly

`--keep-daily 7 --keep-weekly 4 --keep-monthly 6`, with `forget --prune` every night.

**Grouped by host, path *and tag*** (`--group-by host,paths,tags`), so the policy applies separately
to `nightly` and `final` snapshots. restic's default groups by host and path only. Under it a
nightly later the same UTC day kept only the newest snapshot and forgot the park's: on 2026-11-09
a manual nightly removed final snapshot `843f581e`, whose blobs then survived only as previous blob
versions. `--keep-tag final` was rejected because it keeps every park's snapshot forever. Grouping
gives parks the same bounded policy as the nightlies.

Nightly prune is only safe because the container is **Hot** (ADR-0009 §6b). On Cool, the 30-day
minimum retention would charge a prorated early-deletion penalty on nearly every pack a prune
deletes — the architecture review's "decouple prune to monthly" advice applies to that case and not
to this one.

`restic-backup final` — the entrypoint #101's park workflow calls — **skips the prune**. Park is
blocked on that run finishing, and a repack is minutes of work whose only benefit is storage cost, on
the one run where the thing being protected is about to be destroyed.

### How park calls it (#101)

`_park.yml` (behind both `park.yml` and `destroy.yml`) runs `scripts/lifecycle/park-backup.sh` on
every node through Azure managed Run Command — no SSH. That wrapper:

- refuses unless `homelab-persist.target` is active, and refuses on a node with no backup contract
  (restic is edge-only until #166), so park never destroys a node whose disk was not backed up;
- **waits for an in-flight nightly** rather than racing its `forget --prune` exclusive lock — and
  never stops the timer, because an aborted park leaves the node running and it still needs tonight's
  backup;
- runs `restic-backup final`, then reads the snapshot back with `restic cat snapshot <id>`, and prints
  `snapshot_id=<id>` as its last stdout line (Run Command returns only the last 4 KB).

Any failure fails the `backup` job, which leaves the stop and the destroy skipped. The snapshot ids
land in the park run's job summary; they are tagged `final`, so `restic snapshots --tag final` lists
every park. A park dispatched with `skip_backup` takes no snapshot at all, and says so.

## Protection against the backup service itself (R22)

The VM holds write access to this container and runs `forget --prune` on a timer, so a compromised or
misbehaving VM can delete every backup it has, on schedule. The credential being used as designed *is*
the attack.

Shipped: **blob versioning on, blob and container soft delete at 30 days**, declared in
`infra/backup`. 30 days rather than the 7-day default because the lab is parked for weeks at a time
and a 7-day window would expire unobserved.

**The recovery mechanism is not the one you would expect, and this cost time to find out.** With
versioning **on**, deleting a blob does not produce a *soft-deleted blob* — it produces a non-current
**version**, and the current blob simply disappears. So `az storage blob list --include d` comes back
**empty** and looks, briefly, like the mitigation is not working. It is: the data is in the version
list.

```bash
# Prove it is recoverable — this is what the delete actually left behind
az storage blob list --account-name homelabpersistbackupsa --container-name restic \
  --auth-mode login --include v --query "[?name=='<blob>'].{v:versionId, current:isCurrentVersion}"

# Recover it
az storage blob undelete --account-name homelabpersistbackupsa --container-name restic \
  --name '<blob>' --auth-mode login
```

Verified on 2026-09-28 against the live repository: a `snapshots/<id>` blob was deleted with the same
rights the VM holds, vanished from a normal listing, was recovered with `undelete`, and
`restic check` came back clean afterwards.

Not shipped, and recorded as an open ADR item: the strong form — a custom data-plane role granting
blob read/write/add but **not** `.../blobs/delete`, with `forget --prune` moved off the VM into a
scheduled CI job holding its own identity. `Storage Blob Data Contributor` is the narrowest built-in
that lets restic write, and it can delete.

Version-level immutability was considered and **rejected with a reason**: a time-based retention lock
makes the locked versions undeletable, which makes `prune` impossible for the lock window —
incompatible with `--keep-daily 7`, not merely inconvenient.

## Upgrading restic

The version and its SHA256 are pinned in `compute/vm/cloud-init.yaml`. Nothing watches that pin —
`.github/dependabot.yml` has no ecosystem for it, the same as the Caddy image tags — so a bump is a
deliberate act. **It changes `custom_data`, which is ForceNew: the VM is replaced.** Treat it like any
other cloud-init change, and note that `custom_data` is a budgeted resource (49,621 of 65,535 bytes as
of 2026-09-28).

Do not switch to the distro package. Ubuntu 24.04 ships 0.16.x; managed-identity support landed in
0.17.0, so apt's restic cannot authenticate here at all and fails with an auth error that never
mentions the version.

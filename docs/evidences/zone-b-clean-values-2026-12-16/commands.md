# Commands: clean the stored Helm data of zone B

Nothing here is approved by being written here: a run needs an approval that names the commit, and so the
hashes in it. One release at a time, in an exclusive window on `ztd-m3-b`. Every step stops at its first
failed check, and only one runs at a time. After a STOP, go to the table at the end.

Never, on these releases:

- `helm uninstall`: the token store's `pre-delete` hook runs `migrate down --to 0`. Today that Job names the
  removed node and could not start; once the selector is gone it can, and it would empty the database.
- `--force-conflicts`, `--force-replace`, `--take-ownership`, `--rollback-on-failure`, `--reuse-values`,
  `--reset-then-reuse-values`, `kubectl rollout undo`.

## Set up

Needs bash, Helm 4.3.0, kubectl, jq, Python 3 with PyYAML, perl, curl, uuidgen and shasum; `before` checks them.
From the root of a checkout of the approved commit:

```bash
export KUBECONFIG=<zone A kubeconfig>:<zone B kubeconfig>
export ZTD_CONTEXT=zerotrust-b
export ZTD_APPROVED_COMMIT=<the 40-character commit the approval names>
export ZTD_PACKAGES=<directory of the six packages, handed over with the approval>
export ZTD_WORK=<new private directory outside the repository>
export ZTD_ENTRY_CA=$PWD/flows/demonstrator/facis-demo-ca.crt
run=docs/evidences/zone-b-clean-values-2026-12-16/tools/run.sh
```

## Run

```bash
$run before
$run upgrade ztd-resource
$run upgrade ztd-participant
$run upgrade ztd-connector
$run upgrade ztd-guard
$run upgrade ztd-token-store
$run upgrade ztd-edge
$run end
```

**`before`** stores nothing on the zone. It checks the commit, the hashes, the admission provider (2/2), that
the six releases are `deployed` at revisions 9, 6, 6, 4, 12 and 6, the token store's hooks and both routes. It
archives every retained revision (the files hold full release data: keep them private, delete them once the
channel cutover is over), takes the first snapshot, rehearses each release and leaves `rehearsal/<release>.objects.json`, the prepared
recovery without the selector, hashed in `recovery.sha256`.

**`upgrade`** runs once per release. It checks the commit, the hashes, the cluster, the provider, the six statuses
and the release's revision again, then:

1. Token store only: the four recorded hooks are the known ones; the serving image is the hook's; the schema
   ServiceAccount and NetworkPolicy are as recorded; `migrate status`, run in the serving container, shows every
   migration applied, with the right checksums. A pending migration or an unexpected hook stops the run.
2. Warm-up: rehearses the release until it passes three times in a row, at most six tries. Only
   `ADM-PROVIDER-DOWN` is tried again, because a dry run stores nothing. The zone must then still match the first
   snapshot.
3. The only command that writes:

   ```bash
   helm --kube-context zerotrust-b -n ztd-m3-b upgrade <release> <packages>/<release>.tgz --reset-values \
     -f values/<release>.values.yaml --server-side=true --history-max 0 --wait --timeout 5m
   ```

   with `--no-hooks` for `ztd-token-store` on zone B, in a supervised repeat too.
4. The release is `deployed`, one revision later; its values, computed values, manifest and hooks do not name
   the removed node and are the rehearsed ones; the snapshot is unchanged; both routes pass.

**`end`** lists the clean revisions, writes `ztd-edge.direct.values.yaml`, the clean values of the entry in
direct mode, with its hash, and compares the zone and tests both routes a last time.

## When something fails

| What happened | What to do |
|---|---|
| `STOP` in `before` | Nothing was stored. Find the cause; start again with a new `ZTD_WORK` |
| `STOP` in `upgrade` before the line `UPGRADE <release>` | Nothing was written for this release. Find the cause; `$run upgrade <release>` may run again only if the zone still matches the first snapshot, which it checks. If it does not and no release was upgraded yet, start again with `before` and a new `ZTD_WORK` |
| `STOP` in `end` | `end` only reads: run it again. If the zone changed, it keeps stopping, but by then it has listed the clean revisions and written `ztd-edge.direct.values.yaml` |
| `STOP` in `upgrade` or `repeat` after the line `UPGRADE <release>` | `$run check <release>`. It only reads, and may be run again. It either finishes the release's checks (`PASS`: go on with the next release) or says what is wrong |
| `STOP` in `repeat` before the line `UPGRADE <release>` | Nothing was written by it. Find the cause, then `$run repeat <release>` again |
| A step was killed or interrupted, or `STOP: another step is running` | Do not `kill` a step. First make sure that no `run.sh` and no `helm` process is left; then remove `$ZTD_WORK/lock`. If the line `UPGRADE <release>` was printed, go on with `$run check <release>` (`is done` means that the step finished by itself: next release); if not, run the same step again |
| `check` says `failed`, unchanged, `ADM-PROVIDER-DOWN` alone | Nothing to restore. With supervision, `$run repeat <release>`: it refuses unless that was the only error Helm recorded in the failed revision, the failed revision is the one this run made, the zone is unchanged, the provider is 2/2, the other releases are `deployed`, both routes pass and the warm-up passes |
| `check` says `failed`, unchanged, no repeat | Stop. Nothing to restore: the live objects are already the clean ones |
| `check` says Helm recorded no new revision | Nothing was written. Find the cause, then run the step that `check` names, `upgrade` or `repeat` |
| `check` fails twice on a route or on readiness | Stop. Look at the zone before anything else is written |
| `check` says the zone changed, but no object of this release did (a pod restarted, someone else wrote) | Stop; no rollback. The run ends here: the releases that passed stay clean, the others need a new approval with their new starting revisions |
| An object of this release changed, and the release has a clean revision | `$run clean-revision <release> <revision>`, then `helm --kube-context zerotrust-b -n ztd-m3-b rollback <release> <revision> --server-side=true --history-max 0 --wait --timeout 5m`, with `--no-hooks` for the token store |
| An object of this release changed, and there is no clean revision yet | Never roll back: every earlier revision puts the removed node back. With its own approval, check `recovery.sha256`, then `kubectl --context zerotrust-b -n ztd-m3-b apply --server-side --field-manager=helm -f $ZTD_WORK/rehearsal/<release>.objects.json`, first with `--dry-run=server` |
| The release stays `pending-upgrade` | Stop. Removing the pending record is another write, with its own approval |

## The channel cutover that follows

Its command for `ztd-edge` was written with `--reset-then-reuse-values`. On today's stored values that
puts the removed node back (rendered with the chart on `main`: one pin; with the clean values: none, and
no other difference). Replace it with the clean values that `end` wrote, after checking their hash, and keep the
cutover's own chart commit and `--set` options:

```bash
helm --kube-context zerotrust-b -n ztd-m3-b upgrade ztd-edge deployment/helm/connector-gateway \
  --server-side=true --history-max 0 --reset-values -f "$ZTD_WORK/ztd-edge.direct.values.yaml" <the cutover's --set options>
```

Its rollback target is the clean `ztd-edge` revision that `end` listed, never revision 6 or earlier.

## Check a package against its source

`packages.sha256` pins the archives. To read what is in them, unpack and check the 95 files:

```bash
hashes=$PWD/docs/evidences/zone-b-clean-values-2026-12-16/package-files.sha256
unpacked=$(mktemp -d)
for p in "$ZTD_PACKAGES"/*.tgz; do
  d=$unpacked/$(basename "$p" .tgz); mkdir "$d"; tar xzf "$p" -C "$d" --strip-components 1
done
(cd "$unpacked" && shasum -a 256 -c "$hashes" && find . -type f | wc -l)
```

Every line is `OK` and the count is 95.

`Chart.yaml` has the fields of the commit's file but not its bytes; every other file is the commit's.

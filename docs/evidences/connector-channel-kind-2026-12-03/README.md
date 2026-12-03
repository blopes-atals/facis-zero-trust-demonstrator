# The Connector's zone gateway inside the attested channel, both directions, on kind

Run of 2026-12-03, 19:17 to 19:37 UTC, on a workstation: two kind clusters (`kindest/node` v1.35.8, one
control-plane and one worker each, Cilium 1.20.2 with `cni.exclusive=false`), set up by
`scripts/verify-connector-channel/kind.sh` on top of the two zones of `scripts/verify-atls-gateway/`
(participant zones through `scripts/install-zone`: umbrella, SPIRE, Istio sidecar mode, zone-policy,
`ztd-openbao`, `otel-node`, `otel-gateway`, `ztd-cmcd` and `ztd-atls-gateway`, each attested role under its own
account); CMC v0.9.15, Envoy v1.36.10, Helm 4.3.0, kind v0.33.0; images built from the working tree for
`linux/amd64`. Commit `fa1cf138` (tree clean), this record's parent. Twenty minutes from two empty
clusters to the second verdict: the attested gateway's own twenty-one checks first (19:17 to 19:27 UTC), A → B's
six checks (19:29 to 19:33), then B → A's set-up and its eight checks (19:33 to 19:37, `*/environment.json`).

Reproduce:

```
ZTD_EVIDENCE_DIR=<an empty directory outside the repository> scripts/verify-connector-channel/kind.sh
```

## What the run set up

A → B is the composition of the [30 Nov record](../connector-channel-kind-2026-11-30/README.md), unchanged.
B → A was added to the same zones after A → B's checks:

| Zone | Namespace | Releases and fixtures |
|---|---|---|
| A | `ztd-data` | `ztd-edge` behind the channel (`ingress.behindChannel`, `ClusterIP`, its server certificate for `ztd-edge.ztd-data.svc.cluster.local` under a zone A entry CA of the run, no TRAIN allow list); the stand-in Participant (`scripts/verify-connector-routing/fixtures/m3-namespace.yaml`, the Participant only); the attested gateway's ingress added by one upgrade (node port 30443, `ingress.upstream` the entry on 8443, `protocol: tls`), beside its A → B egress |
| B | `ztd-m3-b` | the stand-in caller `ztd-backend` (its own account, NetworkPolicy `ztd-backend-to-gateways`); the attested gateway's egress added by one upgrade (peer zone A's worker on 30443), beside its A → B ingress, admitting `ztd-connector-gateway` and `ztd-backend`; `ztd-connector-gateway` in the channel mode (`peer.serverName` zone A's entry, `peer.caCert` the zone A entry CA, no client certificate, `egress.channel.maxConnections` 60) |

Before the two upgrades, ten A → B calls left zone A's zone gateway a channel per Envoy worker, and the run took
the baseline of the A → B roles (`b-a/baseline.json`: the pod UIDs and Deployment generation of zone A's
egress and zone B's ingress).

## Result

`a-b/verdict.txt`: all six checks passed, as in the 30 Nov record: 200 through the channel (binding
`b1f39484ed9f7efd…` at both attested gateways, `mutual_attestation`, TLS 1.3), the allow list's `allowed`
decision, 403 `CHAN-ZONE-UNKNOWN` for the unlisted gateway, the entry unreachable from its namespace, no lane out
for an impostor, and a new channel (`8c4119421b684090…`) after the egress pod's replacement.

`b-a/verdict.txt`, all eight passed:

| Check | Result |
|---|---|
| `other-role-unchanged` | PASS: after the B → A upgrades zone A's egress pod and zone B's ingress pod are the baseline's (same UID, generation 1), four A → B calls answered 200, no new decision at either since the baseline: the A → B channels held across the upgrades |
| `request-through-channel` | PASS: zone B's `ztd-backend` → `ztd-connector-gateway` → zone B's attested egress → channel → zone A's attested ingress → zone A's `ztd-edge` → Participant, 200, body echoed |
| `records-per-hop` | PASS: the zone gateway recorded `peer` `ztd-edge.ztd-data.svc.cluster.local`, role `egress:zone-a`, upstream the attested egress Service on 8080; both attested gateways one channel, binding `3e3ea49491ef0fbc…`, `mutual_attestation`, TLS 1.3 (772), peers `spiffe://zone-a/gateway` and `spiffe://zone-b/gateway`; the entry 200, upstream the Participant's Service (`b-a/records-through-channel.jsonl`) |
| `entry-not-reachable` | PASS: zone A's `ztd-edge` is `ClusterIP` with no node port, the one exposed Service of `ztd-data` is `ztd-atls-gateway-ingress`; a meshed probe of `ztd-data` with a lane to the entry at both ends, presenting no client certificate (the entry asks for none), got no answer (`000`, the TLS handshake reset) and left no record |
| `no-lane-out` | PASS: no policy of zone B's zone gateway names an address or selects its account out; a pod with its account and labels got no answer from zone A's attested ingress, which recorded no new handshake |
| `channel-recovers` | PASS: zone B's egress pod replaced, the next request 200 over a new channel, binding `1be179de1760bf9d…`, at both attested gateways (`b-a/records-channel-recovers.jsonl`) |
| `role-isolation` | PASS: each role's pods under `atls-gateway-ingress` or `atls-gateway-egress` in both zones; beside zone A's entry, with a lane to it, a meshed pod with the egress role's account and labels got `000` and left no record, and the same pod with the ingress role's account and labels was answered 200 and recorded: only the role's identity decides |
| `a-b-again` | PASS: after everything B → A did, zone A's caller answered 200 through the channel A → B |

The records: `*/verdict.txt`, `*/environment.json` (direction, commit, dirty flag, versions, image digests),
`*/calls.txt`, `*/records-*.jsonl` and `*/decisions-*.jsonl` as in the 30 Nov record, per direction, and
`b-a/baseline.json`. Cluster addresses are written as the Service they belong to. The installer logs, zone files
and release values of the run stay in the run directory.

## The checks on planted faults

On the kept zones of a rehearsal run of the same day, before `429286cc` and `fa1cf138` (both directions passed there too), `verify.sh --direction
b-a` was run once per fault, restored between them: zone A's egress pod replaced: `other-role-unchanged`
failed (another UID); zone A's egress on `atls-gateway-ingress`, the shared account this branch removed:
`role-isolation` failed ("zone A egress: atls-gateway-ingress (want atls-gateway-egress)"), and `a-b-again` too,
since the lane out selects the egress account; zone B's `ztd-edge` scaled to zero: `a-b-again` failed (503). A
re-run without a fault passed the three new checks.

On the same zones, the stop rule that keeps zone A's ingress address was checked: with the release
uninstalled (its ingress Service kept, `helm.sh/resource-policy: keep`), a first install that cannot become
ready, run as `scripts/lifecycle.sh` runs it (`--rollback-on-failure --wait=watcher`), failed and was removed,
the Service left as it was; the re-run deployed and adopted the same Service (same UID and node port, label
`app.kubernetes.io/managed-by: Helm`, annotations `meta.helm.sh/release-name` and
`meta.helm.sh/release-namespace`).

## Findings

The first evidence run, at `451adb71`, passed both directions, but its `b-a/decisions-a-ingress.jsonl` was
empty: `role-isolation`'s probe pod with the ingress role's labels still existed when the records were read, and
having no gateway container it failed the read of the role's logs by label. `429286cc` leaves the probes out of
the role selectors and waits for each probe to go; a second run there passed with both decisions recorded.
`fa1cf138` then limited the routing proof's host-network exposure to the route's namespaces (no change to
this proof's scripts). This run is at that commit.

## Limits

- B → A runs without the TRAIN allow list ([specifications](../../specifications.md), the ZT-18 row); A → B
  keeps it.
- Two zones on one workstation, over kind's Docker network: each peer is the other zone's worker address and
  the attested ingress's node port; on the zones the peer is a load-balancer address, the ingress runs on
  every node (`ingress.perNode`, not exercised here: one worker per zone), and zone A's Participant runs in
  `http-sample` mode behind its guard ([OSC](../../environments/osc.md#b-a-on-the-zones)).
- The zones' evidence is the two-zone proof's mock evidence; zone A's entry CA is the run's own.
- `verify.sh` expects the composition as `kind.sh` leaves it: on zones kept from an earlier run, the zone
  gateway's pooled channel carries the first request, and `records-per-hop` and `channel-recovers` fail.
- The composition is not installed on the zones.

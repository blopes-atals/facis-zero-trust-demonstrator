# verify-connector-channel

The proof of the Connector's zone gateway inside the attested channel, A → B then B → A, on two kind zones
([Through the attested channel](../../docs/architecture.md#through-the-attested-channel),
[Interface for the routing](../../docs/atls-gateway.md#interface-for-the-routing)). One request of a zone A
caller crosses six hops: the zone gateway in its channel mode, the attested egress of its namespace, the
mutually attested channel, zone B's attested ingress, the entry `ztd-edge` behind the channel with the TRAIN
allow list on, and the Participant. B → A then crosses the same six hops the other way, on the same two zones,
without the allow list: zone B's caller, zone B's zone gateway and attested egress, the channel, zone A's attested
ingress, zone A's entry and a stand-in Participant.

```bash
ZTD_EVIDENCE_DIR=<an empty directory outside the repository> scripts/verify-connector-channel/kind.sh
```

`kind.sh` sets the composition up, A → B first, and runs `verify.sh` on each direction:

1. the two zones of `scripts/verify-atls-gateway/verify.sh --kind` (its own checks must pass first), run
   with `KEEP=1` into `<run>/atls-gateway`: kind clusters with Cilium, the participant zone's releases,
   each zone's evidence, cmcd and the attested gateway;
2. the connector (`admit-peers`) and TSPA images, built from the working tree into that run's registry;
3. zone B: the M3 namespace `ztd-m3-b` (`scripts/verify-connector-routing/fixtures/m3-namespace.yaml`, with
   its stand-in Participant), the attested gateway moved there through `scripts/install-zone` (ingress only,
   `ingress.upstream` the entry on 8443, `protocol: tls`; the umbrella's lanes to cmcd follow it), a trust
   list naming one counter-connector published by a TSPA of the run (namespace `ztd-train`: Keycloak's test
   realm, the TSPA, the issuer's DID document over HTTPS under a CA of the run), and `ztd-edge`
   (`ingress.behindChannel`, `ingress.peerAllowList`);
4. zone A: the attested gateway reduced to its egress, admitting the two zone gateways, and the zone
   gateways in the channel mode: `ztd-connector-gateway`, whose client certificate the list names, and
   `ztd-unlisted-gateway`, whose certificate (the same CA) it does not, each with
   `egress.channel.maxConnections: 60`, so the two stay below the attested egress's 128 connections;
5. `verify.sh --direction a-b`, into `<run>/a-b`;
6. B → A beside it, without the TRAIN allow list: zone A's entry `ztd-edge` in `ztd-data` (`ingress.behindChannel`,
   its server certificate under a zone A entry CA of the run, `ClusterIP`) with the fixture's stand-in Participant
   behind it; zone B's stand-in caller `ztd-backend` in `ztd-m3-b`; a baseline of the A → B roles (zone A's
   attested egress pods, zone B's attested ingress pods, A → B channels held open); one upgrade per zone adding
   zone A's attested ingress (node port 30443, `ingress.upstream` the entry on 8443, `protocol: tls`) and zone B's
   attested egress (its peer zone A's ingress); zone B's `ztd-connector-gateway` in the channel mode, with no
   client certificate and `egress.channel.maxConnections: 60`;
7. `verify.sh --direction b-a`, into `<run>/b-a`; then the clusters and the registry removed (`KEEP=1` keeps them).

`verify.sh --direction a-b` runs the six checks below. `--direction b-a` runs five of them the other way (not
`allow-list-refuses`: B → A has no allow list; its `entry-not-reachable` probe presents no client certificate,
which zone A's entry does not ask for), and three checks of its own.

| Check | Passes when |
|---|---|
| `request-through-channel` | the caller's request through `ztd-connector-gateway` is answered 200 by the Participant, its body echoed |
| `records-per-hop` | the zone gateway's record carries `peer` (the entry's server name) and the local attested egress Service's address as `upstream`; both attested gateways recorded one channel (the same binding, `mutual_attestation`, TLS 1.3); the allow list recorded `allowed` for the listed peer; the entry recorded the request |
| `allow-list-refuses` | through `ztd-unlisted-gateway` the entry answers 403 `CHAN-ZONE-UNKNOWN` with the `denied` decision: the allow list decides on the zone gateway's own certificate, inside the channel |
| `entry-not-reachable` | `ztd-edge` is `ClusterIP` with no node port, the namespace's one exposed Service is the attested ingress, and a meshed workload of `ztd-m3-b` (its proxy running) given a lane to the entry (both ends) and the listed zone gateway's client certificate, which the entry accepts through the channel, gets no answer and leaves no record at the entry: only the mesh's rule for the entry refuses it (widened to the namespace, the same probe is answered 200) |
| `no-lane-out` | no policy of the zone gateways names an address or selects their accounts out of the cluster, and a pod with the zone gateway's account and labels does not reach zone B's attested ingress (which records no new handshake) |
| `channel-recovers` | with the attested egress pod replaced, its channels cut, the next request is answered 200 without a caller error, over a new channel: a binding other than the first, `mutual_attestation`, recorded at both attested gateways |
| `other-role-unchanged` (b-a) | the B → A upgrades left zone A's attested egress pods and zone B's attested ingress pods as the baseline found them (same pod UIDs, same Deployment generation), and the A → B channels opened before them still carry A → B: four calls answered 200, no new decision at either attested gateway |
| `role-isolation` (b-a) | each role's pods run under the role's own account (`atls-gateway-ingress`, `atls-gateway-egress`) in both zones; beside zone A's entry, given a lane to it at both ends, a meshed pod with the egress role's account and labels gets no answer and leaves no record there, and the same pod with the ingress role's account and labels, the control, is answered |
| `a-b-again` (b-a) | after everything B → A did, zone A's caller is answered 200 through the channel A → B |

Each direction's directory, `a-b/` or `b-a/`, receives `verdict.txt`, `environment.json` (direction, commit,
dirty flag, versions, images), `calls.txt`, the records of each hop (`records-*.jsonl`, `decisions-*.jsonl`; cluster addresses written as the Service they
belong to, `<ztd-atls-gateway-egress>`, `<ztd-participant>`, or `<cluster-address>`, the peer's as `<peer>`), and the
zone files, release values and installer logs of its set-up (`b-a/baseline.json` too); the two-zone proof's own
run is under `atls-gateway/`. Exit status: the number of failed checks of both directions, or 125 when the
set-up of either direction is refused or fails. It needs what
`scripts/verify-atls-gateway/verify.sh` needs, curl, network access for the images and Keycloak's test realm,
and room for two zones with the TRAIN stand-ins (several GiB of memory beyond the host's own load).

Limits: B → A has no TRAIN allow list (zone A's entry admits any peer the channel carries). The zones' evidence is the two-zone
proof's (mock evidence rendered from Git). The trust list is the run's own, published by our TSPA image,
not zone B's. Each entry's server name is its cluster-local name, a zone fact on the zones. `channel-recovers` cuts the
channel by replacing the caller zone's attested egress pod, not by letting the peer's evidence end: that the attested
gateway closes a channel at the end of the peer's evidence is tested in Go (`TestChannelExpires`,
`internal/connectorgateway`); the zone gateway's next request is observed here after the pod's cut only. `verify.sh` expects the
composition as `kind.sh` leaves it: re-run on zones kept from an earlier run (`KEEP=1`), the zone gateway's pooled
channel carries the first request, so `records-per-hop` and `channel-recovers` find no new channel and fail.

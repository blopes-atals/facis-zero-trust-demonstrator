# Deviation texts for the client package, 12 Dec 2026

Five themes (01-05) and eight short texts (06-13). Repository at the integration candidate `0aac0975`.


Eight short texts for the Project Leader, 12 Dec 2026, one per row of `docs/specifications.md` listed in the package index `00-INDEX.md` ("Other deviations declared ...", items 1, 8, 9, 13, 14, 15, 16, 17), per the project lead's decision of 10 Dec 2026 that all enter the package with a short text each, ZT-01 included. Repository read at candidate `0aac0975`; requirement text quoted through the requirements lookup script.

| File | Requirement | Deviation in one line | Approval state |
|---|---|---|---|
| `06-mesh-mode.md` | SRS 2.3.3 (Table 4) | Zones run Istio sidecar with Cilium, ambient with Cilium parked; IONOS runs ambient on Calico (text 01) | ADR-0009 accepted 2026-10-23 by the Technical Design Authority and the Project Leader (header and decision ledger); client agreement not recorded |
| `07-zt55-xds-opening.md` | ZT-55 | Meshed namespaces (ztunnel only on IONOS) reach istiod's xDS port 15012 | On IONOS approved by the Project Leader on 2026-11-18 (ADR-0018); on the participant zones approved by the Project Leader on 2026-12-11, no separate Technical Design Authority approval (recorded at `0aac0975`); client pending |
| `08-zt55-network-layer-only.md` | ZT-55 | Unmeshed management-plane destinations denied at the network layer only | Proposed; Technical Design Authority and Project Leader pending |
| `09-zt55-train-read-through-channel.md` | ZT-55 | Zone A's entry reads TRAIN's public documents through the Connector and the attested channel | Approved by the project lead on 8 Dec 2026, with limits; client pending |
| `10-inter-zone-tls-until-rollout.md` | ZT-26, ZT-25, ZT-31, ZT-35 | Inter-zone application traffic as TLS over public transit until the attested gateways are installed | Declared until the rollout, no approval recorded; window planned 14 Dec 2026, pending the client's confirmation |
| `11-zt27-logs-to-files.md` | ZT-27 | Clarification: logs exported to files, no query service; stated as meeting the criterion | Not a departure per the repository; client acceptance of the reading pending |
| `12-openbao-manual-unseal.md` | TDR, ORCE Automation QA | Manual unseal of OpenBao after a restart outside the lifecycle | Pending the F-07 decision |
| `13-zt01-not-met.md` | ZT-01 | "Not met" on kind and both zones: only the stand-ins' and OpenBao's calls are shown protected | Declared status, no approval recorded; included by the project lead's decision of 10 Dec 2026 |

### Statements that may change before delivery

1. **The zone window** (planned 14 Dec 2026, pending the client's confirmation, `docs/environments/zone-window.md`): if it runs, text 10 closes or shrinks and the "kind only" of text 09 changes.
2. **The zones' mesh proofs (13, 06).** The per-cluster table still cites runs of 2026-10-26 on interim trust domains, while `docs/environments/osc.md` records the zones re-installed on their final names on 2 Dec 2026; a rerun changes the ZT-23/ZT-24 cells, not the ZT-01 cell.
3. **The F-07 decision (12)** and the client's view of the ZT-27 reading (11).
4. **The candidate itself.** Any merge after `0aac0975` can change a cited row.

---

## 01 - Service mesh without SPIRE on the IONOS (demonstrator) cluster

Draft for the Project Leader, due 12 Dec 2026. Rewritten on 10 Dec 2026 after a read-only read of the cluster; updated on 11 Dec 2026 to the integration candidate at `0aac0975` and the project lead's decisions of 10 and 11 Dec. Sources, named at each statement: **the read** (`ionos-read-2026-12-10.md` in this folder; installed state only, no traffic observed); **the candidate** (integration candidate at `0aac0975`, 11 Dec 2026, which holds the branch `opsx/ionos-ambient-mesh`, merged into it on the project lead's decision of 10 Dec, and the branch `dec/candidate-doc-fixes`, merged on 11 Dec; paths below are in it unless marked); **the plan record** (the author's dated record of the lead's decisions); **the ticket** (this work's tracker ticket, read on 10 Dec 2026). Re-checked on 11 Dec against `0aac0975`: every statement that cites the candidate or a path in it. Not re-checked: the read (the cluster's state as of 10 Dec), the ticket and its comments (as read on 10 Dec), the state of the pull request to the main branch, and the header of ADR-0009 (open point 2c). The draft of 10 Dec cited the candidate at `7c4e2ec3`, which did not hold the ambient branch. Requirement quotes come from the requirements lookup script.

---

**Deviation: the IONOS cluster runs an Istio ambient mesh on Calico whose identities come from istiod's CA; no SPIRE is deployed there**

**Source.** SRS ZT-24 (MUST): "Each Kubernetes cluster MUST contain a deployment of SPIRE. The service mesh MUST use SPIRE deployment to provide service identities. Identity verification MUST be based on SPIRE as well." SRS ZT-23 (MUST): "A service mesh MUST be used for inter-service communication within each Kubernetes cluster. This service mesh MUST either be Istio- or Cilium-based." SRS ZT-01: "The secure service mesh SHALL protect communication between all services running for the Demonstrator." SRS 2.3.3 (Table 4, Istio): "Ideally, it SHOULD be applied in ambient mode to reuse the ZT capabilities of Cilium. However, when this is not possible, it MUST be declared how this can be realized with other technologies."

**What departs.** ZT-24 is not met on IONOS: the read finds no SPIRE pod in any namespace and the mesh trust domain `ionos.trust.invalid` under istiod's own CA. The candidate declares the same, with SRS 5.1.2 and ZT-60, which rest on SPIRE (`docs/specifications.md`, row "ZT-24 (MUST), SRS § 5.1.2, ZT-60": "Declared not met on the demonstrator cluster (deviation)"). Its zone file sets `mesh.mode: ambient` and `cni.derogation: calico-ambient`, with "Upstream ambient mode does not support SPIRE, so istiod's CA issues the identities; ZT-24 is declared not met on this cluster" (`deployment/helm/ztd/zones/ionos.yaml`). Against SRS 2.3.3 the mode is ambient, but on the provider's Calico, not Cilium (`docs/specifications.md`, row SRS 2.3.3: "The demonstrator cluster on IONOS runs ambient on Calico without SPIRE, under its own record and the deviation below"). The zones are unchanged (sidecar mode, Cilium, SPIRE).

**Delivered instead.** Per the read: Istio 1.31.4 in ambient mode (`istio-base`, `istio-cni`, `istiod`, `ztunnel`, `zone-policy` 0.2.1; ztunnel and the Istio CNI agent running), Calico as CNI, namespaces `ztd-data` and `ztd-mgmt` labelled `istio.io/dataplane-mode=ambient`, mesh-wide `PeerAuthentication` STRICT. That is, as the project lead asked the text to say on 10 Dec (plan record): mutual TLS STRICT, no SPIRE identities, on Calico. Per the proof record in the candidate: between enrolled workloads, an allowed call over mutual TLS with istiod-issued identities, plaintext refused, lanes outside the allow matrix refused (`docs/evidences/ambient-mesh-demonstrator/2026-11-23.md`). The candidate states ZT-23 on IONOS as "Shown for the services the proof runs", not as met, and ZT-01 as "Not met: no service of the demonstrator runs there yet" (`docs/specifications.md`, per-cluster table); `docs/environments/ionos.md`, stage 7 "The service mesh (ambient, no SPIRE)", describes the install. The TRAIN DNS zone manager is not installed on this cluster: "The TRAIN DNS zone manager's chart (`deployment/helm/train-zone-manager`) is not installed here: the TRAIN DNS runs on zone B" (`docs/environments/ionos.md`, introduction), as the project lead decided on 10 Dec (plan record).

**Why.** "Upstream ambient mode does not support SPIRE; the cluster's CNI is managed by the provider and cannot be replaced; the cluster hosts tooling, not demonstration workloads, and needs no identity toward the participant zones" (`docs/specifications.md`, row ZT-01/ZT-23/ZT-24; detail in `docs/adr/0018-service-mesh-on-the-demonstrator-cluster.md`, Context, and the comments of `deployment/helm/ztd/zones/ionos.yaml`). Sidecar mode with SPIRE would need SPIRE's host-networked agents and CSI driver on a provider-managed cluster (ADR-0018, Context).

**Risk and compensating control.** Identities here are not attested by SPIRE: istiod's CA issues them per service account, in a trust domain not federated with the zones. Traffic from the node's network namespace reaches ambient pods past the mesh, in plaintext (ADR-0018, Consequences). Controls: mesh-wide STRICT mutual TLS (the read; record, section 5); in the two enrolled namespaces an admission policy refuses pods that opt out of the mesh or could reach the host network (record, section 10); no workload here presents an identity to the zones, which export telemetry over mutual TLS with their own CA (ADR-0018, "Why this cluster differs from ADR-0009"). Residual, held only by the cluster's access control: host-network or privileged pods in other namespaces, changes to `istio-system`, access to the node.

The ambient path runs Istio 1.31.4, pinned apart from the zones (`docs/dependencies.md`, row "Istio, ambient mode (the IONOS demonstrator cluster)"; `scripts/install-zone/README.md`, `ISTIO_AMBIENT_VERSION`), inside the range that ISTIO-SECURITY-2026-010 fixes in 1.31.5. The project lead approved 1.31.4 on IONOS "until the cluster changes" on 10 Dec and, after the assessment, kept it "as accepted risk" on 11 Dec (plan record). The assessment (`istio-security-2026-010-ambient.md` in this folder, 11 Dec 2026): of the bulletin's advisories only GHSA-r567-vfff-9c27, an istiod denial of service, clearly applies to this path; the ztunnel advisory GHSA-2crx-44xc-8wq7 does not, since no trust-domain fields or aliases are used; the rendered network policy admits, from outside `istio-system`, only ztunnel to istiod's port 15012, but that it is applied on the cluster was not confirmed (the read does not cover network policies or RBAC). Only the upgrade removes the risk. The candidate records the same assessment and the acceptance (`docs/dependencies.md`, section "Security floor": "Accepted risk, decided by the Project Leader on 10 December 2026 and confirmed on 11 December 2026: the demonstrator cluster stays on 1.31.4, with GHSA-r567-vfff-9c27 open on it, until the cluster moves to 1.31.5"), and adds that the denial of service "also works on port 15010 without credentials" and that whether Calico filters host-network pods was not confirmed.

**Evidence.** The read of 10 Dec 2026. In the candidate: ADR-0018; `docs/specifications.md` (rows SRS 2.3.3, ZT-01/ZT-23/ZT-24, ZT-24/SRS 5.1.2/ZT-60, ADR-0009, per-cluster table); `docs/evidences/ambient-mesh-demonstrator/2026-11-23.md` (every check passed; the run of 2026-11-15 is stated in the pages, its own record is not in the candidate); `docs/environments/ionos.md`, stage 7; `deployment/helm/ztd/zones/ionos.yaml`; `scripts/verify-ambient-mesh/`; `docs/dependencies.md` (the ambient pin, its assessment of 11 Dec and the accepted risk); ADR-0009 (dated note of 11 Dec 2026 on the IONOS cluster). In this folder: `istio-security-2026-010-ambient.md`.

**Approval.** Project Leader: approved on 2026-11-18, in a comment on the ticket: "as Project Leader I approve this deviation", covering ZT-24, SRS 5.1.2 and ZT-60 on IONOS and asking for the CNI derogation; the decision "replaces" the earlier sidecar-with-SPIRE scope "for IONOS only". The candidate repeats it (ADR-0018 header, "Accepted on 2026-11-18 by the Project Leader"; `docs/specifications.md`; `docs/adr/decision-ledger.md`, row "Service mesh on the demonstrator cluster"). On 10 Dec the project lead stated that ADR-0018 is accepted and merged the branch into the candidate, so that the candidate no longer says the opposite (plan record). Technical Design Authority: no approval recorded; the comment says "No separate TDA approval is needed to start", the candidate "No separate approval of the Technical Design Authority is required". Client: "the FACIS written agreement (F-05) is sought in the next F-05 update and not yet recorded" (`docs/specifications.md`); not in a submitted package. Istio 1.31.4 on this path: accepted risk, project lead, 10 and 11 Dec (plan record; recorded in the candidate, `docs/dependencies.md`, as "decided by the Project Leader on 10 December 2026 and confirmed on 11 December 2026"). Not covered: the ZT-25 reading that admits the openings by address ("proposed on 2026-12-03 in the pull request that introduced the check's exact entries; its approval by the Project Leader is pending", `docs/specifications.md`, row ZT-25) and ADR-0018's note of 2026-12-03.

**Closes when.** The candidate reaches the main branch, so the delivered pages declare what the cluster runs; the client's written agreement to a cluster without SPIRE is recorded; the proof is rerun and its record regenerated on the installed design and the final trust domain (the runs are on the interim `ionos.trust.invalid`); and the cluster moves to an Istio release outside the range of ISTIO-SECURITY-2026-010. ADR-0018 reopens if upstream Istio supports SPIRE in ambient mode or the client refuses; the zone file then returns to `mesh.mode: none` (ADR-0018, Consequences).

### Open points

1. **The candidate declares the mesh and the decisions; one reading is still pending.** At `0aac0975` the zone file, `docs/specifications.md`, ADR-0018 and `docs/environments/ionos.md` describe the ambient mesh, as the read shows. The two sentences that lagged the decisions before the branch `dec/candidate-doc-fixes` was merged are now in step: `docs/dependencies.md` records the assessment of the ambient path and Istio 1.31.4 there as accepted risk (see Risk above), and ADR-0009 carries a dated note, "Amended on 11 December 2026", that the IONOS cluster "no longer runs without a mesh" and runs ambient under ADR-0018, its decision for the zones unchanged; `docs/adr/decision-ledger.md` lists ADR-0009 as "Accepted on 2026-10-23 by the Technical Design Authority and the Project Leader". Still pending: the ZT-25 reading of 3 Dec in `docs/specifications.md`. Whether the pull request to the main branch is merged was not re-checked.
2. **Approval, three things unsettled.** (a) "to start" in the comment against "is required" in the candidate: whether a departure from a MUST needs the Technical Design Authority is for the lead to state. (b) The install ran on 15 Nov, before the approval of 18 Nov; the delivery team's question of 20 Nov on the ticket (roll back, or treat that install as the approved one) has no answer there (as read on 10 Dec). (c) ADR-0009's header names another person as Project Leader, beside the Technical Design Authority.
3. **The cluster matches the 23 Nov record, not the candidate.** Istio 1.31.4 in both the read and the record (no difference; the candidate's 1.31.5 is the zones' sidecar pin). `zone-policy` is 0.2.1 on the cluster, the version at the record's commit; the candidate has 0.4.0 (`deployment/helm/zone-policy/Chart.yaml`: mesh default deny, one allow per pair; ADR-0018, note of 2026-12-03), which by that version is not installed and is not proven there ("The install and the proof above predate that; they are rerun with it", `docs/environments/ionos.md`). The record cites commit `268c7c60`, which is not in the candidate; the record carries a note saying so. The releases are at revision 7; the pages record one install.
4. **What the read does not show.** No workload was listed in the two enrolled namespaces and no traffic observed; the proof ran with its own stand-ins. Whether ORCE, the BDD pool or the observability backends are inside the mesh is not shown; the candidate places the backends' namespace outside it (`docs/environments/ionos.md`, "The observability backends"). Network policies and RBAC applied on the cluster were not read, so the limit on istiod's port that the assessment relies on is not confirmed there.

---

## 02 - Routes without Ingress / Gateway API resources

Draft for the Project Leader, due 12 Dec 2026. Repository paths are relative to the integration candidate at commit `0aac0975` (11 Dec 2026); every cited sentence was re-checked there.

---

**Deviation: the attested reverse proxy is configured from chart and zone-file values, not from Ingress or Gateway API resources**

**Source.** SRS ZT-34 (SHALL): "The reverse proxy SHALL accept Kubernetes Ingress or Gateway API resources as configuration, possibly through an additional operator. It further MUST integrate with the service mesh to accept configuration and route inbound traffic to other members."

**What departs.** No component in the candidate reads an Ingress, a Gateway or an HTTPRoute to configure the attested gateway: the tree holds no object or reference of the Gateway API group (`gateway.networking.k8s.io` does not occur in it), and no operator among `cmd/` and `services/`. The Ingress objects that exist belong to ORCE, Keycloak and the application services, not to the attested channel (`deployment/helm/orce/templates/orce.yaml`, `deployment/helm/application-service/templates/ingress.yaml`).

**Delivered instead.** Routes are Helm values. The Connector's zone gateway and the attested gateway are configured by their charts and the zone file: `egress.port`, `egress.callers`, `ingress.upstream`, and per peer its name, server name and CA (`docs/atls-gateway.md`, "Interface for the routing": "Without an operator, the same values are the zone gateway's channel-mode values ..."). The same section fixes the mapping an operator would write (an `HTTPRoute` per peer zone, a `BackendTLSPolicy`, the Gateway's client certificate), so the interface is ready for one. The other clauses of ZT-34 are built: the attested channel runs in a reverse proxy (`cmd/connector-gateway`, Go) that reaches its upstream through the mesh (`docs/atls-gateway.md`, "The process"); proven on kind only (Open point 3).

**Why.** The routing from Ingress or Gateway API resources is separate work built against that interface (`docs/atls-gateway.md`: "This is the interface the routing (from Ingress or Gateway API resources, ZT-34) and a GatewayClass operator build against"); it is not in the candidate. The catalogue row is "pending", evidence basis "none" (`docs/bdd-catalogue.md`, ZT-34).

**Risk and compensating control.** A route changes only through a chart release, not through a Kubernetes resource a team applies. The values are constrained in CI: the admitted caller of the attested egress (`scripts/ci/check-policy-l7-owner.sh`), the addresses a policy may name (`scripts/ci/check-policy-addresses.sh`), the shape of the channel route (`scripts/ci/check-channel-route.sh`). The composition is proven on two kind zones in both directions (`docs/evidences/connector-channel-kind-2026-12-07/README.md`).

**Evidence.** `docs/atls-gateway.md` ("Interface for the routing", "Gateway API mapping"); `docs/specifications.md` (row ZT-34); `docs/adr/decision-ledger.md` (row "Gateway API scope"); `docs/bdd-catalogue.md` (ZT-34); `deployment/helm/atls-gateway/`, `deployment/helm/connector-gateway/`.

**Approval.** Pending. The only recorded state is for the narrower reading (a GatewayClass-scoped operator): "pending confirmation" (`docs/specifications.md`), "Declared reading, pending the client's confirmation" (`docs/adr/decision-ledger.md`). No source records an approval of delivering without the resources.

**Closes when.** The routing reads Gateway API (or Ingress) resources and writes these values, with the ZT-34 scenario passing; or the client accepts values-based configuration for the demonstrator.

### Open points

1. **The declared row and the tree disagree.** `docs/specifications.md` says in the present tense that "A `GatewayClass`-scoped operator translates Gateway and HTTPRoute resources into proxy configuration". The candidate contains no such operator. The row declares a scope reduction of something not delivered; the deviation above (no resources at all) is not declared in `docs/specifications.md`.
2. Whether the routing work lands before delivery. The team plan of 30 Nov gave "routing from Ingress or Gateway API resources, on kind" for 11 Dec to another team member (plan record); that plan is marked superseded in part by a later one this draft could not read. If it lands, this text shrinks to the row's reading (GatewayClass scope, kind only).
3. ZT-34's mesh clause ("integrate with the service mesh to accept configuration") is met on kind only: the attested gateways are not installed on the zones yet (`docs/specifications.md`, row ZT-26/ZT-25/ZT-31/ZT-35, "until the rollout").

---

## 03 - Limits of the CMC (attestation daemon): what is real, what is mock or limited

Draft for the Project Leader, due 12 Dec 2026. Repository paths are relative to the integration candidate at commit `0aac0975` (11 Dec 2026); every cited sentence was re-checked there. "Plan record" is the author's dated record of the lead's decisions (the author's dated notes of the lead's messages in the team chat), outside the repository.

---

**Deviation: the attestation uses the CMC software driver; the evidence is a mock, and six points depart from, or limit, what the SRS words**

**Source.** SRS ZT-31 (MUST): "The report MUST contain the TLS-exporter channel binding"; acceptance criterion: "if additional information besides the attestation report is needed (e.g. an intermediary certificate), it is provided in TRAIN or as part of the attestation response message". SRS ZT-33 (MUST), acceptance criteria: "For any error case in each peer implementation, an error message is sent" and "Error messages are correctly received and lead to connection termination." SRS ZT-35 (MUST): "This hash MUST reflect the launch digest value or equivalent of the endpoint’s attestation report." SRS ZT-71: "A mock attestation is generated as JSON format for any TEE vendor." SRS 5.2.2 itself asks for a report generated "using the mocked TEE", so the mock is required, not a departure.

**What is real.** The attestation component (CMC v0.9.15) is used as published, with no fork (`docs/adr/0010-session-attestation-through-cmcd.md`, decisions 1 and 4). Both ends run a TLS 1.3 handshake with mutual certificates and a mutual attestation through each zone's `cmcd`; any failure refuses the channel (`docs/attested-channel.md`, "What a returned channel guarantees"). The `sw` evidence is produced by CMC's software driver and its signature verifies with OpenSSL (`docs/adr/0011-mock-tee-evidence-format-and-provisioning.md`, decision 2). The rootfs digest in the published measurement is measured from the gateway image each zone pins by digest, and the mock placeholder value now fails for every zone and digest (`docs/attestation-provisioning.md`, "The check").

**What is mock or limited (the departures).**

1. **No TEE, and nothing measures the running container.** The measurement log `cmcd` signs is rendered from Git; only the rootfs half of the published value follows the image, the configuration half is the one declared in the zone file (`docs/attestation-provisioning.md`, "What this does not do"; `docs/adr/0011-...md`, Open items). Admission does not tie the pod to the measured digest: data-plane enforcement is opt-in and off by default (`deployment/admission/README.md`; `deployment/helm/ztd/values.yaml`, `enforceDataPlane: false`).
2. **Vendor profiles are shapes.** Every profile except `sw` is synthetic, marked `"mock": true`, and no CMC verifier accepts it (`docs/adr/0011-...md`, decision 2; `docs/contracts/samples/`).
3. **Channel binding.** The report carries `sha256(TLS exporter ‖ the prover's TLS leaf certificate)`, not the raw exporter; a verifier reading SRS 5.2 literally will not find the exporter in the report (`docs/specifications.md`, row ZT-31 and SRS 5.2).
4. **Trust root of the metadata.** It comes from the receiver's own configuration, neither TRAIN nor the response (`docs/specifications.md`, row ZT-31 second criterion).
5. **Error message (ZT-33).** An error before the request is read by the peer as a request (N6); some closes carry no message; on the peer-error path the message can arrive swapped, without the response, or interleaved (N5) (`docs/specifications.md`, row ZT-33; `docs/attested-channel.md`, "Known CMC v0.9.15 limitations").
6. **Carrier in TRAIN.** TRAIN has no digest field; the measurement rides in an existing `Type`/`Value` pair (`docs/specifications.md`, row ZT-35/ZT-64).

Other limits of the component, not departures from a requirement: one static certificate per channel, no rotation in place (N3); a leaked goroutine per handshake in which the peer answers with an error (N1) and a resource-exhaustion issue in the message framing (N2), both gated by mutual TLS; the enrolment server's TLS 1.2 floor (text 04) (`docs/attested-channel.md`, same table; `deployment/helm/estserver/README.md`).

**Why.** No TEE hardware is in scope (`docs/adr/0011-...md`, decision 2). CMC "provides the measurement functions but no trigger" (same, Open items). The messages and the binding belong to the component, which the wrapper neither sees nor writes; v0.10.8 does not fix N6 (`docs/specifications.md`, row ZT-33).

**Risk and compensating control.** "The evidence reports configured measurements, not what actually runs" (`docs/adr/0011-...md`, Open items). Controls: the published value is checked against the pinned image in CI (`scripts/attestation-provision/check-measurement.sh`); the TRAIN comparison runs after CMC verification (`docs/adr/0011-...md`, 4.4); in every error case neither end keeps a channel and no application data passes against a peer that follows the protocol (`docs/specifications.md`, row ZT-33); the binding construction is stronger than the one the SRS describes (same file, row ZT-31).

**Evidence.** `docs/evidences/cmc-atls-channel-binding/`; `docs/evidences/atls-error-message-close-2026-12-08/README.md`; `docs/evidences/atls-error-message-race-2026-12-08/README.md`; `docs/evidences/attestation-provisioning-kind-2026-11-30/`; `docs/evidences/atls-train-tamper-kind-2026-12-07/README.md`; `docs/evidences/atls-gateway-kind-2026-12-08/`. All on kind or a workstation.

**Approval.** Format (ADR-0011): status "Accepted", decided by the delivery team; towards the client it is one of the readings "not yet part of a submitted" package (`docs/specifications.md`, "Deviation status"), so pending. Carrier: confirmed by the client's technical team on 30 November 2026. Trust root: "approved by the project lead on 8 December 2026". ZT-33: N6, the closes without a message and the relayed text "approved by the project lead on 8 December 2026"; N5 "to be confirmed with the deviation text" (all `docs/specifications.md`). Measurement limits of item 1: accepted by the project lead on 8 December 2026, on condition that the limits are written as they are and added to this text (plan record only: the lead's group message of 8 Dec, 23:13 +01). Channel binding: no approval recorded. Technical Design Authority and client, for the whole: pending. ADR-0010 is still "Proposed".

**Closes when.** TEE hardware enters scope (only the driver and evidence change, `docs/adr/0010-...md`); upstream fixes N5/N6 and the pin moves; the metadata root is published in TRAIN or sent in the response.

### Open points

1. Item 1's admission statement on the zones ("off on the zones' data planes; where on, any signed image is admitted, not only the measured one") is the lead's wording in the plan record. The candidate shows the default (`enforceDataPlane: false`) and no zone file setting it; the deployed state was not read for this draft. ADR-0011's Open items say the link rests on admission admitting only signed digests, which does not hold where enforcement is off.
2. No zone runs `cmcd`, `estserver` or an attested gateway yet: the zone files set the first two to install, the gateways come in the zone window (`docs/environments/zone-window.md`, "Before the window" and step 5). Every proof above is on kind; ADR-0010 says "only that run [on the target cluster] closes them for acceptance".
3. N5: approval "to be confirmed with the deviation text", i.e. by this text. Whether v0.10.8 fixes N5 "was not checked" (`docs/specifications.md`).
4. N2 details are withheld until coordinated disclosure (`docs/attested-channel.md`); the client text should not go beyond the repository's wording.
5. The one-sided modes keep CMC's open close (N8): "a documented limitation of those modes, not part of this departure, not approved"; no gateway uses them (`docs/specifications.md`, row ZT-33).

---

## 04 - TLS 1.3 only, and the endpoints left on TLS 1.2

Draft for the Project Leader, due 12 Dec 2026. Brought up to date from the author's draft of 9 Dec (same structure). Repository paths are relative to the integration candidate at commit `0aac0975` (11 Dec 2026); every cited sentence was re-checked there. "Plan record" is the author's dated record of the lead's decisions (the author's dated notes of the lead's messages in the team chat), outside the repository. The declaration is the row `tls-1-2-endpoints` of `docs/specifications.md` and the row after it. There is no ADR for this.

---

**Deviation: endpoints that still accept TLS 1.2**

**Source.** TDR, "ADR 005 – Security Baseline": "TLS 1.3, RBAC, Secrets for credential storage, log masking."; TDR, QA requirements, Runtime Validation: "TLS 1.3 enforced for all endpoints"; catalogue row TDR-BDD-07 (`docs/bdd-catalogue.md`).

**What departs.** The repository sets every TLS listener the project configures in a zone to refuse TLS versions below 1.3 (`docs/specifications.md`, row `tls-1-2-endpoints`; the settings are listed in `docs/crypto-baseline.md`, Register). This is still to be rolled out to and verified on the zones. Two kinds of endpoint accept TLS 1.2 as well as TLS 1.3, and the project has no setting that changes it. The deviation allows TLS 1.2 and nothing older:

1. The managed Kubernetes API servers of zone A, zone B and the IONOS cluster. The providers run them. On the zones, Gardener has a setting from v1.149 on, which only an administrator of the Gardener project can set. For IONOS no setting is known (`docs/specifications.md`, same row).
2. The enrolment server of the attester (`estserver`, CMC v0.9.15). The minimum version is a constant in the upstream code. Only the zone's attester reaches it, inside the mesh, whose own TLS is 1.3 only, and the metadata it serves is signed (`deployment/helm/estserver/README.md`; `docs/specifications.md`, same row).

**Risk and compensating control.** An API server is reachable from outside its cluster and authenticates every caller; the enrolment server is reached by the attester alone, inside the mesh's TLS 1.3 (`docs/specifications.md`, same row). The probe allows these two endpoints TLS 1.2 and nothing older, and fails on any other listed endpoint that accepts it (`scripts/verify-tls-endpoints/endpoints.yaml`, entries with `deviation: tls-1-2-endpoints`).

**Duration.** Temporary: for an API server until its provider offers the minimum and it is set; for the enrolment server until upstream makes it configurable and the pin moves (`docs/specifications.md`, same row).

**Second declared item, not covered by the acceptance below: the public ingress on IONOS.** It accepts TLS 1.2 until the prepared `TLSOption` is applied: the controller is not installed by this repository, the setting is ready (`deployment/ingress/traefik-tls-options.yaml`) and applying it is an operator's step, "Not yet applied to this cluster"; on 18 Nov 2026 both public hosts accepted TLS 1.2 (`docs/environments/ionos.md`, "TLS 1.3 on the public ingress"). Ends when the option is applied and the `@tls-ingress` scenario passes on the cluster.

**Not covered.** The kubelet of each node and the provider's components in `kube-system` are not measured: "they count neither as met nor as an approved deviation until a decision is recorded" (`docs/specifications.md`, row after `tls-1-2-endpoints`). The other TLS listeners of the IONOS cluster (admission webhooks, feed bridge, telemetry entry) are tested by neither check, "and no approved deviation covers them" (`docs/bdd.md`, "TLS 1.3 on the endpoints of a zone").

**Evidence.** `scripts/verify-tls-endpoints/` (zone endpoints, operator-run); `scripts/verify-tls13/verify.sh` and `features/go/tls-public-ingress.feature` (ingress, on kind); `docs/bdd.md` (the four conditions of TDR-BDD-07); `docs/specifications.md` (row `tls-1-2-endpoints` and Deviation status); `docs/crypto-baseline.md`; `docs/adr/tdr-decisions.md`; `docs/adr/decision-ledger.md`.

**Approval.** API servers and enrolment server: accepted by the project lead, as Project Leader, on 9 December 2026; awaiting the Technical Design Authority, through the deviation package to the client (plan record, the lead's group message of 9 Dec, 10:48 +01, which accepts it as Project Leader and sends it to the client in the deviation package for the Technical Design Authority). The candidate records it in the four places that state the deviation's approval: the row's approval cell in `docs/specifications.md` ("Not approved yet: accepted by the Project Leader on 9 December 2026; the Technical Design Authority's approval is pending, through the deviation package", with its Deviation status in the same sense); `docs/crypto-baseline.md` (enrolment server row); `docs/adr/tdr-decisions.md`; and `docs/adr/decision-ledger.md`. IONOS ingress: declared, not approved. Kubelet and `kube-system`: no decision recorded. TDR-BDD-07 cannot pass before the two-endpoint deviation is approved by both and a passing record exists for each zone (`docs/bdd.md`).

**Closes when.** Each provider sets the API server minimum; upstream makes the enrolment server's minimum configurable; the TLS option is applied on IONOS; a decision on the kubelet and `kube-system` is recorded.

### Open points

1. **The candidate now shows the acceptance, not an approval.** Since the merge of 11 Dec the four places record it: the row's cell, `docs/crypto-baseline.md`, `docs/adr/tdr-decisions.md` and `docs/adr/decision-ledger.md` as "not approved yet: accepted by the Project Leader on 9 December 2026; the Technical Design Authority's approval is pending" (the cell with a capital "Not"), the Deviation status in the same sense in its own words. The commit that records the acceptance in the row was made on 9 Dec as `f293df66`, on the branch with the SPIRE upgrade proof, and the dated record of that proof (`docs/evidences/spire-upgrade-kind-2026-12-09/README.md`, now in the candidate) cites `f293df66` as it was run; the equivalent commit in the candidate is `b54d39c3`. The row's own rule requires the cell to start with "Approved for both endpoints by the Technical Design Authority and the Project Leader on ...", which a Project Leader-only acceptance does not satisfy.
2. The acceptance of 9 Dec names "the managed API and estserver". Whether it covers the IONOS managed API server (same row, "in the same position") is not explicit.
3. "Proven on a local cluster": the earlier draft said so. The candidate holds no committed record of a `verify-tls-endpoints` run (none under `docs/evidences/`); the kind records of 8 Dec are outside the repository.
4. No zone record exists: the zone run cannot pass until `estserver`, the attested ingresses and the zone entries are installed, and Argo CD is re-installed with its minimum, all in or after the zone window (`docs/environments/zone-window.md`, step 3). The enrolment server is not on a zone yet, so its TLS 1.2 floor there is read from the upstream code, not measured.
5. The Gardener version of the zones and whether the administrator will set the minimum are not in the repository.
6. The plan of 30 Nov dated "TLS 1.3 only on every inter-zone, public and control-plane endpoint" for 14 Dec (plan record, superseded in part); the client receives this text the same day.

---

## 05 - Cryptography: the installed baseline and what could not be made to meet the requirement

Draft for the Project Leader, due 12 Dec 2026. Repository paths are relative to the integration candidate at commit `0aac0975` (11 Dec 2026); every cited sentence was re-checked there. "Plan record" is the author's dated record of the lead's decisions (the author's dated notes of the lead's messages in the team chat), outside the repository.

---

**Deviation: places where ZT-50's stated strengths are not met or not set by the project**

**Source.** SRS ZT-50 (MUST): "symmetric encryption MUST use AES-256 or equivalent, asymmetric encryption MUST use RSA-4096 or ECC P-256/P-384, hash functions MUST use SHA-256 or stronger, and TLS configurations MUST follow BSI TR-02102-2. Deprecated algorithms (MD5, SHA-1, RSA < 2048) MUST NOT be used." Acceptance criteria: "No deprecated algorithms present in any component." and "Key lengths documented and auditable."

**What is delivered.** A register of every place the repository generates a key or chooses an algorithm, each row quoting the setting and the file that holds it: ECDSA P-256 for SPIRE, tokens, DPoP, cosign and admission; RSA-4096 for Keycloak's realm keys; AES-256; TLS 1.3 (`docs/crypto-baseline.md`, "Register"). `scripts/check-crypto-baseline.sh` fails on a row outside the accepted list, on a quoted setting that is gone, and on MD5, SHA-1, DES, RC4, DSA, short RSA or `RSA-OAEP` in the Go code and the deployment configuration. `scripts/verify-crypto-baseline/verify.sh` inspects generated keys (admission certificates, SPIRE CA key type, Keycloak realm keys), not on a zone.

**What departs or could not be set** (all `docs/crypto-baseline.md`, sections "Not covered by a baseline mechanism", "What changes on an existing installation", "Not set in this repository"):

1. **TLS 1.3 cipher suite.** The mesh, the ingress and the admission provider negotiate `TLS_AES_128_GCM_SHA256` as well as the AES-256 suite. TR-02102-2 accepts it; ZT-50's "AES-256 or equivalent" is stricter. No chart restricts the suites and Go does not let a server choose them.
2. **Password hashes.** The Connector stores client secrets as bcrypt hashes, and ORCE its passwords; ZT-50's three classes do not name a password hash, and TR-02102-1 recommends Argon2id.
3. **Existing installations keep their keys.** An existing admission TLS Secret is reused with its RSA-2048 keys until replaced; a SPIRE server keeps the CA it has until it rotates out; an OpenBao key that exists is not converted or checked; Keycloak's master realm is not configured by the chart.
4. **Public hosts on IONOS.** Their certificates come from the cluster's ACME issuer or from a TLS Secret supplied to the chart; a handshake with each host on 18 Nov 2026 returned an RSA-2048 certificate, below the RSA-4096 ZT-50 names (not below its deprecated threshold). `docs/crypto-baseline.md` (Register, public ingress row): "nothing in the repository records or repeats that measurement".
5. **Set by others.** istiod's own certificate and CA; Gatekeeper's webhook CA; the enrolment server's TLS 1.2 floor (text 04); the Keycloak import tool's state encryption; TRAIN's DNSSEC keys (ECDSAP256SHA256); the attested channel's cipher suites.

**Why.** The suite, the enrolment server's floor and the generated CAs are fixed by Go, the attestation component, Istio and Gatekeeper, not by a project setting; the IONOS certificates' key type is decided by the issuer or the supplied Secret; replacing keys on a running installation is an operator's step per component (`docs/crypto-baseline.md`, same sections).

**Risk and compensating control.** None of the items above names MD5, SHA-1 or an RSA key below 2048 bits; the gaps are against the strengths ZT-50 names, not its deprecated list. The scan runs on the Go code and the deployment configuration; the attested channel refuses peer keys other than ECDSA P-256/P-384 or RSA of 4096 bits or more (`docs/crypto-baseline.md`, Register, `internal/atls/config.go`). The check's own limit: "it cannot tell that a row is missing, that a quoted setting is in effect, or what an upstream chart or image defaults to. It does not inspect a running zone."

**Evidence.** `docs/crypto-baseline.md`; `scripts/check-crypto-baseline.sh`; `scripts/verify-crypto-baseline/verify.sh`; `docs/bdd-catalogue.md` (ZT-50: "pending", evidence basis "none").

**Approval.** Pending. Only the enrolment server's TLS 1.2 floor (item 5) is declared in `docs/specifications.md`, in the row `tls-1-2-endpoints` under TDR ADR 005 (text 04), and accepted by the project lead as Project Leader on 9 Dec 2026 (plan record; recorded in the candidate in that row and in `docs/crypto-baseline.md`, enrolment server row: "not approved yet: accepted by the Project Leader on 9 December 2026; the Technical Design Authority's approval is pending, through the deviation package"); none of the other items is declared, and no source records an acceptance of them by the Project Leader, the Technical Design Authority or the client.

**Closes when.** An inspection runs against each deployed zone and the IONOS cluster and its record is committed ("Annex row ZT-50 stays open until an inspection runs against a deployed zone"); the old keys of item 3 are replaced; the IONOS issuer issues ECDSA or RSA-4096 certificates; the client accepts items 1, 2 and 5 as conformant with TR-02102 or as deviations.

### Open points

1. **Not declared.** `docs/specifications.md` has no ZT-50 row. If any item above is a deviation, it has to be declared there too.
2. **What the zones hold.** No inspection of a deployed cluster exists. The plan record (read of the zones, 9 Dec 2026) notes the zones' SPIRE CA as self-signed `rsa-2048`, while the register sets `ec-p256` and `docs/environments/osc.md` says both zones were re-installed on 2 December 2026 with a new SPIRE CA. `docs/environments/zone-window.md` ("From which versions") records that read (KeyManager `disk`, a self-signed CA, `ca_ttl` 24h) but not the key type; the two do not agree and it must be read again on the zones.
3. Whether the zones' admission TLS Secrets, OpenBao keys and Keycloak realm keys are the old or the new ones is not recorded anywhere.
4. The IONOS certificate measurement is of 18 Nov 2026 and not repeated.
5. Whether the client reads "AES-256 or equivalent" as excluding the AES-128 suite of TLS 1.3 is not answered in any source.
6. The plan of 30 Nov dated "crypto baseline on the clusters" for 16 Dec (plan record, superseded in part): after this text is due.

---

## 06 - Mesh mode: Istio sidecar with Cilium on the participant zones

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** SRS 2.3.3, Table 4 (Istio): "Ideally, it SHOULD be applied in ambient mode to reuse the ZT capabilities of Cilium. However, when this is not possible, it MUST be declared how this can be realized with other technologies."

**What departs.** On zone A and zone B the mesh is Istio in sidecar mode with Cilium as CNI (`cni.exclusive=false`, one L7 enforcement owner per path); ambient with Cilium is parked. The IONOS demonstrator cluster runs ambient, but on the provider's Calico and without SPIRE, under ADR-0018 (text 01), so no cluster runs ambient with Cilium.

**Why.** With community Istio, ambient mode cannot take SPIRE-issued identities, which ZT-24 and SRS 5.1.2 require, so ADR-0001's pre-approved fallback applies.

**Risk and compensating control.** One proxy per pod instead of a node proxy; identities stay SPIRE-issued, checked on every node by the mesh-identity proof.

**Evidence.** `docs/specifications.md` (row SRS 2.3.3); `docs/adr/0009-service-mesh-mode-istio-sidecar-with-cilium.md` (with its note of 11 Dec 2026); `docs/adr/0018-service-mesh-on-the-demonstrator-cluster.md` (Scope); `deployment/helm/ztd/zones/zone-a.yaml`, `zone-b.yaml` (`mesh.mode: sidecar`), `ionos.yaml` (`mesh.mode: ambient`, `cni.derogation: calico-ambient`).

**Approval.** ADR-0009 accepted on 2026-10-23 by the Technical Design Authority and the Project Leader (its header); proposed after the F-05 package, "carried into its next update" (`docs/specifications.md`, Deviation status): client's written agreement not recorded. The decision ledger (`docs/adr/decision-ledger.md`) lists ADR-0009 as "Accepted on 2026-10-23 by the Technical Design Authority and the Project Leader, supersedes 0001", and ADR-0009 carries a dated note of 11 December 2026 that the IONOS cluster runs ambient under ADR-0018, its decision for the zones unchanged.

**Closes when.** Upstream Istio supports SPIRE identities in ambient mode and the zones move to it, or the client accepts sidecar mode in the next F-05 update.

---

## 07 - Meshed namespaces' opening to istiod's xDS port

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** SRS ZT-55 (MUST): "Management plane components MUST be accessible only via dedicated control channels and MUST NOT be reachable from the data plane network. This separation MUST be enforced at both the Kubernetes network policy layer and the service mesh layer."

**What departs.** On the zones the `meshControlPlane` opening admits every pod of every meshed plane namespace to istiod's xDS port, 15012, and no other. It is no dedicated control channel and has no mesh layer: istiod runs without a proxy. On the IONOS cluster, from outside `istio-system`, only ztunnel is admitted to 15012.

**Why.** The proxies receive their configuration, authorization policies included, over xDS; without it the mesh layer ZT-55 asks for does not exist.

**Risk and compensating control.** On the zones a compromised pod gains an xDS session and can obtain an istiod certificate, which every meshed peer refuses (their root is SPIRE's bundle). istiod's client authentication is Istio's default, not pinned in `deployment/helm/values/istiod.yaml`, not proven.

**Evidence.** `docs/specifications.md` (first ZT-55 row); `docs/architecture.md` ("Declared openings of the network baseline"); `scripts/verify-mesh-identity/README.md`.

**Approval.** On the IONOS cluster: approved by the Project Leader on 2026-11-18 as part of the CNI derogation `calico-ambient` of ADR-0018, with no separate approval of the Technical Design Authority required. On the participant zones: approved by the Project Leader on 2026-12-11, with no separate approval of the Technical Design Authority (the lead's message of 11 Dec, written as Project Leader). Recorded at the candidate in commit `0aac0975`: `docs/specifications.md`, first ZT-55 row, "On the participant zones: approved by the Project Leader on 2026-12-11, with no separate approval of the Technical Design Authority required", and Deviation status, "on the participant zones approved by the Project Leader on 2026-12-11"; `docs/architecture.md`, "Declared openings of the network baseline", "on the participant zones approved by the Project Leader on 2026-12-11". Not yet in a submitted package: client pending.

**Closes when.** The client accepts the opening in the next package update; a follow-up adds the allow-matrix row, pins istiod's client authentication and proves it.

---

## 08 - Unmeshed management-plane destinations denied at the network layer only

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** SRS ZT-55 (MUST): "This separation MUST be enforced at both the Kubernetes network policy layer and the service mesh layer." Acceptance criterion: "Separation enforced at both network policy and service mesh layers."

**What departs.** The management-plane destinations that run without a mesh proxy (the SPIRE server, its controller-manager in the same pod, and istiod on its ports other than xDS) are denied to the data plane by network policy only; their mesh layer is not applicable.

**Why.** The mesh layer is enforced by the destination's proxy, and the identity and mesh control planes run without one by design: meshing them would make them depend on the identities and configuration they issue.

**Risk and compensating control.** One layer instead of two for these destinations. The reachability test probes every port of them from every data-plane namespace and records each refusal at the network layer, never as a mesh denial.

**Evidence.** `docs/specifications.md` (second ZT-55 row); `docs/architecture.md` (allow matrix, the note on denied rows without a mesh proxy); `docs/workload-identity.md` ("Mesh authorization"); `scripts/verify-plane-separation/verify.sh`.

**Approval.** Pending: "proposed, approval of the Technical Design Authority and the Project Leader pending" (`docs/specifications.md`, row and Deviation status). Client pending.

**Closes when.** The Technical Design Authority and the Project Leader approve the reading and the client accepts it in the next package update.

---

## 09 - Zone A's entry reads TRAIN's public documents through the Connector

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** SRS ZT-55 (MUST): "Management plane components MUST be accessible only via dedicated control channels and MUST NOT be reachable from the data plane network."

**What departs.** A data-plane workload of zone A, the TRAIN allow list's reader in the entry `ztd-edge`, reaches zone B's public read-only TRAIN entry (`ztd-train/tspa-public`): a `CONNECT` for `tspa.facis.cloud:443` through zone A's zone gateway, carried by the attested channel to zone B's entry, which ends the tunnel at that fixed Service.

**Why.** The Connector must consume the trust list (ZT-18), TRAIN runs only in zone B, and inter-cluster traffic must use the attested channel (ZT-28).

**Risk and compensating control.** Limits: the exact `CONNECT` authority at both gateways, the fixed destination (never the TSPA's API port), and an entry that answers only `GET` and `HEAD` of four public documents. The tunnel lets all four be read, not only the three the reader requests. The refusals are proven on kind only.

**Evidence.** `docs/specifications.md` (third ZT-55 row); `docs/evidences/connector-channel-trust-list-read-kind-2026-12-08/README.md`; `scripts/ci/check-channel-route.sh`; `docs/environments/osc.md` ("B → A on the zones").

**Approval.** Approved by the project lead on 8 Dec 2026 with these limits, the fourth document included (`docs/specifications.md`, row and Deviation status). Client pending.

**Closes when.** The read runs on the zones after the rollout and the client accepts the reading in the next package update.

---

## 10 - Inter-zone application traffic as TLS over public transit until the rollout

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** SRS ZT-26 (MUST): "appropriate ingress and egress rules MUST be configured to direct traffic to the ZT connector." ZT-25 (MUST): "These policies MUST NOT use insecure and unstable identifiers like an IP address." ZT-31 (MUST), acceptance criterion: "All attestation reports contain the TLS-exporter channel binding for the TLS channel through which they are sent." ZT-35 (MUST): "Connection establishment proceeds only if the hash matches the value in the attestation report."

**What departs.** On the zones, application traffic leaves zone A through the Connector's zone gateway but travels to zone B's entry as TLS over public transit, under a demonstration CA, not over the attested channel; the gateway's egress lane names the peer entry's address.

**Why.** The attested gateways are not installed on the zones yet; until then the peer entry is outside both meshes and a policy can name it only by address.

**Risk and compensating control.** No attestation between zones meanwhile. The composition is rendered by the charts, checked in CI and proven on two kind zones in both directions; the address is given at install, never committed.

**Evidence.** `docs/specifications.md` (row ZT-26/ZT-25/ZT-31/ZT-35); `docs/evidences/connector-channel-kind-2026-12-07/README.md`; `docs/environments/zone-window.md`.

**Approval.** "declared here, until the rollout" (`docs/specifications.md`); no approval recorded. The window is planned for 14 Dec 2026, pending the client's confirmation (`docs/environments/zone-window.md`).

**Closes when.** The composition runs on the zones.

---

## 11 - ZT-27 "OTEL logs available": logs exported to files (clarification)

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** SRS ZT-27 (MUST): "Events MUST be exported from the cluster in a standard format such as Open Telemetry (Otel) traces and metrics". Acceptance criterion: "OTEL logs available."

**What departs.** Nothing, as the repository reads it: the row says "meets the criterion; not a departure". This is a clarification of the reading. The collector on the demonstrator cluster writes every zone's log records as OTLP JSON lines to files on a persistent volume, one per zone, rotated with bounded backups. No log query service is installed.

**Why.** ZT-27 names a backend only for metrics and traces; no source asks for a log query service; Loki is excluded by licence (AGPL-3.0). "Available" is read as exported and kept, not as queryable.

**Risk and compensating control.** If the client reads "available" as queryable, this becomes a departure. The check `logs-exported` finds one request's records by `correlation_id` in its own zone's file only, and shows the files survive a collector restart.

**Evidence.** `docs/specifications.md` (row ZT-27); `docs/adr/0017-central-observability-backends.md`; `scripts/verify-observability/README.md` (`logs-exported`).

**Approval.** None needed as a reading; the client's acceptance is pending: it is among the readings "not yet part of a submitted" package (`docs/specifications.md`, Deviation status).

**Closes when.** The client accepts the reading in the next package update.

---

## 12 - Manual unseal of OpenBao after a restart outside the lifecycle

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** TDR, QA requirements, ORCE Automation QA: "Deploy, redeploy and uninstall must run with zero manual intervention".

**What departs.** Deploy, redeploy and uninstall of a zone run without a manual step, and OpenBao's bootstrap Job unseals the server on install and on a value-changing upgrade. A restart the lifecycle does not cause (eviction, node reboot, out-of-memory kill) leaves the server sealed and not ready until `scripts/secrets/unseal.sh` is run by hand.

**Why.** Automatic unseal needs a key-management backend (cloud KMS, HSM or another OpenBao) that the demonstrator does not operate.

**Risk and compensating control.** Services that need OpenBao stop after such a restart until an operator acts. The step is documented, and the script passes the key on standard input, never on a command line. An operator may adopt the auto-unseal backends of the XFSC reference deployment.

**Evidence.** `docs/specifications.md` (row TDR "zero manual intervention"); `docs/secrets.md` ("After a restart: manual unseal"); `scripts/secrets/unseal.sh`; `scripts/install-zone/install.sh`; `docs/adr/0004-openbao-as-x509-key-value-store.md`.

**Approval.** Pending: "declared here, pending the F-07 decision" (`docs/specifications.md`). F-07, the follow-up requirement of OpenBao's licence exception, was confirmed for the licence on 23 Oct 2026 (ADR-0004); no source records a decision on the unseal.

**Closes when.** The client accepts the manual step under F-07, or an auto-unseal backend is deployed.

---

## 13 - ZT-01 not met on kind and on both zones

Short text for the Project Leader, 12 Dec 2026. Repository at candidate `0aac0975`.

**Source.** SRS ZT-01 (Table 3): "The secure service mesh SHALL protect communication between all services running for the Demonstrator."

**What departs.** The per-cluster table declares ZT-01 "Not met" on the local kind cluster and on zone A and zone B: the mesh-identity proof shows the stand-ins' and the OpenBao server's calls protected, not those of every service of the demonstrator. Some of the demonstrator's own services run on the zones (zone A's token path slice since 7 December 2026, zone B's `ztd-m3-b` slice and its wallet), but no run shows every service protected (`docs/specifications.md` at `00faefea`). IONOS is also "Not met" (text 01).

**Why.** The proof meshes its own stand-ins and OpenBao; ZT-01 is met only when a run shows every service of the demonstrator protected on that cluster.

**Risk and compensating control.** The claim is limited to what was run. ZT-23 and ZT-24 are stated only for the services the proof runs: "Met" on kind by a fresh run, "Shown" on the zones by runs of 2026-10-26 on interim trust domains, not yet acceptance evidence.

**Evidence.** `docs/specifications.md` ("The mesh and SPIRE on each cluster", per-cluster table); `scripts/verify-mesh-identity/README.md`; `docs/environments/osc.md` ("What has been run"); `docs/evidences/token-path-zone-a-2026-12-07/README.md`, a partial fact: that slice's calls in mutual TLS and the direct call refused by the resource's sidecar, from a tree with uncommitted changes, not acceptance evidence.

**Approval.** None recorded; this is a declared status, not an approved deviation. Included in the package by decision of the project lead on 10 Dec 2026 (plan record).

**Closes when.** A run of the proof on that cluster shows every service of the demonstrator protected, and the cell changes to met.

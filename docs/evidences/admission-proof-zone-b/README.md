# Signed-image admission in zone B's `ztd-m3-b`: plan of the proof

**Status: prepared, not run.** No proof pod has been created in the zone. This page holds the plan, the
two manifests, the script that runs them and the state read on 17 December 2026 (UTC)
(`check-2026-12-17/`, reads only). The result is added here after the run.

## What the proof shows, and what it does not

In `ztd-m3-b`, where zone B's data-plane workloads run:

1. a signed pod is admitted and reaches Running **in the mesh**: its sidecar is ready and holds the
   workload's mesh identity;
2. the same pod from an unsigned image is refused **for that reason**, before any pod exists. The
   verifier's code is `ADM-UNSIGNED`, "no valid signature by a trusted key"; the registry holds no
   signature at all for this image (below). A time-out of the verifier does not count.

It is a technical proof with the project's **interim key**, not the client trust chain. It does not
close acceptance:

| Requirement | State |
|---|---|
| ZT-02 | Pending |
| ZT-72 | Implemented; a limited technical PASS in the admission pool of zone A on 21 November 2026 ([record](../admission/zone-a-2026-11-21.md)). Acceptance is open in both zones: it needs the client trust chain, or revised criteria approved by the project lead |

Recorded gaps, accepted for the demonstration:

- Zone A's `ztd-data` is not under admission. Its injected sidecar and the Envoy of
  `ztd-connector-gateway` are unsigned upstream images. Enabling it is a separate change, in an agreed
  stop of its own.
- The management plane `ztd-mgmt` is outside admission in both zones
  ([design](../../umbrella-chart.md)), and so are the platform namespaces.
- `tenant-a` and `tenant-b` (zone A) and `ztd-train`, `ztd-train-writer` and `ztd-wallet` (zone B) are
  outside admission.

## The two pods

`manifests/pod-signed.yaml` and `manifests/pod-unsigned.yaml` differ only in the pod's name and in the
image's repository (`fixtures/app`, `fixtures/unsigned`). Both repositories hold the same image, digest
`sha256:3e9b4b680bfc9fb5269227cffbd6d42be39fbf7c0b908123913864aa4447e764`; only the first is signed. Read
from the registry on 17 December 2026: `fixtures/app` has the signature and attestation tags of that
digest (`.sig`, `.att`), `fixtures/unsigned` has neither.

- The mesh policy refuses the sidecar opt-out in this namespace, so the pod takes the injected sidecar.
  It carries the labels and the annotation of the namespace's own workloads, and its name label matches
  no Service.
- It runs as the `default` service account with no API token mounted, sleeps for 15 minutes and is not
  restarted.
- Checked without the zone: `istioctl kube-inject` (client 1.31.1) with zone B's live injector
  configuration gives this pod the same `istio-validation` and `istio-proxy` containers as the running
  `ztd-participant` pod (image, security context, probes, capture annotations), apart from API-server
  defaults and the values that name the pod.

## Run

From the repository root. `check` only reads; `run` repeats the reads, stops if one fails, then creates
and deletes the two pods. The record directory must not exist.

```bash
docs/evidences/admission-proof-zone-b/tools/prove.sh check <zone B kubeconfig> <record dir>
docs/evidences/admission-proof-zone-b/tools/prove.sh run   <zone B kubeconfig> <record dir>
```

The script works on zone B only: it compares the cluster's `kube-system` UID first, and stops there if it
differs.

| Write of `run`, all in `ztd-m3-b` | Undone by |
|---|---|
| Create pod `ztd-admission-proof-signed` | Deleted by the script, also when it fails or is interrupted; if the deletion fails, the script prints the command below |
| Send the create request of `ztd-admission-proof-unsigned` (expected: refused, nothing stored) | Deleted by the script if it was admitted |
| `exec` in the signed pod's sidecar, to read its certificate's identity and dates | Nothing to undo |

No workload, label, policy or release is changed. If the machine stops during the run:

```bash
kubectl -n ztd-m3-b delete pod ztd-admission-proof-signed ztd-admission-proof-unsigned --ignore-not-found
```

Do not run it while other work changes zone B: the script compares the namespace's other pods before and
after, and a restart caused elsewhere fails the proof.

A request that ends in `ADM-PROVIDER-DOWN`, a webhook failure or a time-out is sent again, up to six
times. If no verdict comes, the proof fails. The refusal counts only when it comes from
`ztd-verified-images` alone, with `ADM-UNSIGNED` alone, and names the unsigned image and no other.

## Record

| File | Holds |
|---|---|
| `verdict.txt` | Cluster, commit, every check with its time, and the verdict |
| `namespace.json` | The namespace and its labels |
| `trust.json` | SHA-256 fingerprint of the key the provider trusts and of the committed interim key; trusted repositories; images admitted without a signature (must be none) |
| `constraints.json`, `webhook.json` | The policy in force: rules, scope, enforcement, failure policy |
| `policy-source.json` | The Git revision the policy is synced from |
| `admission-images.json` | Digests of Gatekeeper and of the verification provider |
| `sidecar.json` | The sidecar image the namespace's pods run |
| `signed-pod.json` | Namespace, phase, declared and running digest of every container, sidecar state |
| `signed-pod-identity.json` | The mesh identity in the sidecar's certificate |
| `signed-create.txt`, `unsigned-create.txt` | Every attempt, with the API server's answer |
| `workloads-before.tsv`, `workloads-after.tsv` | The namespace's other pods and their restarts |

The files hold selected fields, and the API server's answers to the two create requests. Addresses, host
names and local paths are masked; no Secret and no token is read. Review the record before it is committed.

## State read on 17 December 2026 (UTC)

Every read check passed (`check-2026-12-17/verdict.txt`).

| Item | Value |
|---|---|
| Trusted key, SHA-256 of its DER form | `d27dd73a7fb7b2fd6dfc859d3e4b44cd1ceb4898a23b575c0fc3ba607c585914`, the committed interim key |
| Policy revision | `1c9eea7cd24f10b1504ffc7f27646050f5217cac` |
| Rules that deny | `ztd-allowed-repositories`, `ztd-image-digest`, `ztd-naming`, `ztd-verified-images` |
| Sidecar injected in `ztd-m3-b` | `proxy-runtime@sha256:7686c8cb78cf18fb0ddaacd5525aaa8bfda60db78dc42b34c59cdec31d2a2910` |
| Verification provider | `admission-provider@sha256:fd7227229be96e2c5fb5c43bfa46b70b9974821af1f12d40c316938c864c176d` |

The audit count of `ztd-verified-images` is not stable. The committed record shows 0 violations (audit of
00:29:23), but the audit of 00:20:23, read by an earlier `check`, showed 21. Of the 33 audits logged between
00:00 and 00:32, 12 reported violations, 197 in all, and every one was `ADM-PROVIDER-DOWN: verification did
not finish within 1s`: time-outs of the verifier, not unsigned images. Why it is slow was not established.
`check` records the count and does not judge it. During the proof a create can meet the same time-out; the
script then repeats it, and a time-out never counts as the refusal.

Where the live zone differs from this repository:

- `deployment/helm/ztd/zones/zone-b.yaml` still names the interim trust domain `zone-b.trust.invalid`; the
  mesh runs with `zone-b.trust.facis.cloud`, which `check` reads. It also names earlier digests of the
  sidecar (`3b8fe2fb3c11…`) and of the provider (`e54967a2433a…`).
- `ztd-m3-b` is not created by the umbrella chart; its admission label was set on the namespace by hand.
- The policy is synced by Argo CD from the branch `feat/admission-gitops`. The revision is in this
  repository's history; later changes under `deployment/admission` are not in force there.

## What is tested, and what is not yet

`tools/prove_test.sh` runs the script against a simulated `kubectl`, with no cluster: 30 cases. Three may
pass (normal; a time-out followed by the refusal; a create whose answer was lost). The others must not,
among them an admitted unsigned pod, time-outs only, a refusal by another rule or for another image, a
failed or empty read, the wrong cluster or trust domain, and an interruption.

The injected pod's start and the reading of its certificate are exercised for the first time in the zone.

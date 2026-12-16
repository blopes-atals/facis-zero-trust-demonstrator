#!/usr/bin/env bash
# Read only. One JSON line per object of ztd-m3-b: identity, owners, a hash of its content, observed generation,
# readiness, restarts, the image IDs its containers run, and the pods ready behind each EndpointSlice.
# Holds no address and no data; Secrets are not read.
set -euo pipefail
kubectl --context "${ZTD_CONTEXT:?}" -n ztd-m3-b get deploy,ds,sts,rs,job,pod,svc,endpointslices.discovery.k8s.io,sa,cm,netpol,pvc,ciliumnetworkpolicies.cilium.io,authorizationpolicies.security.istio.io,peerauthentications.security.istio.io,envoyfilters.networking.istio.io,serviceentries.networking.istio.io,sidecars.networking.istio.io -o json |
  python3 -c '
import sys
sys.path = [p for p in sys.path if p]  # not from the current directory
import hashlib, json
items = json.load(sys.stdin)["items"]
if not items:
    sys.exit("no objects read")
CLOCKS = ("deployment.kubernetes.io/revision", "endpoints.kubernetes.io/last-change-trigger-time")
for o in sorted(items, key=lambda o: (o["kind"], o["metadata"]["name"])):
    m, st, kind = o["metadata"], o.get("status", {}), o["kind"]
    notes = {k: v for k, v in (m.get("annotations") or {}).items() if k not in CLOCKS}
    content = {k: v for k, v in o.items() if k not in ("metadata", "status")}
    content["labels"], content["annotations"] = m.get("labels"), notes
    ready = restarts = images = endpoints = None
    pinned, generation = "rspf6" in json.dumps(o), m.get("generation")
    if kind in ("Deployment", "StatefulSet"):
        ready = "%s/%s" % (st.get("readyReplicas", 0), o["spec"]["replicas"])
    elif kind == "ReplicaSet":
        ready = "%s/%s" % (st.get("readyReplicas", 0), o["spec"]["replicas"])
        # An old one, scaled to zero, keeps its template and places no pod.
        pinned = pinned and bool(o["spec"]["replicas"] or st.get("replicas"))
    elif kind == "DaemonSet":
        ready = "%s/%s" % (st.get("numberReady", 0), st.get("desiredNumberScheduled"))
    elif kind == "Pod":
        main = st.get("containerStatuses") or []
        every = main + (st.get("initContainerStatuses") or [])
        ok = st.get("phase") == "Running" and main and all(c["ready"] for c in main)
        ready = "%s %s" % (st.get("phase"), "true" if ok else "false")
        restarts = sum(c["restartCount"] for c in every)
        images = {c["name"]: c["imageID"] for c in every}
    elif kind == "EndpointSlice":
        generation = None  # it counts past changes of the endpoints, which are compared themselves
        content["endpoints"] = sorted(o.get("endpoints") or [], key=lambda e: json.dumps(e, sort_keys=True))
        endpoints = sorted("%s %s %s" % tuple((e.get("targetRef") or {}).get(f) for f in ("kind", "name", "uid"))
            for e in content["endpoints"] if (e.get("conditions") or {}).get("ready"))
    print(json.dumps({"kind": kind, "name": m["name"], "uid": m["uid"],
        "owners": sorted("%s %s %s" % (r["kind"], r["name"], r["uid"]) for r in m.get("ownerReferences") or []),
        "generation": generation, "observed": st.get("observedGeneration"),
        "content": hashlib.sha256(json.dumps(content, sort_keys=True).encode()).hexdigest(),
        "release": notes.get("meta.helm.sh/release-name"), "pinned": pinned,
        "ready": ready, "restarts": restarts, "images": images, "endpoints": endpoints}))
'

#!/usr/bin/env bash
# Read only. One JSON line per object of ztd-m3-b: identity, a hash of its content, readiness, restarts.
# Holds no address and no data; Secrets are not read.
set -euo pipefail
kubectl --context "${ZTD_CONTEXT:?}" -n ztd-m3-b get deploy,ds,sts,job,pod,svc,sa,cm,netpol,pvc,ciliumnetworkpolicies.cilium.io,authorizationpolicies.security.istio.io,peerauthentications.security.istio.io,envoyfilters.networking.istio.io,serviceentries.networking.istio.io,sidecars.networking.istio.io -o json |
  python3 -c '
import hashlib, json, sys
items = json.load(sys.stdin)["items"]
if not items:
    sys.exit("no objects read")
for o in sorted(items, key=lambda o: (o["kind"], o["metadata"]["name"])):
    m, st, kind = o["metadata"], o.get("status", {}), o["kind"]
    notes = {k: v for k, v in (m.get("annotations") or {}).items() if k != "deployment.kubernetes.io/revision"}
    content = {k: v for k, v in o.items() if k not in ("metadata", "status")}
    content["labels"], content["annotations"] = m.get("labels"), notes
    ready = restarts = None
    if kind == "Deployment":
        ready = "%s/%s" % (st.get("readyReplicas", 0), o["spec"]["replicas"])
    elif kind == "DaemonSet":
        ready = "%s/%s" % (st.get("numberReady", 0), st.get("desiredNumberScheduled"))
    elif kind == "Pod":
        main = st.get("containerStatuses") or []
        ok = st.get("phase") == "Running" and main and all(c["ready"] for c in main)
        ready = "%s %s" % (st.get("phase"), "true" if ok else "false")
        restarts = sum(c["restartCount"] for c in main + (st.get("initContainerStatuses") or []))
    print(json.dumps({"kind": kind, "name": m["name"], "uid": m["uid"], "generation": m.get("generation"),
        "content": hashlib.sha256(json.dumps(content, sort_keys=True).encode()).hexdigest(),
        "release": notes.get("meta.helm.sh/release-name"), "pinned": "rspf6" in json.dumps(o),
        "ready": ready, "restarts": restarts}))
'

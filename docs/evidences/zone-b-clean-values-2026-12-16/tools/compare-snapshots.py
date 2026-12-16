# compare-snapshots.py [--hooks-ran] before.jsonl after.jsonl : PASS when no object was added, lost, recreated or
# changed, and everything is ready.
# --hooks-ran: only for an isolated rehearsal in which the token store's normal hooks ran. They delete and create the
# two schema objects, so a new UID is accepted for these two, with the same content. Never for production.
import json
import sys

HOOK = {("NetworkPolicy", "ztd-token-store-schema"), ("ServiceAccount", "ztd-token-store-schema")}
# inert leftovers: a Job completed on 27 Oct, and the selected-node annotation of a bound claim
INERT = {("Job", "ztd-connector-schema"), ("PersistentVolumeClaim", "ztd-postgres")}
SAME = ("uid", "owners", "generation", "observed", "content", "restarts", "images", "endpoints")
OBSERVED = ("Deployment", "DaemonSet", "StatefulSet", "ReplicaSet")


def load(name):
    with open(name) as f:
        return {(o["kind"], o["name"]): o for o in map(json.loads, f)}


args = sys.argv[1:]
hooks_ran = args[:1] == ["--hooks-ran"]
a, b = (load(f) for f in args[hooks_ran:])
if not a or not b:
    sys.exit("RESULT: FAIL, an empty snapshot")
bad = 0


def fail(*words):
    global bad
    bad += 1
    print("FAIL", *words)


for k in sorted(set(a) - set(b)):
    fail("missing after:", *k)
for k in sorted(set(b) - set(a)):
    fail("new object (possible duplicate):", *k)
for k in sorted(set(a) & set(b)):
    x, y = a[k], b[k]
    recreated = hooks_ran and k in HOOK
    for f in SAME:
        if x[f] != y[f] and not (recreated and f in ("uid", "generation")):
            fail(*k, f, "changed" if f == "content" else "%s -> %s" % (x[f], y[f]))
    if k in HOOK:
        print("hook", *k, "same UID" if x["uid"] == y["uid"] else "new UID")
for k in sorted(HOOK - set(b)):
    fail("the schema object is absent:", *k)
for k, o in sorted(b.items()):
    if o["kind"] in OBSERVED and o["observed"] != o["generation"]:
        fail(*k, "generation", o["generation"], "observed", o["observed"])
    if o["ready"] is not None:
        r = o["ready"]
        if not (r.endswith(" true") if o["kind"] == "Pod" else r.split("/")[0] == r.split("/")[1]):
            fail(*k, "not ready:", r)
    if o["pinned"] and k not in INERT:
        fail(*k, "still names the removed node")
print("objects before=%d after=%d same UID=%d" % (len(a), len(b), sum(a[k]["uid"] == b[k]["uid"] for k in set(a) & set(b))))
print("RESULT:", "FAIL" if bad else "PASS")
sys.exit(bool(bad))

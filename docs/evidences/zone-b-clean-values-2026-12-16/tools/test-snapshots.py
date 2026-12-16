# test-snapshots.py : no cluster. Runs snapshot.sh on made-up objects through a stand-in kubectl, changes one thing
# at a time, and checks what compare-snapshots.py says, with and without --hooks-ran.
import copy
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCHEMA, NODE = "ztd-token-store-schema", "node-rspf6"


def obj(kind, name, owner=None, status=None, **body):
    meta = {"name": name, "uid": "uid-%s-%s" % (kind, name), "generation": 2}
    if owner:
        meta["ownerReferences"] = [{"kind": owner[0], "name": owner[1], "uid": "uid-%s-%s" % owner}]
    return dict({"kind": kind, "metadata": meta, "status": status or {}}, **body)


def replicaset(name, replicas, node):
    return obj("ReplicaSet", name, ("Deployment", "app"), {"observedGeneration": 2, "replicas": replicas, "readyReplicas": replicas},
               spec={"replicas": replicas, "template": {"spec": {"nodeSelector": node}}})


def container(name, image):
    return {"name": name, "ready": True, "restartCount": 0, "imageID": "registry/%s@sha256:%s" % (name, image)}


BASE = [
    obj("ServiceAccount", SCHEMA),
    obj("NetworkPolicy", SCHEMA, spec={"egress": ["database"]}),
    obj("ServiceAccount", "app"),
    obj("Deployment", "app", status={"observedGeneration": 2, "readyReplicas": 1}, spec={"replicas": 1}),
    replicaset("app-old", 0, {"kubernetes.io/hostname": NODE}),
    replicaset("app-new", 1, {}),
    obj("Pod", "app-new-1", ("ReplicaSet", "app-new"), {"phase": "Running", "containerStatuses": [container("app", "1")],
        "initContainerStatuses": [container("init", "1")]}, spec={}),
    obj("EndpointSlice", "app-x", ("Service", "app"), addressType="IPv4", endpoints=[{"addresses": ["pod-address"],
        "conditions": {"ready": True}, "targetRef": {"kind": "Pod", "name": "app-new-1", "uid": "uid-Pod-app-new-1"}}]),
]
where = {(o["kind"], o["metadata"]["name"]): i for i, o in enumerate(BASE)}


def at(kind, name, *path):
    """A change that sets BASE[kind name][path[:-1]] to path[-1]."""
    def change(items):
        o = items[where[kind, name]]
        for p in path[:-2]:
            o = o[p]
        o[path[-2]] = path[-1]
    return change


def both(*changes):
    return lambda items: [c(items) for c in changes]


def retry_clock(items):
    items[where["EndpointSlice", "app-x"]]["metadata"].update(
        generation=9, annotations={"endpoints.kubernetes.io/last-change-trigger-time": "later"})


sa_uid = at("ServiceAccount", SCHEMA, "metadata", "uid", "other")
np_uid = at("NetworkPolicy", SCHEMA, "metadata", "uid", "other")
pod, ready = ("Pod", "app-new-1"), ("EndpointSlice", "app-x", "endpoints", 0, "conditions", "ready", False)
# what changed, the change, the verdict, the verdict with --hooks-ran
CASES = [
    ("nothing", lambda items: None, "PASS", "PASS"),
    ("only the UID of the schema ServiceAccount", sa_uid, "FAIL", "PASS"),
    ("only the UID of the schema NetworkPolicy", np_uid, "FAIL", "PASS"),
    ("the UIDs of both schema objects", both(sa_uid, np_uid), "FAIL", "PASS"),
    ("UID and content of the schema NetworkPolicy", both(np_uid, at("NetworkPolicy", SCHEMA, "spec", "egress", [])), "FAIL", "FAIL"),
    ("the schema ServiceAccount is gone", lambda items: items.pop(where["ServiceAccount", SCHEMA]), "FAIL", "FAIL"),
    ("the UID of another ServiceAccount", at("ServiceAccount", "app", "metadata", "uid", "other"), "FAIL", "FAIL"),
    ("the UID of a ReplicaSet", at("ReplicaSet", "app-old", "metadata", "uid", "other"), "FAIL", "FAIL"),
    ("a new ReplicaSet", lambda items: items.append(replicaset("app-newer", 0, {})), "FAIL", "FAIL"),
    ("the owner of a ReplicaSet", at("ReplicaSet", "app-new", "metadata", "ownerReferences", 0, "uid", "other"), "FAIL", "FAIL"),
    ("a pod loses its owner", at(*pod, "metadata", "ownerReferences", []), "FAIL", "FAIL"),
    ("a generation not observed yet", at("Deployment", "app", "status", "observedGeneration", 1), "FAIL", "FAIL"),
    ("generation and observed generation together", both(at("Deployment", "app", "metadata", "generation", 3),
        at("Deployment", "app", "status", "observedGeneration", 3)), "FAIL", "FAIL"),
    ("the image a container runs, same pod", at(*pod, "status", "containerStatuses", 0, "imageID", "registry/app@sha256:2"), "FAIL", "FAIL"),
    ("the image of an init container", at(*pod, "status", "initContainerStatuses", 0, "imageID", "registry/init@sha256:2"), "FAIL", "FAIL"),
    ("an endpoint no longer ready", at(*ready), "FAIL", "FAIL"),
    ("an endpoint that is another pod", at("EndpointSlice", "app-x", "endpoints", 0, "targetRef", "uid", "other"), "FAIL", "FAIL"),
    ("only the clock and the counter of an EndpointSlice", retry_clock, "PASS", "PASS"),
]


def snapshot(folder, name, items):
    with open(folder + "/items.json", "w") as f:
        json.dump({"items": items}, f)
    env = dict(os.environ, PATH=folder + ":" + os.environ["PATH"], ZTD_CONTEXT="none")
    with open(folder + "/" + name, "w") as f:
        subprocess.run(["bash", HERE + "/snapshot.sh"], env=env, stdout=f, check=True)


def verdict(folder, *flags):
    run = subprocess.run([sys.executable, HERE + "/compare-snapshots.py", *flags, folder + "/before", folder + "/after"],
                         stdout=subprocess.PIPE, universal_newlines=True)
    got = run.stdout.splitlines()[-1].replace("RESULT: ", "")
    return got if run.returncode == (got == "FAIL") else "broken"


wrong = 0
with tempfile.TemporaryDirectory() as folder:
    with open(folder + "/kubectl", "w") as f:
        f.write('#!/usr/bin/env bash\ncat "$(dirname "$0")/items.json"\n')
    os.chmod(folder + "/kubectl", 0o700)
    snapshot(folder, "before", BASE)
    print("%-52s %-10s %s" % ("changed between the two snapshots", "default", "--hooks-ran"))

    def row(name, want):
        global wrong
        got = verdict(folder), verdict(folder, "--hooks-ran")
        wrong += got != want
        print("%-52s %-10s %s%s" % (name, *got, "" if got == want else "   WRONG, expected %s %s" % want))

    for name, change, strict, hooks in CASES:
        items = copy.deepcopy(BASE)
        change(items)
        snapshot(folder, "after", items)
        row(name, (strict, hooks))
    # A selector for the removed node: inert in a ReplicaSet scaled to zero (every case above), not in one with pods.
    live = copy.deepcopy(BASE)
    live[where["ReplicaSet", "app-new"]] = replicaset("app-new", 1, {"kubernetes.io/hostname": NODE})
    snapshot(folder, "before", live)
    snapshot(folder, "after", live)
    row("nothing, but a ReplicaSet with pods names the node", ("FAIL", "FAIL"))
print("RESULT:", "%d wrong" % wrong if wrong else "PASS, %d cases" % (len(CASES) + 1))
sys.exit(bool(wrong))

# check-hooks.py <recorded hooks>: exactly the four known hooks; prints the one image of both Jobs.
# check-hooks.py <recorded hooks> <live List>: every recorded field of the ServiceAccount and the
# NetworkPolicy has the same value live.
import json
import sys

import yaml

KNOWN = {
    ("NetworkPolicy", "ztd-token-store-schema"): "pre-install,pre-upgrade,pre-delete",
    ("ServiceAccount", "ztd-token-store-schema"): "pre-install,pre-upgrade",
    ("Job", "ztd-token-store-migrate"): "pre-install,pre-upgrade",
    ("Job", "ztd-token-store-drop"): "pre-delete",
}


def missing(want, live, path=""):
    if isinstance(want, dict) and isinstance(live, dict):
        return [p for k, v in want.items() for p in missing(v, live.get(k), path + "/" + str(k))]
    if isinstance(want, list) and isinstance(live, list) and len(want) == len(live):
        return [p for i, (a, b) in enumerate(zip(want, live)) for p in missing(a, b, "%s/%d" % (path, i))]
    return [] if json.dumps(want, sort_keys=True) == json.dumps(live, sort_keys=True) else [path]  # 1 is not true


with open(sys.argv[1]) as f:
    hooks = {(o["kind"], o["metadata"]["name"]): o for o in yaml.safe_load_all(f) if o}
found = {k: o["metadata"]["annotations"]["helm.sh/hook"] for k, o in hooks.items()}
if found != KNOWN:
    sys.exit("unexpected hooks: %s" % found)
if len(sys.argv) == 2:
    images = {c["image"] for k, o in hooks.items() if k[0] == "Job" for c in o["spec"]["template"]["spec"]["containers"]}
    if len(images) != 1:
        sys.exit("the Jobs use %d images" % len(images))
    print(images.pop())
    sys.exit()
with open(sys.argv[2]) as f:
    live = {(o["kind"], o["metadata"]["name"]): o for o in json.load(f)["items"]}
bad = ["%s %s" % (k[0], p) for k in KNOWN if k[0] != "Job" for p in missing(hooks[k], live.get(k))]
if bad:
    sys.exit("live differs from the recorded hook: %s" % bad)
print("schema ServiceAccount and NetworkPolicy: as recorded")

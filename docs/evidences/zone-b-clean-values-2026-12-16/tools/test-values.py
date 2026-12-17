# test-values.py : no cluster. What check-values.py and compare.py say when one value keeps its look and changes its type.
import copy
import datetime
import json
import os
import subprocess
import sys
import tempfile

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
APPROVED = {"schema": {"dropOnUninstall": True, "keep": False}, "replicas": 1, "port": "1", "flag": "true", "list": [1, True]}
DEFAULTS = {"schema": {"dropOnUninstall": False, "keep": True, "jobs": 1}, "debug": False, "name": ""}
COMPUTED = dict(APPROVED, schema={"dropOnUninstall": True, "keep": False, "jobs": 1}, debug=False, name="")
# what changed, where, the new value (None: nothing changes), in the approved values too or only in the defaults
CASES = [
    ("nothing", (), None, True),
    ("schema.dropOnUninstall: true -> 1", ("schema", "dropOnUninstall"), 1, True),
    ("schema.dropOnUninstall: true -> 1.0", ("schema", "dropOnUninstall"), 1.0, True),
    ('schema.dropOnUninstall: true -> "true"', ("schema", "dropOnUninstall"), "true", True),
    ("schema.keep: false -> 0", ("schema", "keep"), 0, True),
    ("replicas: 1 -> true", ("replicas",), True, True),
    ("replicas: 1 -> 1.0", ("replicas",), 1.0, True),
    ('replicas: 1 -> "1"', ("replicas",), "1", True),
    ('port: "1" -> 1', ("port",), 1, True),
    ('flag: "true" -> true', ("flag",), True, True),
    ("list[0]: 1 -> true", ("list", 0), True, True),
    ("list[1]: true -> 1", ("list", 1), 1, True),
    ("a default, schema.jobs: 1 -> true", ("schema", "jobs"), True, False),
    ("a default, debug: false -> 0", ("debug",), 0, False),
]


def changed(values, where, new):
    values = copy.deepcopy(values)
    if where:
        o = values
        for p in where[:-1]:
            o = o[p]
        o[where[-1]] = new
    return values


def says(folder, rehearsed, recorded=None, computed=None):
    files = {"rehearsed": {"config": rehearsed, "chart": {"values": DEFAULTS}}, "recorded": recorded, "computed": computed}
    for name, value in files.items():
        with open("%s/%s" % (folder, name), "w") as f:
            json.dump(value, f)
    with open(folder + "/approved", "w") as f:
        yaml.safe_dump(APPROVED, f)
    names = ["rehearsed", "approved"] + (["recorded", "computed"] if recorded else [])
    run = subprocess.run([sys.executable, HERE + "/check-values.py"] + [folder + "/" + n for n in names],
                         stderr=subprocess.PIPE, universal_newlines=True)
    return "PASS" if run.returncode == 0 else "FAIL" if run.stderr.startswith("the ") else "broken"


def manifest(folder, values, date=None):
    for name, v in (("a", dict(APPROVED, date=date or "")), ("b", dict(values, date=str(date) if date else ""))):
        with open("%s/%s" % (folder, name), "w") as f:
            yaml.safe_dump({"kind": "ConfigMap", "metadata": {"name": "x"}, "spec": v}, f)
    run = subprocess.run([sys.executable, HERE + "/compare.py", folder + "/a", "--", folder + "/b"], stdout=subprocess.PIPE,
                         universal_newlines=True, check=True)
    return "PASS" if run.stdout.endswith("differences=0\n") else "FAIL"


wrong = 0
DATE = datetime.date(2026, 12, 17)
with tempfile.TemporaryDirectory() as folder:
    print("%-42s %-10s %-10s %-10s %s" % ("changed", "rehearsed", "recorded", "computed", "manifest"))
    for name, where, new, given in CASES:
        want = "FAIL" if where else "PASS"
        computed = says(folder, APPROVED, APPROVED, changed(COMPUTED, where, new))
        got = [computed]
        if given:
            other = changed(APPROVED, where, new)
            got = [says(folder, other), says(folder, APPROVED, other, COMPUTED), computed, manifest(folder, other)]
        bad = got != [want] * len(got)
        wrong += bad
        print("%-42s %-10s %-10s %-10s %s%s" % (name, *(got if given else ["-", "-", computed, "-"]), "   WRONG, expected " + want if bad else ""))
    got = manifest(folder, APPROVED, DATE)
    wrong += got != "FAIL"
    print("%-42s %-10s %-10s %-10s %s" % ("a date in a manifest -> the same as text", "-", "-", "-", got))
print("RESULT:", "%d wrong" % wrong if wrong else "PASS, %d cases" % (len(CASES) + 1))
sys.exit(bool(wrong))

# check-values.py <rehearsed release JSON> <approved values>                       before the write
# check-values.py <rehearsed release JSON> <approved values> <recorded JSON> <computed JSON>     after it
# The rehearsed and the recorded values are the approved ones, and the computed ones are the approved package's
# defaults with them on top, as Helm merges them. A null would delete a key in Helm; there is none in these charts,
# and one is refused. Compared as canonical JSON, which keeps the types: to Python 1 == True and 1 == 1.0.
import json
import sys

import yaml


def canonical(value):
    return json.dumps(value, sort_keys=True, allow_nan=False)


def merge(defaults, given):
    if isinstance(given, dict):
        defaults = defaults if isinstance(defaults, dict) else {}
        return {k: merge(defaults.get(k), given[k]) if k in given else defaults[k] for k in {**defaults, **given}}
    if given is None:
        sys.exit("a null value")
    return given


def load(name):
    with open(name) as f:
        return json.load(f)


rehearsed = load(sys.argv[1])
with open(sys.argv[2]) as f:
    approved = yaml.safe_load(f)
if canonical(rehearsed["config"]) != canonical(approved):
    sys.exit("the rehearsed values are not the approved ones")
expected = merge(rehearsed["chart"]["values"] or {}, approved)
if len(sys.argv) > 3:
    if canonical(load(sys.argv[3])) != canonical(approved):
        sys.exit("the recorded values are not the approved ones")
    if canonical(load(sys.argv[4])) != canonical(expected):
        sys.exit("the computed values are not the approved package's")

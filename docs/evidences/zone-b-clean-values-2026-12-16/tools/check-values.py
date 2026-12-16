# check-values.py <rehearsed release JSON> <approved values> <recorded values> <recorded computed values>
# The recorded values are the approved ones, and the computed ones are the approved package's defaults with them on
# top, as Helm merges them. A null would delete a key in Helm; there is none in these charts, and one is refused.
import json
import sys

import yaml


def merge(defaults, given):
    if isinstance(given, dict):
        defaults = defaults if isinstance(defaults, dict) else {}
        return {k: merge(defaults.get(k), given[k]) if k in given else defaults[k] for k in {**defaults, **given}}
    if given is None:
        sys.exit("a null value")
    return given


with open(sys.argv[1]) as f:
    rehearsed = json.load(f)
approved, recorded, computed = (yaml.safe_load(open(f)) for f in sys.argv[2:])
if rehearsed["config"] != approved:
    sys.exit("the rehearsed values are not the approved ones")
if recorded != approved:
    sys.exit("the recorded values are not the approved ones")
if computed != merge(rehearsed["chart"]["values"] or {}, approved):
    sys.exit("the computed values are not the approved package's")

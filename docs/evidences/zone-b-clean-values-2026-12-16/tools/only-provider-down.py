# Exit 0 when the failure text on stdin is the admission provider's timeout and nothing else. Every part of it,
# split on lines and on the `&&` Helm joins errors with, must be that message behind known prefixes. A
# conflict, another policy, a wait that timed out or any text not known here is refused.
import re
import sys

PREFIX = r"""(?:Error(?:\ from\ server\ \(Forbidden\))?:\ |UPGRADE\ FAILED:\ |(?:Upgrade|Release)\ "[a-z0-9-]+"\ failed:\ 
|pre-upgrade\ hooks\ failed:\ |warning:\ Hook\ pre-upgrade\ \S+\ failed:\ |server-side\ apply\ failed\ for\ object\ \S+\ \S+,\ Kind=\w+:\ )*"""
TIMEOUT = r"""admission\ webhook\ "validation\.gatekeeper\.sh"\ denied\ the\ request:\ 
\[ztd-verified-images\]\ ADM-PROVIDER-DOWN:\ verification\ did\ not\ finish\ within\ \d+m?s"""
ONLY = re.compile(PREFIX + TIMEOUT, re.X)
NOTE = re.compile(r"Warning: EnvoyFilter exposes internal implementation details .*")

parts = [p.strip() for p in re.split(r"\n|&&", sys.stdin.read())]
parts = [p for p in parts if p and not NOTE.fullmatch(p)]
if not parts or not all(ONLY.fullmatch(p) for p in parts):
    sys.exit("not only the admission provider's timeout")

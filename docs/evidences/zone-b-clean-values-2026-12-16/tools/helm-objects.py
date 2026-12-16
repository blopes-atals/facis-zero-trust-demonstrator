# stdin: rendered YAML. stdout: a JSON List carrying the ownership metadata Helm itself adds. argv: release namespace
import sys,yaml,json
r,ns=sys.argv[1:3]; L=[]
for o in yaml.safe_load_all(sys.stdin):
    if not o: continue
    m=o["metadata"]; m.setdefault("namespace",ns); m["annotations"]={**(m.get("annotations") or {}),"meta.helm.sh/release-name":r,"meta.helm.sh/release-namespace":ns}
    m["labels"]={**(m.get("labels") or {}),"app.kubernetes.io/managed-by":"Helm"}; L.append(o)
json.dump({"apiVersion":"v1","kind":"List","items":L},sys.stdout)

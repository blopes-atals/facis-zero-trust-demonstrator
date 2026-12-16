# stdin: one Helm release Secret (json). Writes the chart it holds to argv[1]; after --reuse-values the chart's
# values.yaml includes the user values. Prints names and hashes, never values.
import sys,json,base64,gzip,os,hashlib
os.umask(0o077)
s=json.load(sys.stdin); raw=base64.b64decode(base64.b64decode(s["data"]["release"]))
r=json.loads(gzip.decompress(raw)); c=r["chart"]; out=sys.argv[1]
def w(n,b):
    p=os.path.normpath(os.path.join(out,n))
    if not p.startswith(os.path.normpath(out)+os.sep): sys.exit("path outside the output: "+n)
    os.makedirs(os.path.dirname(p),exist_ok=True); open(p,"wb").write(b)
w("Chart.yaml",json.dumps(c["metadata"],indent=1).encode())
w("values.yaml",json.dumps(c.get("values") or {},indent=1).encode())
if c.get("schema"): w("values.schema.json",base64.b64decode(c["schema"]))
for f in (c.get("templates") or [])+(c.get("files") or []): w(f["name"],base64.b64decode(f["data"]))
print(r["name"],"v%d"%r["version"],c["metadata"]["name"],c["metadata"]["version"],"deps=",c["metadata"].get("dependencies"),"templates=",[(t["name"],hashlib.sha1(b"blob %d\0"%len(base64.b64decode(t["data"]))+base64.b64decode(t["data"])).hexdigest()[:9]) for t in c["templates"]])

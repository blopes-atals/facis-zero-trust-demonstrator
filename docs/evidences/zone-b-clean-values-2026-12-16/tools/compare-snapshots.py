# compare-snapshots.py before.jsonl after.jsonl : PASS when nothing but the two schema hook objects was recreated.
import sys,json
HOOK={("NetworkPolicy","ztd-token-store-schema"),("ServiceAccount","ztd-token-store-schema")}
# inert leftovers: a Job completed on 27 Oct, and the selected-node annotation of a bound claim
INERT={("Job","ztd-connector-schema"),("PersistentVolumeClaim","ztd-postgres")}
def load(f):
    d={}
    for l in open(f):
        o=json.loads(l); d[(o["kind"],o["name"])]=o
    return d
a,b=load(sys.argv[1]),load(sys.argv[2]); bad=0
if not a or not b: sys.exit("RESULT: FAIL, an empty snapshot")
def say(ok,*m):
    global bad; bad+=not ok; print("ok  " if ok else "FAIL",*m)
for k in sorted(set(a)-set(b)): say(False,"missing after:",*k)
for k in sorted(set(b)-set(a)): say(False,"new object (possible duplicate):",*k)
for k in sorted(set(a)&set(b)):
    x,y=a[k],b[k]
    if x["content"]!=y["content"]: say(False,*k,"content changed")
    if k in HOOK: say(True,*k,"hook object,","recreated as expected" if x["uid"]!=y["uid"] else "same UID"); continue
    if x["uid"]!=y["uid"]: say(False,*k,"UID changed")
    for f in ("generation","restarts"):
        if x[f]!=y[f]: say(False,*k,f,x[f],"->",y[f])
for k,o in sorted(b.items()):
    if o["ready"] is not None:
        r=o["ready"]; ok=r.endswith(" true") if o["kind"]=="Pod" else r.split("/")[0]==r.split("/")[1]
        if not ok: say(False,*k,"not ready:",r)
    if o["pinned"] and k not in INERT: say(False,*k,"still names the removed node")
print("objects before=%d after=%d same UID=%d"%(len(a),len(b),sum(a[k]["uid"]==b[k]["uid"] for k in set(a)&set(b)))); print("RESULT:","FAIL" if bad else "PASS"); sys.exit(bool(bad))

# argv: admitted List (server dry run), live List. Any difference outside bookkeeping is reported; exit 1 when there is one.
import sys,json
def load(f):
    d=json.load(open(f)); d=d["items"] if d.get("kind")=="List" else [d]
    return {(o["kind"],o["metadata"]["name"]):o for o in d}
def flat(o,p=""):
    if isinstance(o,dict) and o: return {a:b for k,v in o.items() for a,b in flat(v,p+"/"+k).items()}
    if isinstance(o,list) and o: return {a:b for i,v in enumerate(o) for a,b in flat(v,p+"/%d"%i).items()}
    return {p:o}
def clean(o):
    o=json.loads(json.dumps(o)); [o["metadata"].pop(k,None) for k in("managedFields","resourceVersion")]; o.pop("status",None); return flat(o)
a,l=load(sys.argv[1]),load(sys.argv[2]); n=0
for k,o in a.items():
    if k not in l: print("  NOT LIVE",*k); n+=1; continue
    x,y=clean(l[k]),clean(o)
    for p in sorted(set(x)|set(y)):
        if json.dumps(x.get(p))!=json.dumps(y.get(p)): print("  %s/%s %s: %r -> %r"%(*k,p,x.get(p),y.get(p))); n+=1
print("  objects=%d generation and UID compared, differences=%d"%(len(a),n)); sys.exit(bool(n))

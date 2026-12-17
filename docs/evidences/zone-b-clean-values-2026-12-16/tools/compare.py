import sys,yaml,json
def load(*fs):
    d={}
    for f in fs:
        for o in yaml.safe_load_all(open(f)):
            if not o: continue
            k=(o["kind"],o["metadata"].get("namespace","-"),o["metadata"]["name"]); assert k not in d,("duplicate",k); d[k]=o
    return d
def flat(o,p=""):
    if isinstance(o,dict) and o: return {a:b for k,v in o.items() for a,b in flat(v,p+"/"+str(k)).items()}
    if isinstance(o,list) and o: return {a:b for i,v in enumerate(o) for a,b in flat(v,p+"/%d"%i).items()}
    return {p:o}
i=sys.argv.index("--"); a=load(*sys.argv[1:i]); b=load(*sys.argv[i+1:]); n=0
for k in sorted(set(a)|set(b)):
    if k not in a or k not in b: print("  OBJECT only in",("new" if k not in a else "stored"),*k); n+=1; continue
    x,y=flat(a[k]),flat(b[k])
    for p in sorted(set(x)|set(y)):
        if json.dumps(x.get(p,"<absent>"),default=repr)!=json.dumps(y.get(p,"<absent>"),default=repr): print("  %s/%s %s: %r -> %r"%(k[0],k[2],p,x.get(p,"<absent>"),y.get(p,"<absent>"))); n+=1
print("  objects stored=%d new=%d, differences=%d"%(len(a),len(b),n))

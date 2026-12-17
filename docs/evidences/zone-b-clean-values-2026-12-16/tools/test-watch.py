# test-watch.py : no cluster, about a minute. What the gate of watch-pods.py says when a stand-in kubectl serves a
# quiet namespace, a pod that is born and gone, and every way in which a watch can end.
import json
import os
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
# $SERVE/<n> says what the n-th watch does; without it the namespace is quiet.
KUBECTL = r'''
import json, os, re, sys, time
serve = os.environ["SERVE"]
url = sys.argv[-1]
POD = {"name": "app-1", "uid": "uid-1"}
def now():
    if os.path.exists(serve + "/count"): return "1000"
    return "1" if os.path.exists(serve + "/still") else str(time.time_ns() // 1000000)  # one count of versions for every answer, as in a real server
if "watch=1" not in url:
    if os.path.exists(serve + "/no-list"): sys.exit("Unable to connect to pod-address")
    print(json.dumps({"metadata": {"resourceVersion": now()}, "items": [{"metadata": POD, "status": {"podIP": "pod-address"}}]})); sys.exit()
n = len(os.listdir(serve + "/asked")) + 1
version, seconds = re.search(r"resourceVersion=(\d+).*timeoutSeconds=(\d+)", url).groups()
open("%s/asked/%d" % (serve, n), "w").write(version)
def send(kind, at=None, **meta):
    meta["resourceVersion"] = at or now()
    print(json.dumps({"type": kind, "object": {"metadata": meta, "spec": {"nodeName": "node-name"}, "status": {"podIP": "pod-address"}}}), flush=True)
def born_and_gone(owner):
    meta = dict(name="new-1", uid="uid-new", ownerReferences=[{"kind": "Job", "name": owner}])
    send("ADDED", **meta); send("DELETED", **meta)
does = ""
for name in (str(n), "all"):
    if os.path.exists(serve + "/" + name): does = open(serve + "/" + name).read(); break
if does == "stall": time.sleep(60)
if does == "early": sys.exit()
if does == "exit": sys.exit("Unable to connect to pod-address")
def gone(end="\n"): print(json.dumps({"type": "ERROR", "object": {"kind": "Status", "code": 410}}), end=end, flush=True)
HTTP_410 = "Error from server (Expired): too old resource version: 1 (538)"
# A 410 that meets something else: the timer (the stand-in hangs until it is killed), a pod, a version that is no number
if does == "http-410+hang": print(HTTP_410, file=sys.stderr, flush=True); time.sleep(60)
if does == "410+hang": gone(end=""); time.sleep(60)
if does == "pod+410": born_and_gone("other"); gone(); sys.exit()
if does == "410+pod": gone(); born_and_gone("other"); sys.exit()
if does == "pod+http-410+hang": born_and_gone("other"); print(HTTP_410, file=sys.stderr, flush=True); time.sleep(60)
if does == "pod+410+hang": born_and_gone("other"); gone(end=""); time.sleep(60)
if does == "word+410": send("BOOKMARK", at="word"); gone(); sys.exit()
if does in ("410", "500"): print(json.dumps({"type": "ERROR", "object": {"kind": "Status", "code": int(does)}}), flush=True); sys.exit()
# What kubectl 1.37 prints when the answer to the request itself is HTTP 410, and for another error that quotes one
if does == "http-expired": sys.exit(HTTP_410)
if does == "http-gone": sys.exit("Error from server (Gone): too old resource version: 1 (538)")
if does == "http-410": sys.exit("Error from server: the server responded with the status code 410 but did not return more information")
if does == "http-500": sys.exit('Error from server (InternalError): an error on the server ("(Expired) boom") has prevented the request from succeeding')
if does == "late": time.sleep(0.6)
if does in ("pod", "late"): born_and_gone("other")
if does == "hook": born_and_gone("ztd-token-store-migrate")
if does == "gone": send("DELETED", **POD)
if does in ("changed", "busy"): send("MODIFIED", **POD)
time.sleep(int(seconds) - 0.1)
if does == "stale": send("BOOKMARK", at=version)
elif does == "999": send("BOOKMARK", at="999")
elif does == "word": send("BOOKMARK", at="word")
elif does not in ("silent", "busy"): send("BOOKMARK")
time.sleep(0.1)
'''


class Watch:
    def __init__(self, folder, **serves):
        self.folder, self.serve = folder, folder + "/serve"
        os.makedirs(self.serve + "/asked")
        for n, does in serves.items():
            with open("%s/%s" % (self.serve, n.lstrip("_")), "w") as f:
                f.write(does)
        with open(folder + "/kubectl", "w") as f:
            f.write('#!/usr/bin/env bash\nexec "%s" "%s/kubectl.py" "$@"\n' % (sys.executable, folder))
        with open(folder + "/kubectl.py", "w") as f:
            f.write(KUBECTL)
        os.chmod(folder + "/kubectl", 0o700)
        self.env = dict(os.environ, SERVE=self.serve, PATH=folder + ":" + os.environ["PATH"])

    def start(self):
        self.run = subprocess.Popen([sys.executable, HERE + "/watch-pods.py", "run", self.folder + "/watch", "none", "1"],
                                    env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
        return self

    def asked(self, n):
        until = time.time() + 20
        while len(os.listdir(self.serve + "/asked")) < n and time.time() < until:
            time.sleep(0.02)
        return self

    def ended(self):
        try:
            self.out = self.run.communicate(timeout=20)[0]
        except subprocess.TimeoutExpired:
            self.run.kill()
            self.out = self.run.communicate()[0] + "still running"
        return self

    def gate(self, *how, resumed=0):
        run = subprocess.run([sys.executable, HERE + "/watch-pods.py", "gate", self.folder + "/watch", "none", str(resumed), *how],
                             env=self.env, stderr=subprocess.PIPE, universal_newlines=True)
        return run.stderr.strip() or "PASS"


wrong = 0
DEAD = "the watch of the pods is interrupted: "
LOST = "the watch of the pods is lost: the server no longer has the events since the last one seen"
ALSO = "; a pod was also born or gone: ADDED new-1, DELETED new-1"
SILENT = "the watch of the pods is not confirmed: no bookmark from the server since the question"
ENDS = {"early", "exit", "410", "500", "stall", "http-expired", "http-gone", "http-410", "http-500"}
NEW = "a pod was born or gone since the watch began: ADDED new-1, DELETED new-1"


def row(name, got, want):
    global wrong
    wrong += got != want
    print("%-64s %s%s" % (name, got, "" if got == want else "   WRONG, expected " + want))


def case(name, want, *how, **serves):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder, **serves).start()
        if set(serves.values()) & ENDS:
            w.ended()
        else:
            w.asked(3)
        row(name, w.gate(*how), want)
        for base, _, files in os.walk(folder + "/watch"):
            for f in files:
                with open(os.path.join(base, f)) as text:
                    held = text.read()
                if not f.endswith(".err") and ("pod-address" in held or "node-name" in held):
                    row("   %s holds an address or a node" % f, "yes", "no")
        w.run.kill()
        w.run.wait()


case("a quiet namespace", "PASS")
case("a known pod changes", "PASS", _2="changed")
case("a pod is born and gone between two snapshots", NEW, _2="pod")
case("a known pod is gone", "a pod was born or gone since the watch began: DELETED app-1", _1="gone")
case("the pod of the token store's migration Job", NEW, _2="hook")
case("the same with --hooks-ran", "PASS", "--hooks-ran", _2="hook")
case("another pod with --hooks-ran", NEW, "--hooks-ran", _2="pod")
case("the server closes the watch early", DEAD + "the watch was closed early", _2="early")
case("kubectl fails", DEAD + "kubectl failed with exit 1", _2="exit")
case("the server sends an error", DEAD + "the server sent an error", _2="500")
case("the connection hangs", DEAD + "the server did not close the watch in time", _2="stall")
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder, _2="word").start().ended()
    row("a bookmark without a number", w.gate(), DEAD + "the watch failed: ValueError")
    w.start()
    row("   it is not kept: started again, the watch goes on", w.gate(resumed=1) if w.asked(4) else "", "PASS")
    w.run.kill()
    w.run.wait()
case("an error that only quotes a 410", DEAD + "kubectl failed with exit 1", _2="http-500")
case("a pod is born and gone after the question, in the open segment", NEW, _3="late")
case("segments closed in time, exit 0, but no bookmark", SILENT, _all="silent")
case("segments closed in time, with a bookmark of an older version", SILENT, _all="stale")
case("the same when only the number of digits tells them apart", SILENT, _all="999", count="")
case("segments with another event, but no bookmark", SILENT, _all="busy")
case("no bookmark in one segment, one in the next", "PASS", _3="silent")
case("a pod is born and gone in segments without a bookmark", SILENT + ALSO, _all="silent", _2="pod")
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder).start().asked(2)
    row("the watch runs", w.gate(), "PASS")
    w.run.send_signal(signal.SIGSTOP)
    row("   frozen right after that proof, asked again", w.gate(), SILENT)
    w.run.kill()
    w.run.wait()
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder).start().asked(2)
    open(w.serve + "/no-list", "w").close()
    row("the server does not answer the question", w.gate(), "the watch of the pods is not confirmed: the server did not give its present version")
    w.run.kill()
    w.run.wait()
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder, still="").start().asked(2)
    row("a server on which nothing at all happens", w.gate(), "PASS")
    w.run.send_signal(signal.SIGSTOP)
    began = time.monotonic()
    row("   the watch frozen right after that proof, asked again", w.gate(), SILENT)
    row("   the gate gives up within twice a segment and its grace", "yes" if time.monotonic() - began < 10 else "no", "yes")
    w.run.kill()
    w.run.wait()
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder, _2="exit")
    os.mkdir(folder + "/watch")
    with open(folder + "/watch/kubectl.err", "w") as f:
        f.write("Error from server (Expired): an older line, not of this segment\n")
    w.start().ended()
    row("an older 410 in kubectl.err, then another error", w.gate(), DEAD + "kubectl failed with exit 1")
for form in ("410", "http-expired", "http-gone", "http-410"):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder, _2=form).start().ended()
        row("the events are no longer there: %s" % ("in the stream" if form == "410" else form), w.gate(), LOST)
        w.start().ended()
        row("   started again", w.out.strip(), "STOP: the watch is lost: what happened meanwhile cannot be known")
        row("   and asked again", w.gate(), LOST)
# A 410 wins over whatever it meets, in every order: the watch is lost, the gate says so first, and it never resumes.
for name, also, serves in (("410 when it is opened, and the timer", "", dict(_2="http-410+hang")),
                           ("410 in the stream, and the timer", "", dict(_2="410+hang")),
                           ("a pod, then 410 in the same stream", ALSO, dict(_2="pod+410")),
                           ("410, then a pod in the same stream", "", dict(_2="410+pod")),
                           ("a pod, then 410 when the next one is opened", ALSO, dict(_2="pod", _3="http-expired")),
                           ("a pod, then 410 when it is opened, and the timer", ALSO, dict(_2="pod", _3="http-410+hang")),
                           ("a pod, 410 printed and the timer, one segment", ALSO, dict(_2="pod+http-410+hang")),
                           ("a pod, 410 in the stream and the timer, one segment", ALSO, dict(_2="pod+410+hang")),
                           ("a version that is no number, then 410", "", dict(_2="word+410"))):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder, **serves).start().ended()
        row(name, w.gate(), LOST + also)
        w.start().ended()
        row("   started again", w.out.strip().split("\n")[-1], "STOP: the watch is lost: what happened meanwhile cannot be known")
for does in ("http-410+hang", "410+hang"):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder, _2=does).start().asked(2)
        time.sleep(0.5)
        w.run.send_signal(signal.SIGTERM)
        w.ended()
        row("%s, and the watch is stopped by hand" % does, w.gate(), LOST)
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder, _2="exit", _3="pod").start().ended().start().asked(4)
    w.run.kill()
    w.run.wait()
    row("a pod, then the watch is killed: both are said", w.gate(resumed=1), DEAD + "it does not run" + ALSO)
for name, number, want in (("the watch is killed", signal.SIGKILL, DEAD + "it does not run"),
                           ("the watch is stopped by hand", signal.SIGINT, DEAD + "the watch was stopped by hand"),
                           ("its terminal is closed", signal.SIGHUP, DEAD + "the watch was stopped by hand")):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder).start().asked(2)
        w.run.send_signal(number)
        w.ended()
        row(name, w.gate(), want)
with tempfile.TemporaryDirectory() as folder:
    row("the watch was never started", Watch(folder).gate(), "the watch of the pods was never started")
for name, after, want in (("interrupted, then resumed: nothing missed", "", "PASS"),
                          ("interrupted, a pod comes and goes meanwhile, then resumed", "pod", NEW)):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder, _2="exit", _3=after).start().ended()
        row("   before it is resumed", w.gate(), DEAD + "kubectl failed with exit 1")
        w.start().asked(4)
        if not after:
            row("   asked by a step that began before that", w.gate(), "the watch of the pods was interrupted and resumed during this step: its other checks are too old")
        row(name, w.gate(resumed=1), want)
        with open(w.serve + "/asked/2") as a, open(w.serve + "/asked/3") as b:
            row("   it resumes from the last version seen", "yes" if a.read() == b.read() else "no", "yes")
        w.run.kill()
        w.run.wait()
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder, _2="410").start().ended()
    os.remove(folder + "/watch/state.json")
    w.start().ended()
    row("lost, its state deleted, then started again", w.out.strip(), "STOP: the state of this watch is gone: what happened meanwhile cannot be known")
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder).start().asked(1)
    first = w.run
    w.start().ended()
    row("a second watch beside the first", w.out.strip(), "STOP: this watch is already running")
    open(folder + "/watch/stop", "w").close()
    first.wait(timeout=20)
    row("ended by 'end'", w.gate(), "the watch of the pods is ended")
print("RESULT:", "%d wrong" % wrong if wrong else "PASS")
sys.exit(bool(wrong))

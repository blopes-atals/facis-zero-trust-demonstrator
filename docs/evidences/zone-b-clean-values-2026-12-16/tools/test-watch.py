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
POD = {"name": "app-1", "uid": "uid-1", "resourceVersion": "100"}
if "watch=1" not in url:
    print(json.dumps({"metadata": {"resourceVersion": "100"}, "items": [{"metadata": POD, "status": {"podIP": "pod-address"}}]})); sys.exit()
n = len(os.listdir(serve + "/asked")) + 1
version, seconds = re.search(r"resourceVersion=(\d+).*timeoutSeconds=(\d+)", url).groups()
open("%s/asked/%d" % (serve, n), "w").write(version)
def send(kind, **meta):
    print(json.dumps({"type": kind, "object": {"metadata": meta, "spec": {"nodeName": "node-name"}, "status": {"podIP": "pod-address"}}}), flush=True)
def born_and_gone(owner, at):
    meta = dict(name="new-1", uid="uid-new", ownerReferences=[{"kind": "Job", "name": owner}])
    send("ADDED", resourceVersion=str(at + 1), **meta); send("DELETED", resourceVersion=str(at + 2), **meta)
try: does = open("%s/%d" % (serve, n)).read()
except OSError: does = ""
at = int(version)
if does == "stall": time.sleep(60)
if does == "early": sys.exit()
if does == "exit": sys.exit("Unable to connect to pod-address")
if does in ("410", "500"): print(json.dumps({"type": "ERROR", "object": {"kind": "Status", "code": int(does)}}), flush=True); sys.exit()
if does == "late": time.sleep(0.6)
if does in ("pod", "late"): born_and_gone("other", at)
if does == "hook": born_and_gone("ztd-token-store-migrate", at)
if does == "gone": send("DELETED", resourceVersion=str(at + 1), **{k: v for k, v in POD.items() if k != "resourceVersion"})
if does == "changed": send("MODIFIED", resourceVersion=str(at + 1), **{k: v for k, v in POD.items() if k != "resourceVersion"})
time.sleep(int(seconds))
send("BOOKMARK", resourceVersion=str(at + 10))
'''


class Watch:
    def __init__(self, folder, **serves):
        self.folder, self.serve = folder, folder + "/serve"
        os.makedirs(self.serve + "/asked")
        for n, does in serves.items():
            with open("%s/%s" % (self.serve, n[1:]), "w") as f:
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
        self.out = self.run.communicate(timeout=20)[0]
        return self

    def gate(self, *how):
        run = subprocess.run([sys.executable, HERE + "/watch-pods.py", "gate", self.folder + "/watch", *(how or ("wait",))],
                             stderr=subprocess.PIPE, universal_newlines=True)
        return run.stderr.strip() or "PASS"


wrong = 0
DEAD = "the watch of the pods is interrupted: "
NEW = "a pod was born or gone since the watch began: ADDED new-1, DELETED new-1"


def row(name, got, want):
    global wrong
    wrong += got != want
    print("%-64s %s%s" % (name, got, "" if got == want else "   WRONG, expected " + want))


def case(name, want, *how, **serves):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder, **serves).start()
        if serves and set(serves.values()) & {"early", "exit", "410", "500", "stall"}:
            w.ended()
        else:
            w.asked(3)
        row(name, w.gate(*how), want)
        for base, _, files in os.walk(folder + "/watch"):
            for f in files:
                with open(os.path.join(base, f)) as text:
                    held = text.read()
                if f != "kubectl.err" and ("pod-address" in held or "node-name" in held):
                    row("   %s holds an address or a node" % f, "yes", "no")
        w.run.kill()
        w.run.wait()


case("a quiet namespace", "PASS")
case("the same, asked without waiting", "PASS", "now")
case("a known pod changes", "PASS", _2="changed")
case("a pod is born and gone between two snapshots", NEW, _2="pod")
case("a known pod is gone", "a pod was born or gone since the watch began: DELETED app-1", _1="gone")
case("the pod of the token store's migration Job", NEW, _2="hook")
case("the same with --hooks-ran", "PASS", "wait", "--hooks-ran", _2="hook")
case("another pod with --hooks-ran", NEW, "wait", "--hooks-ran", _2="pod")
case("the server closes the watch early", DEAD + "the watch was closed early", _2="early")
case("kubectl fails", DEAD + "kubectl failed with exit 1", _2="exit")
case("the server sends an error", DEAD + "the server sent an error", _2="500")
case("the connection hangs", DEAD + "the server did not close the watch in time", _2="stall")
case("the events are no longer there", "the watch of the pods is lost: the server no longer has the events since the last one seen", _2="410")
case("a pod is born and gone after the question, in the open segment", NEW, _3="late")
SILENT = DEAD + "no answer from it"
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder).start().asked(3)
    w.run.send_signal(signal.SIGSTOP)
    row("the watch is frozen after a proof, asked to wait", w.gate(), SILENT)
    time.sleep(1)
    row("the same, asked without waiting, when the proof is old", w.gate("now"), SILENT)
    with open(folder + "/watch/state.json") as f:
        state = json.load(f)
    state["proven"] = time.time() + 600
    with open(folder + "/watch/state.json", "w") as f:
        json.dump(state, f)
    row("the same after the clock was set back ten minutes", w.gate("now"), SILENT)
    row("   and asked to wait", w.gate(), SILENT)
    w.run.kill()
    w.run.wait()
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder, _3="exit", _4="late").start().ended().start().asked(4)
    row("just resumed, the missed events not replayed yet", w.gate("now"), SILENT)
    w.run.kill()
    w.run.wait()
for name, number, want in (("the watch is killed", signal.SIGKILL, DEAD + "it does not run"),
                           ("the watch is stopped by hand", signal.SIGINT, DEAD + "the watch was stopped by hand"),
                           ("its terminal is closed", signal.SIGHUP, DEAD + "the watch was stopped by hand")):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder).start().asked(2)
        w.run.send_signal(number)
        w.ended()
        row(name, w.gate("now"), want)
with tempfile.TemporaryDirectory() as folder:
    row("the watch was never started", Watch(folder).gate(), "the watch of the pods was never started")
for name, after, want in (("interrupted, then resumed: nothing missed", "", "PASS"),
                          ("interrupted, a pod comes and goes meanwhile, then resumed", "pod", NEW)):
    with tempfile.TemporaryDirectory() as folder:
        w = Watch(folder, _2="exit", _3=after).start().ended()
        row("   before it is resumed", w.gate(), DEAD + "kubectl failed with exit 1")
        w.start().asked(4)
        row(name, w.gate(), want)
        with open(w.serve + "/asked/2") as a, open(w.serve + "/asked/3") as b:
            row("   it resumes from the last version seen", "yes" if a.read() == b.read() == "110" else "no", "yes")
        w.run.kill()
        w.run.wait()
with tempfile.TemporaryDirectory() as folder:
    w = Watch(folder, _2="410").start().ended().start().ended()
    row("lost, then started again", w.out.strip(), "STOP: the watch is lost: what happened meanwhile cannot be known")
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
    row("ended by 'end'", w.gate("now"), "the watch of the pods is ended")
print("RESULT:", "%d wrong" % wrong if wrong else "PASS")
sys.exit(bool(wrong))

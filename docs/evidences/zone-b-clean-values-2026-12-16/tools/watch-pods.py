# Read only. Has a pod of ztd-m3-b been born or gone since the watch began, also between two snapshots?
#   watch-pods.py run <dir> <context> <seconds>      keeps watching until <dir>/stop exists; run again, it resumes
#   watch-pods.py gate <dir> wait|now [--hooks-ran]  exit 0 only when the watch proves that none was
# It lists the pods once, then watches from that resource version in short segments, each from the last version
# seen. Only a segment that the server closed in time counts: silence alone proves nothing. Anything else is an
# interruption. Resuming replays what was missed; when the server no longer has it, the watch is lost for good.
# Writes names, UIDs and owners, no address and no node; kubectl's own errors, in kubectl.err, can hold an address.
import fcntl
import json
import os
import signal
import subprocess
import sys
import threading
import time

PODS = "/api/v1/namespaces/ztd-m3-b/pods"
# The pod of this Job comes and goes when the token store's normal hooks run, which is never on production.
HOOK = "Job ztd-token-store-migrate"


def path(name):
    return os.path.join(sys.argv[2], name)


def read(name):
    with open(path(name)) as f:
        return json.load(f)


def write(name, value):
    with open(path(name + ".new"), "w") as f:
        json.dump(value, f)
    os.replace(path(name + ".new"), path(name))


def note(text):
    print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), text, flush=True)


def grace(seconds):
    return max(seconds / 2, 2)


def segment(context, state, baseline):
    """One watch. Returns None when the server closed it in time, else why it is an interruption."""
    seconds = state["seconds"]
    url = "%s?watch=1&allowWatchBookmarks=true&resourceVersion=%s&timeoutSeconds=%d" % (PODS, state["version"], seconds)
    began, late = time.monotonic(), threading.Event()
    with open(path("kubectl.err"), "a") as err:
        kubectl = subprocess.Popen(["kubectl", "--context", context, "get", "--raw", url], stdout=subprocess.PIPE, stderr=err)

    def expire():
        late.set()
        kubectl.kill()

    timer = threading.Timer(seconds + grace(seconds), expire)
    timer.start()
    try:
        for line in kubectl.stdout:
            event = json.loads(line)
            kind, meta = event["type"], event["object"].get("metadata", {})
            if kind == "ERROR":
                if event["object"].get("code") == 410:
                    state["state"] = "lost"
                    return "the server no longer has the events since the last one seen"
                return "the server sent an error"
            if kind != "BOOKMARK" and (kind == "DELETED" or meta["uid"] not in baseline):
                seen = {"type": kind, "name": meta["name"], "uid": meta["uid"],
                        "owners": ["%s %s" % (o["kind"], o["name"]) for o in meta.get("ownerReferences") or []]}
                with open(path("events.jsonl"), "a") as f:
                    f.write(json.dumps(seen) + "\n")
                note("POD %(type)s %(name)s %(uid)s" % seen)
            state["version"] = meta["resourceVersion"]
            write("state.json", state)
        code = kubectl.wait()
    finally:
        timer.cancel()
        kubectl.kill()
        kubectl.wait()
    if late.is_set():
        return "the server did not close the watch in time"
    if code:
        return "kubectl failed with exit %d" % code
    if time.monotonic() - began < seconds - 0.2:
        return "the watch was closed early"
    return None


def run(context, seconds):
    os.makedirs(sys.argv[2], exist_ok=True)
    lock = open(path("lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit("STOP: this watch is already running")
    if os.path.exists(path("stop")):
        sys.exit("STOP: this watch was ended")
    if os.path.exists(path("state.json")):
        state, baseline = read("state.json"), read("baseline.json")
        if state["state"] == "lost":
            sys.exit("STOP: the watch is lost: what happened meanwhile cannot be known")
        state["proven"] = 0  # nothing counts until what was missed has been replayed
        note("the watch resumes where it stopped")
    elif os.path.exists(path("baseline.json")):
        sys.exit("STOP: the state of this watch is gone: what happened meanwhile cannot be known")
    else:
        with open(path("kubectl.err"), "a") as err:
            listed = json.loads(subprocess.run(["kubectl", "--context", context, "get", "--raw", PODS],
                                               stdout=subprocess.PIPE, stderr=err, check=True).stdout)
        baseline = {p["metadata"]["uid"]: p["metadata"]["name"] for p in listed["items"]}
        write("baseline.json", baseline)
        state = {"version": listed["metadata"]["resourceVersion"], "proven": 0, "closed": 0}
        note("watching %d pods" % len(baseline))
    state.update(state="watching", seconds=seconds, why="")
    write("state.json", state)
    why = "the watch was stopped by hand"
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, signal.default_int_handler)
    try:
        while not os.path.exists(path("stop")):
            began = time.time()
            why = segment(context, state, baseline)
            if why:
                break
            state["proven"] = began + seconds  # the server did not close it before this
            state["closed"] += 1
            write("state.json", state)
            why = "the watch was stopped by hand"
        else:
            why = ""
    except KeyboardInterrupt:
        pass
    except Exception as e:
        why = "the watch failed: %s" % type(e).__name__
    if not why:
        state["state"] = "ended"
        write("state.json", state)
        note("the watch ended")
        return
    state["why"] = why
    if state["state"] != "lost":
        state["state"] = "interrupted"
    write("state.json", state)
    note("INTERRUPTED: " + why)
    sys.exit(1)


def running():
    with open(path("lock")) as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError:
            return True
    return False


def gate(wait, hooks_ran):
    asked, closed = time.time(), None
    while True:
        if not os.path.exists(path("state.json")):
            sys.exit("the watch of the pods was never started")
        state = read("state.json")
        seen = []
        if os.path.exists(path("events.jsonl")):
            with open(path("events.jsonl")) as f:
                seen = [json.loads(line) for line in f if line.endswith("\n")]
        seen = [e for e in seen if not (hooks_ran and e["owners"] == [HOOK])]
        if seen:
            sys.exit("a pod was born or gone since the watch began: " + ", ".join(sorted({"%(type)s %(name)s" % e for e in seen})))
        if state["state"] != "watching":
            sys.exit("the watch of the pods is " + ": ".join(filter(None, (state["state"], state["why"]))))
        if not running():
            sys.exit("the watch of the pods is interrupted: it does not run")
        limit = state["seconds"] + 2 * grace(state["seconds"])
        # wait: a segment that closed after the question, by the clock and by the count, in case the clock was moved.
        # now: the last one closed no longer ago than one can take.
        if closed is None:
            closed = state["closed"]
        if wait and state["closed"] > closed and state["proven"] >= asked:
            return
        if not wait and asked - limit <= state["proven"] <= asked:
            return
        if not wait or time.time() - asked > limit:
            sys.exit("the watch of the pods is interrupted: no answer from it")
        time.sleep(0.2)


if sys.argv[1] == "run":
    run(sys.argv[3], int(sys.argv[4]))
else:
    gate(sys.argv[3] == "wait", "--hooks-ran" in sys.argv[4:])

# Read only. Has a pod of ztd-m3-b been born or gone since the watch began, also between two snapshots?
#   watch-pods.py run <dir> <context> <seconds>      keeps watching until <dir>/stop exists; run again, it resumes
#   watch-pods.py resumed <dir>                      how many times it was resumed
#   watch-pods.py gate <dir> <context> <resumed> [--hooks-ran]
#                                                    exit 0 only when the server confirms, after this question, that none
#                                                    was, and the watch was not resumed since <resumed> was read
# It lists the pods once, then watches from that resource version in short segments, each from the last version
# seen. The proof is a BOOKMARK: the server's word that it has sent every event up to that version. The gate reads the
# server's present version and waits for a new bookmark at or past it. A segment without one proves nothing, however
# it ends. Resuming replays what was missed; when the server no longer has it (410), the watch is lost for good,
# whatever else happened at that moment.
# Writes names, UIDs and owners, no address and no node; kubectl's own errors, in *.err, can hold an address.
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

PODS = "/api/v1/namespaces/ztd-m3-b/pods"
# The pod of this Job comes and goes when the token store's normal hooks run, which is never on production.
HOOK = "Job ztd-token-store-migrate"
# What kubectl prints when the server refuses to open the watch with HTTP 410, with and without a Status in the answer.
GONE = re.compile(r"^Error from server( \((Expired|Gone)\):|: too old resource version|: .* status code 410 )", re.M)
LOST = "the server no longer has the events since the last one seen"
BY_HAND = "the watch was stopped by hand"
stopped = threading.Event()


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
    try:
        print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), text, flush=True)
    except OSError:
        pass  # the terminal is gone: what was seen must still be judged and kept


def listed(context, err):
    """The pods now: a read without a version is never older than the moment it was asked."""
    with open(path(err), "a") as err:
        return json.loads(subprocess.run(["kubectl", "--context", context, "--request-timeout=20s", "get", "--raw", PODS],
                                         stdout=subprocess.PIPE, stderr=err, check=True).stdout)


def grace(seconds):
    return max(seconds / 2, 2)


def segment(context, state, baseline):
    """One watch. Returns None when the server closed it in time, so the next may follow, else why it is an interruption.

    Everything the server sent is read before anything is judged, also after a kill, and a 410 wins over all the rest."""
    seconds = state["seconds"]
    url = "%s?watch=1&allowWatchBookmarks=true&resourceVersion=%s&timeoutSeconds=%d" % (PODS, state["version"], seconds)
    began, late, why = time.monotonic(), threading.Event(), None
    with open(path("kubectl.err"), "a") as err:
        said = err.tell()
        kubectl = subprocess.Popen(["kubectl", "--context", context, "get", "--raw", url], stdout=subprocess.PIPE, stderr=err)

    def expire():
        late.set()
        kubectl.kill()

    def by_hand(*_):
        stopped.set()
        kubectl.kill()

    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, by_hand)
    if stopped.is_set():
        kubectl.kill()
    timer = threading.Timer(seconds + grace(seconds), expire)
    timer.start()
    try:
        for line in kubectl.stdout:
            try:
                event = json.loads(line)
                if event["type"] == "ERROR" and (event["object"].get("code") == 410 or event["object"].get("reason") in ("Expired", "Gone")):
                    state["state"] = "lost"
                    return LOST
                if not why:
                    why = take(event, state, baseline)
            except (ValueError, KeyError, TypeError, AttributeError) as e:
                why = why or "the watch failed: %s" % type(e).__name__
        code = kubectl.wait()
    finally:
        timer.cancel()
        kubectl.kill()
        kubectl.wait()
    with open(path("kubectl.err")) as err:
        err.seek(said)
        if GONE.search(err.read()):
            state["state"] = "lost"
            return LOST
    if why:
        return why
    if stopped.is_set():
        return BY_HAND
    if late.is_set():
        return "the server did not close the watch in time"
    if code:
        return "kubectl failed with exit %d" % code
    if time.monotonic() - began < seconds - 0.2:
        return "the watch was closed early"
    return None


def take(event, state, baseline):
    """Keeps what one event says. Returns why it interrupts the watch, if it does."""
    kind, meta = event["type"], event["object"].get("metadata", {})
    if kind == "ERROR":
        return "the server sent an error"
    if kind != "BOOKMARK" and (kind == "DELETED" or meta["uid"] not in baseline):
        seen = {"type": kind, "name": meta["name"], "uid": meta["uid"],
                "owners": ["%s %s" % (o["kind"], o["name"]) for o in meta.get("ownerReferences") or []]}
        state["events"].append(seen)
        note("POD %(type)s %(name)s %(uid)s" % seen)
    int(meta["resourceVersion"])  # the gate compares them as numbers: anything else interrupts the watch
    state["version"] = meta["resourceVersion"]
    if kind == "BOOKMARK":
        state["bookmark"] = state["version"]
        state["bookmarks"] += 1
    write("state.json", state)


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
        state["resumed"] += 1
        note("the watch resumes where it stopped")
    elif os.path.exists(path("baseline.json")):
        sys.exit("STOP: the state of this watch is gone: what happened meanwhile cannot be known")
    else:
        pods = listed(context, "kubectl.err")
        baseline = {p["metadata"]["uid"]: p["metadata"]["name"] for p in pods["items"]}
        write("baseline.json", baseline)
        state = {"version": pods["metadata"]["resourceVersion"], "bookmark": "0", "bookmarks": 0, "resumed": 0, "events": []}
        note("watching %d pods" % len(baseline))
    state.update(state="watching", seconds=seconds, why="")
    write("state.json", state)
    why = None
    try:
        while not why and not os.path.exists(path("stop")):
            why = segment(context, state, baseline)
            if stopped.is_set():
                why = why or BY_HAND
    except KeyboardInterrupt:
        why = BY_HAND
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
    note("%s: %s" % (state["state"].upper(), why))
    sys.exit(1)


def running():
    with open(path("lock")) as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError:
            return True
    return False


def gate(context, resumed, hooks_ran):
    before = now = None
    while True:
        if not os.path.exists(path("state.json")):
            sys.exit("the watch of the pods was never started")
        state = read("state.json")
        seen = [e for e in state["events"] if not (hooks_ran and e["owners"] == [HOOK])]
        pods = ", ".join(sorted({"%(type)s %(name)s" % e for e in seen}))

        def refuse(why):
            sys.exit("the watch of the pods " + why + ("; a pod was also born or gone: " + pods if pods else ""))

        # What the watch itself is worth comes first, a lost one before all: only an intact one can say what happened.
        if state["state"] != "watching":
            refuse("is " + ": ".join(filter(None, (state["state"], state["why"]))))
        if not running():
            refuse("is interrupted: it does not run")
        if state["resumed"] != resumed:
            refuse("was interrupted and resumed during this step: its other checks are too old")
        if before is None:
            before = state["bookmarks"]
            try:
                now = int(listed(context, "gate.err")["metadata"]["resourceVersion"])
            except (subprocess.CalledProcessError, ValueError, KeyError, TypeError):
                refuse("is not confirmed: the server did not give its present version")
            began = time.monotonic()
            continue
        # A bookmark that came after the question, and that covers the moment of the question.
        if state["bookmarks"] > before and int(state["bookmark"]) >= now:
            if pods:
                sys.exit("a pod was born or gone since the watch began: " + pods)
            return
        if time.monotonic() - began > 2 * (state["seconds"] + grace(state["seconds"])):
            refuse("is not confirmed: no bookmark from the server since the question")
        time.sleep(0.2)


if sys.argv[1] == "run":
    run(sys.argv[3], int(sys.argv[4]))
elif sys.argv[1] == "resumed":
    print(read("state.json")["resumed"] if os.path.exists(path("state.json")) else 0)
else:
    gate(sys.argv[3], int(sys.argv[4]), "--hooks-ran" in sys.argv[5:])

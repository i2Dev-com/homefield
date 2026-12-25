#!/usr/bin/env python3
"""The route watcher's power-event helper (#290).

macOS tells a process about sleep and wake only through IOKit's
IORegisterForSystemPower, which needs a run loop; there is no launchd key and
no shell command that delivers them (this is why the LaunchAgent runs this
helper instead of the shell command directly). The helper registers, waits in
the run loop, and translates the messages the automatic fallback cares about
into `bin/homefield route-watch` calls, acknowledging the sleep messages so
the Mac is not held up:

- kIOMessageSystemWillSleep: run `route-watch sleep` (the Part 1 flip: the
  routed repositories to hosted), bounded by HOMEFIELD_WATCH_SLEEP_BUDGET
  (default 20 s, of the ~30 s macOS grants before it forces the sleep), then
  acknowledge. A flip that does not finish in the budget is killed and
  logged loudly; the repositories it did not reach stay routed local, which
  is the status quo, and the wake side restores the ones it did reach. The
  clock is wall time, so a sleep that interrupts the wait still expires the
  budget right after the wake. The demand scaler's loop is parked across the
  flip (a WillSleep kills the running tick; the loop stays parked until the
  wake, so no fresh tick spawns mid-flip).
- kIOMessageCanSystemSleep: acknowledge (idle sleep is fine; the work
  happens on WillSleep).
- kIOMessageSystemWillNotSleep: the sleep was cancelled; the scaler's loop
  runs again.
- kIOMessageSystemHasPoweredOn: run `route-watch wake` (start the auto-route
  VMs that were running when the Mac slept, wait for the runners to be
  online, restore), bounded by HOMEFIELD_WATCH_WAKE_BUDGET (default 10 min;
  the wake path's own waits are bounded per VM, and a stuck one must not
  keep the agent from the next sleep). It runs in a thread of its own,
  because it can wait minutes and the run-loop thread must stay free to
  receive the next sleep notification; a WillSleep kills a running wake
  recovery before the sleep-side flip.

SIGTERM (launchd unloading the agent, or the Mac shutting down) and SIGINT
kill the detached wake and tick children before the process exits: they run
in sessions of their own, so the agent's death does not reach them, and
without the handler they would keep flipping repositories for an agent that
is gone. The run loop runs in bounded slices so the handler — a Python-level
one, which only runs at a bytecode checkpoint of the main thread — gets a
checkpoint while the Mac is quiet.

At load — login, or launchd restarting the agent — the wake path runs once:
the agent's RunAtLoad makes a login a wake for this purpose, and a crashed
and restarted agent re-checks what is pending.

The agent also runs the demand scaler (#291, part 3 of the #286 fallback):
a thread of its own wakes every HOMEFIELD_SCALE_INTERVAL seconds (default
60) and runs one `homefield fleet watch --max-ticks 1` tick, bounded by
HOMEFIELD_SCALE_TICK_BUDGET (default 30 min; creating a VM takes minutes,
and a hung tick must not stop the ones after it). A sleep notification
kills a running tick, the same way it kills a wake recovery.

A third thread keeps the Mac awake while a VM runs a job (#371): idle sleep
would lose the job. It asks `homefield route-watch busy` every
AWAKE_INTERVAL seconds and holds a power assertion, as `caffeinate -i` does,
from the first yes until the job is over; macOS asking to let the idle Mac sleep
is answered by the same check. The assertion ends with this process. It
does not stop a sleep someone asks for: a closed lid, the menu, a low battery.
HOMEFIELD_WATCH_KEEP_AWAKE=0 turns it off.

Everything the helper itself does wrong goes to stderr, which launchd appends
to the watcher log (StandardErrorPath in the plist).
"""

import ctypes
import ctypes.util
import os
import signal
import subprocess
import sys
import threading
import time

# IOKit's power messages (IOPMLib.h): iokit_common_msg(0x270) etc., i.e.
# 0xe0000000 | the message id. Verified by compiling this Mac's own
# /usr/include/IOKit/IOMessage.h — the plain ids (14, 15, ...) are not what
# IORegisterForSystemPower delivers.
kIOMessageCanSystemSleep = 0xE0000270
kIOMessageSystemWillSleep = 0xE0000280
kIOMessageSystemWillPowerOn = 0xE0000320
kIOMessageSystemHasPoweredOn = 0xE0000300
kIOMessageSystemWillNotSleep = 0xE0000290


def _positive_float(name, default):
    try:
        value = float(os.environ.get(name, "") or default)
    except ValueError:
        return default
    return value if value > 0 else default


SLEEP_BUDGET = _positive_float("HOMEFIELD_WATCH_SLEEP_BUDGET", 20)
WAKE_BUDGET = _positive_float("HOMEFIELD_WATCH_WAKE_BUDGET", 600)
# The demand scaler's (#291) loop: one `fleet watch --max-ticks 1` tick every
# SCALE_INTERVAL seconds, each tick bounded by SCALE_TICK_BUDGET (creating a
# VM takes minutes; a tick that hangs must not stop the ones after it).
SCALE_INTERVAL = _positive_float("HOMEFIELD_SCALE_INTERVAL", 60)
SCALE_TICK_BUDGET = _positive_float("HOMEFIELD_SCALE_TICK_BUDGET", 1800)

# Keeping the Mac awake during a job. A job that starts between two checks is
# caught when macOS asks to sleep (answer_idle_sleep). A check that hangs is
# killed after its budget, which leaves time to answer macOS within its 30 s,
# and counts as unanswered. After AWAKE_UNKNOWN_MAX unanswered checks in a row
# the Mac may sleep again, so a broken VM cannot drain the battery; after
# AWAKE_NO_MAX noes in a row too, so the moment between two queued jobs does not
# let it.
KEEP_AWAKE = os.environ.get("HOMEFIELD_WATCH_KEEP_AWAKE", "") != "0"
AWAKE_INTERVAL = 30
AWAKE_CHECK_BUDGET = 20
AWAKE_UNKNOWN_MAX = 10
AWAKE_NO_MAX = 3

# The helper lives next to homefield in the installed tree.
HOMEFIELD = os.path.join(os.path.dirname(os.path.abspath(__file__)), "homefield")

# The webhook receiver's state: its ticks record their pid there, and the
# sleep side below kills a running one the same way it kills its own scale
# tick (the receiver itself has no power events — this watcher is the
# process that hears them).
STATE_DIR = os.environ.get("HOMEFIELD_STATE_DIR") or os.path.join(
    os.path.expanduser("~"), ".local", "state", "homefield"
)
WEBHOOK_TICK_PID_FILE = os.path.join(STATE_DIR, "route-watcher", "webhook", "tick.pid")

# `homefield update` reloads this agent mid-transaction; the reload's
# RunAtLoad start counts as a wake, and the startup wake in main() would
# start a stopped VM the update just chose to leave dark, and flip its
# routing while the update's upgrade loop is still working. The update holds
# this marker for the transaction, with its pid: a marker left behind by a
# killed update is ignored once that pid is gone, so the suppression cannot
# outlive the update that wrote it. A recycled pid only counts while its
# command line is still an update's, the way stop_webhook_tick only kills a
# process whose command line is the tick's.
UPDATE_HOLD_FILE = os.path.join(STATE_DIR, "route-watcher", "update-hold")


def update_hold_active():
    """Whether a `homefield update` is mid-transaction (see UPDATE_HOLD_FILE)."""
    pid = 0
    try:
        with open(UPDATE_HOLD_FILE) as f:
            for line in f:
                if line.startswith("pid="):
                    pid = int(line[4:])
                    break
    except (OSError, ValueError):
        return False
    if not pid:
        return False
    try:
        command = subprocess.run(
            ["ps", "-p", str(pid), "-o", "command="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        ).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return False
    # The update's command line is `bin/homefield ... update ...`; a pid
    # recycled to something else does not hold the wake.
    return "homefield" in command and " update" in command


# The deferred startup wake (see _deferred_startup_wake): the thread the
# update's agent reload starts to hold the startup wake for the
# transaction, and the cancel the sleep notification sets before its flip —
# a wake the reload deferred must not fire into the flip and route
# repositories back to local after the sleep side moved them to hosted.
# The thread global is written once in main, before the run loop can
# deliver a power event, so the sleep handler can wait for the thread to
# notice the cancel before it flips.
deferred_wake_cancel = threading.Event()
deferred_wake_thread = None


def _deferred_startup_wake():
    """Run the startup wake once the update holding it is done.

    Deferring, rather than dropping, the startup wake is what makes the
    hold race-free: the update removes the marker on every exit, but a
    watcher that is still starting when the marker goes (python3 and the
    IOKit registration take longer than an update with no VMs to upgrade)
    sees no marker and would wake immediately. Polling instead means the
    wake runs either way, only ever after the transaction. The wait ends
    on the update's success, failure or die (all remove the marker), and a
    killed update's marker names a dead pid, which update_hold_active()
    ignores — so the wait cannot outlive the update that wrote it.

    The wait also ends when the Mac goes to sleep: the sleep notification
    sets deferred_wake_cancel before its flip and waits for this thread to
    notice, so a wake the reload deferred cannot fire into the flip and
    route repositories back to local after the sleep side moved them to
    hosted. A wake this thread already started is killed by the sleep
    side's stop_wake, the way any wake is; one the flip is still running
    when the hold clears is dropped via scale_gate — the wake side
    restores what is pending when the Mac is back.
    """
    while not deferred_wake_cancel.is_set() and update_hold_active():
        time.sleep(0.5)
    if deferred_wake_cancel.is_set():
        log(
            "route-watcher: the Mac is going to sleep; dropping the deferred "
            "startup wake (the wake side restores what is pending)"
        )
        return
    if not scale_gate.is_set():
        log(
            "route-watcher: a sleep flip is in progress; dropping the "
            "deferred startup wake (the wake side restores what is pending)"
        )
        return
    log("route-watcher: the update is done; running the deferred startup wake")
    start_wake()

IOKit = ctypes.cdll.LoadLibrary(ctypes.util.find_library("IOKit"))
CF = ctypes.cdll.LoadLibrary(ctypes.util.find_library("CoreFoundation"))

# IOServiceInterestCallback: (void *refCon, io_service_t service,
# natural_t messageType, void *messageArgument); io_service_t and natural_t
# are 32-bit, so the callback reads them as 32-bit values.
IOServiceInterestCallback = ctypes.CFUNCTYPE(
    None, ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p
)

IOKit.IORegisterForSystemPower.restype = ctypes.c_uint32
IOKit.IORegisterForSystemPower.argtypes = [
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_void_p),
    IOServiceInterestCallback,
    ctypes.POINTER(ctypes.c_uint32),
]
IOKit.IOAllowPowerChange.restype = ctypes.c_int
IOKit.IOAllowPowerChange.argtypes = [ctypes.c_uint32, ctypes.c_long]
IOKit.IOCancelPowerChange.restype = ctypes.c_int
IOKit.IOCancelPowerChange.argtypes = [ctypes.c_uint32, ctypes.c_long]
IOKit.IONotificationPortGetRunLoopSource.restype = ctypes.c_void_p
IOKit.IONotificationPortGetRunLoopSource.argtypes = [ctypes.c_void_p]
CF.CFRunLoopGetCurrent.restype = ctypes.c_void_p
CF.CFRunLoopAddSource.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
CF.CFRunLoopRun.restype = None
# The bounded-slice run loop (see main): the mode is a pointer, so its
# argtypes must be declared — ctypes would pass it as a plain int and
# truncate it.
CF.CFRunLoopRunInMode.argtypes = [ctypes.c_void_p, ctypes.c_double, ctypes.c_bool]
CF.CFRunLoopRunInMode.restype = ctypes.c_int32
# The default run-loop mode is a CFStringRef constant: the pointer value
# stored at the symbol, read with in_dll.
kCFRunLoopDefaultMode = ctypes.c_void_p.in_dll(CF, "kCFRunLoopDefaultMode")

CF.CFStringCreateWithCString.restype = ctypes.c_void_p
CF.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
IOKit.IOPMAssertionCreateWithName.restype = ctypes.c_int
IOKit.IOPMAssertionCreateWithName.argtypes = [
    ctypes.c_void_p,
    ctypes.c_uint32,
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_uint32),
]
IOKit.IOPMAssertionRelease.restype = ctypes.c_int
IOKit.IOPMAssertionRelease.argtypes = [ctypes.c_uint32]
CF.CFRelease.restype = None
CF.CFRelease.argtypes = [ctypes.c_void_p]
kCFStringEncodingUTF8 = 0x08000100
kIOPMAssertionLevelOn = 255
# What the assertion is called in `pmset -g assertions`.
ASSERTION_NAME = b"HomeField: a CI job is running"


def log(message):
    print(message, file=sys.stderr, flush=True)


def kill_tree(proc):
    """Kill the run's whole process group and reap it.

    A multi-VM run's real work happens in per-VM grandchildren (vm_dispatch
    re-runs the command with --instance), so killing only the top `homefield`
    would leave them flipping repositories after the budget expired — the
    stale-flip protection must reach the whole tree. The command is started
    in a session of its own (start_new_session), so the group is exactly the
    run's tree; the parent may already be gone, and then the group id is
    what is still signalled. A run that has already exited is only reaped:
    its group id may belong to someone else by now, and signalling it would
    kill an unrelated process tree.
    """
    if proc.poll() is not None:
        return
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


def run_route_watch(mode, budget):
    """Run one route-watch mode synchronously, bounded by wall time.

    subprocess.run's timeout uses the monotonic clock, which does not advance
    while the Mac sleeps: a force-sleep in the middle of a flip would resume
    after the wake with its budget barely spent and keep flipping repositories
    to hosted after the Mac is back. Waiting in small slices on the wall clock
    expires the budget the moment the Mac is awake, the stale child is killed,
    and the run loop's next message (the wake) takes over.

    Only the sleep side runs here, on the run-loop thread and bounded to a
    fraction of the ~30 s macOS grants before it forces the sleep: the sleep
    notification must be answered after the flip, and the flip must finish
    before the Mac is gone. The wake side runs in a thread of its own (see
    start_wake), because it can wait minutes and must not keep this thread
    from the next sleep notification.
    """
    proc = subprocess.Popen([HOMEFIELD, "route-watch", mode], start_new_session=True)
    deadline = time.time() + budget
    while True:
        try:
            proc.wait(timeout=0.5)
            return True
        except subprocess.TimeoutExpired:
            pass
        if time.time() >= deadline:
            kill_tree(proc)
            log(
                f"route-watch {mode} did not finish within {int(budget)}s; killed. Repositories "
                "it did not reach keep their previous routing; the next wake or "
                "start sorts the rest out."
            )
            return False


# The wake recovery, in a thread of its own: it can wait minutes per VM
# (HOMEFIELD_WATCH_WAKE_WAIT) and must never keep the run-loop thread — the
# one that must receive and acknowledge the next sleep notification — busy.
# wake_proc is the run's process, guarded by state_lock; a sleep notification
# kills it (the Mac is going back to sleep, so a half-finished restore is
# exactly what the sleep-side flip then re-flips). wake_generation counts the
# starts: a run publishes its process only if its generation is still the
# newest, so a sleep notification arriving between a thread's start and its
# process creation invalidates the run instead of racing it — the thread sees
# the stale generation at publication, kills its own fresh process, and runs
# nothing (the sleep-side flip then re-flips whatever the half recovery did).
state_lock = threading.Lock()
wake_proc = None
wake_thread = None
wake_generation = 0


def _wake_run(gen):
    global wake_proc
    proc = subprocess.Popen([HOMEFIELD, "route-watch", "wake"], start_new_session=True)
    with state_lock:
        if gen != wake_generation or shutting_down:
            # Superseded between our start and this publication: a newer
            # start_wake took over, a sleep notification cancelled the
            # recovery outright, or the agent is exiting (the SIGTERM
            # handler killed what it could see; this fresh process must not
            # outlive it). The fresh process must not run.
            kill_tree(proc)
            return
        wake_proc = proc
    deadline = time.time() + WAKE_BUDGET
    while True:
        try:
            proc.wait(timeout=0.5)
            with state_lock:
                # Only our own handle goes: a newer run's process must not
                # be cleared by an older thread's exit.
                if wake_proc is proc:
                    wake_proc = None
            return
        except subprocess.TimeoutExpired:
            pass
        if time.time() >= deadline:
            kill_tree(proc)
            with state_lock:
                if wake_proc is proc:
                    wake_proc = None
            log(
                f"route-watch wake did not finish within {int(WAKE_BUDGET)}s; killed. Repositories "
                "it did not reach keep their previous routing; the next wake or "
                "start sorts the rest out."
            )
            return


def start_wake():
    """Start (or restart) the wake recovery in its own thread."""
    global wake_thread, wake_generation
    stop_wake()
    with state_lock:
        wake_generation += 1
        gen = wake_generation
    thread = threading.Thread(target=_wake_run, args=(gen,), daemon=True)
    with state_lock:
        wake_thread = thread
    thread.start()


def stop_wake():
    """Kill a running wake recovery and wait for its thread to end."""
    global wake_proc, wake_thread, wake_generation
    with state_lock:
        # The generation bump also invalidates a run whose thread has started
        # but not published its process yet: it kills the fresh process at
        # publication, so nothing of it races the sleep-side flip.
        wake_generation += 1
        proc = wake_proc
        wake_proc = None
    if proc is not None and proc.poll() is None:
        kill_tree(proc)
    with state_lock:
        thread = wake_thread
        wake_thread = None
    if thread is not None and thread is not threading.current_thread():
        # The thread notices the kill within its 0.5 s wait slice (or kills
        # its own fresh process at a stale-generation publication); the join
        # only bounds a thread stuck somewhere without the GIL released.
        thread.join(timeout=10)


# The demand scaler's tick (#291), guarded by the same lock as the wake
# recovery: a sleep notification kills a running tick (a half-created
# secondary is the same state a killed install leaves, and the next tick
# reconciles it), and the thread must never hold the run-loop thread.
# scale_generation counts the ticks the way wake_generation counts the wake
# runs: a tick publishes its process only if its generation is still the
# newest, so a sleep notification arriving between the thread's Popen and
# the publication invalidates the tick instead of racing it — the thread
# sees the cancelled generation, kills its own fresh process, and runs
# nothing (the sleep-side flip then re-flips whatever the half tick did).
scale_proc = None
scale_generation = 0

# The demand scaler's gate: set while the Mac is awake and the loop's next
# tick may run, cleared across the sleep-side flip. A WillSleep kills the
# running tick, but without the gate the loop's next interval would spawn a
# new one mid-flip — a tick routing repositories while the sleep-side flip
# is routing them the other way. The HasPoweredOn wake sets the gate again,
# and so does a WillNotSleep (the sleep was cancelled), so a cancelled sleep
# does not leave the scaler parked.
scale_gate = threading.Event()
scale_gate.set()


def stop_scale():
    """Kill a running demand-scaler tick."""
    global scale_proc, scale_generation
    with state_lock:
        # The generation bump also invalidates a tick whose thread has
        # started but not published its process yet: it kills the fresh
        # process at publication, so nothing of it races the sleep-side flip.
        scale_generation += 1
        proc = scale_proc
        scale_proc = None
    if proc is not None and proc.poll() is None:
        kill_tree(proc)


def run_scale_tick():
    """Run one fleet-watch tick synchronously, bounded by wall time.

    The same wait-in-small-slices shape as run_route_watch: the budget is
    wall time, so a Mac that sleeps mid-tick expires it right after the wake
    instead of resuming a half-finished create into the awake world.
    """
    global scale_proc, scale_generation
    with state_lock:
        scale_generation += 1
        gen = scale_generation
    proc = subprocess.Popen(
        [HOMEFIELD, "fleet", "watch", "--max-ticks", "1"], start_new_session=True
    )
    with state_lock:
        if gen != scale_generation or shutting_down:
            # Superseded between our start and this publication: a sleep
            # notification cancelled the tick outright, or the agent is
            # exiting (the SIGTERM handler killed what it could see; this
            # fresh process must not outlive it). The fresh process must
            # not run.
            kill_tree(proc)
            return
        scale_proc = proc
    deadline = time.time() + SCALE_TICK_BUDGET
    while True:
        try:
            proc.wait(timeout=0.5)
            with state_lock:
                # Only our own handle goes: a newer tick's process must not
                # be cleared by an older thread's exit.
                if scale_proc is proc:
                    scale_proc = None
            return
        except subprocess.TimeoutExpired:
            pass
        if time.time() >= deadline:
            kill_tree(proc)
            with state_lock:
                if scale_proc is proc:
                    scale_proc = None
            log(
                f"fleet watch tick did not finish within {int(SCALE_TICK_BUDGET)}s; killed. A "
                "secondary it was half-creating stays behind; the next tick "
                "reconciles it, or `bin/homefield reset --instance <name>` "
                "removes it by hand."
            )
            return


def _scale_loop():
    """The scaler's thread: sleep, tick, repeat, surviving anything one tick
    does — the loop must outlive a tick's failure for the ones after it."""
    while True:
        scale_gate.wait()
        time.sleep(SCALE_INTERVAL)
        # The Mac went to sleep mid-interval: the gate is cleared and this
        # interval's tick must not run into the sleep-side flip (the wake
        # sets the gate again).
        if not scale_gate.is_set():
            continue
        try:
            run_scale_tick()
        except Exception as exc:  # noqa: BLE001 - the loop must survive
            log(f"fleet watch tick failed: {exc!r}")


awake_procs = set()


def job_state():
    """`route-watch busy`'s answer: yes, no or unknown.

    A run that outlasts its budget has a VM that hangs: it is killed, and a yes
    another VM already printed still counts.
    """
    proc = subprocess.Popen(
        [HOMEFIELD, "route-watch", "busy"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        start_new_session=True,
    )
    awake_procs.add(proc)
    try:
        out = proc.communicate(timeout=AWAKE_CHECK_BUDGET)[0]
    except subprocess.TimeoutExpired:
        kill_tree(proc)
        out = proc.communicate(timeout=5)[0]
    finally:
        awake_procs.discard(proc)
    answers = out.split()
    if "yes" in answers:
        return "yes"
    return "no" if answers == ["no"] else "unknown"


class AwakeHold:
    """The power assertion that keeps an idle Mac awake while a job runs."""

    def __init__(self):
        self.assertion = None
        self.unknown = 0
        self.no = 0
        self.lock = threading.Lock()

    def check(self):
        """Ask for a running job, act on the answer, and say whether to stay awake."""
        try:
            state = job_state()
        except Exception as exc:  # noqa: BLE001 - counts as unanswered
            log(f"the running-job check failed: {exc!r}")
            state = "unknown"
        with self.lock:
            self.update(state)
            return self.assertion is not None

    def update(self, state):
        if state == "yes":
            self.unknown = self.no = 0
            if self.assertion is None:
                self.hold()
        elif state == "no":
            self.unknown = 0
            self.no += 1
            if self.no >= AWAKE_NO_MAX and self.assertion is not None:
                self.release()
                log("route-watcher: no job is running any more; the Mac may sleep again")
        else:
            self.unknown += 1
            if self.unknown >= AWAKE_UNKNOWN_MAX and self.assertion is not None:
                self.release()
                log("route-watcher: cannot tell whether the job still runs; the Mac may sleep again")

    def hold(self):
        kind = CF.CFStringCreateWithCString(
            None, b"PreventUserIdleSystemSleep", kCFStringEncodingUTF8
        )
        name = CF.CFStringCreateWithCString(None, ASSERTION_NAME, kCFStringEncodingUTF8)
        assertion = ctypes.c_uint32()
        result = IOKit.IOPMAssertionCreateWithName(
            kind, kIOPMAssertionLevelOn, name, ctypes.byref(assertion)
        )
        CF.CFRelease(kind)
        CF.CFRelease(name)
        if result != 0:
            log(f"route-watcher: could not keep the Mac awake for a running job (IOKit {result:#x})")
            return
        self.assertion = assertion.value
        log("route-watcher: a job is running; keeping the Mac awake until it ends")

    def release(self):
        IOKit.IOPMAssertionRelease(self.assertion)
        self.assertion = None


awake_hold = AwakeHold()


def _awake_loop():
    while True:
        # Parked across the sleep side's flip, like the scaler's loop.
        scale_gate.wait()
        awake_hold.check()
        time.sleep(AWAKE_INTERVAL)


def answer_idle_sleep(port, message_argument):
    """macOS asks whether an idle Mac may sleep: not while a job runs."""
    stay = False
    try:
        stay = awake_hold.check()
    finally:
        if stay:
            IOKit.IOCancelPowerChange(port, message_argument or 0)
        else:
            acknowledge(port, message_argument)


def acknowledge(root_port, message_argument):
    # The notification id arrives as the pointer-sized value of
    # messageArgument, not as a pointer to it.
    token = message_argument if isinstance(message_argument, int) else 0
    IOKit.IOAllowPowerChange(root_port, token)


def stop_webhook_tick():
    """Kill the webhook receiver's running tick, if there is one.

    The tick lock serializes ticks with each other, but it does not
    protect the sleep-side routing flip: a webhook tick that survives
    this notification can run its wake into route_start_restore after
    the flip and route repositories back to the now-sleeping runner,
    leaving jobs queued instead of on the hosted fallback. The receiver
    reaps the killed tick on its next delivery check, and the next
    delivery after the wake re-rings the doorbell.

    The pid file can be stale — a tick this receiver instance did not
    spawn exits without anything reaping it — and a stale pid can be
    recycled, so the kill only lands on a process whose command line is
    the tick's (`... fleet watch --max-ticks 1`), never on whoever the
    pid now names.
    """
    try:
        with open(WEBHOOK_TICK_PID_FILE) as f:
            pid = int(f.read().strip())
    except (OSError, ValueError):
        return
    try:
        command = subprocess.run(
            ["ps", "-p", str(pid), "-o", "command="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        ).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return
    if "fleet watch" not in command:
        return
    try:
        os.killpg(os.getpgid(pid), signal.SIGKILL)
    except OSError:
        pass


def on_power_event(_refcon, _service, message_type, message_argument):
    if message_type == kIOMessageCanSystemSleep:
        # Idle sleep is fine unless a job runs; the check takes a moment, so
        # its thread answers. The flip happens on WillSleep, which the system
        # announces separately. Not answering would delay every idle sleep.
        if KEEP_AWAKE:
            threading.Thread(
                target=answer_idle_sleep, args=(root_port, message_argument), daemon=True
            ).start()
        else:
            acknowledge(root_port, message_argument)
    elif message_type == kIOMessageSystemWillSleep:
        # A wake recovery still running from the previous wake is obsolete —
        # the Mac is going back to sleep — and this thread must stay free to
        # answer this notification: kill it before the flip. The demand
        # scaler's tick goes the same way: a create frozen mid-flight would
        # resume into the awake world, and the next tick starts over. The
        # loop is parked with them (the gate): without it, the loop's next
        # interval would spawn a fresh tick mid-flip, routing repositories
        # while the flip is routing them the other way.
        scale_gate.clear()
        stop_scale()
        # The update-deferred startup wake is cancelled before the flip and
        # waited for (it polls every 0.5 s): one still waiting drops without
        # firing, and one that already fired has its wake killed by the
        # stop_wake below, the way any wake is. Either way nothing of it
        # races the flip.
        deferred_wake_cancel.set()
        if deferred_wake_thread is not None:
            deferred_wake_thread.join(timeout=2)
        stop_wake()
        stop_webhook_tick()
        run_route_watch("sleep", SLEEP_BUDGET)
        acknowledge(root_port, message_argument)
    elif message_type == kIOMessageSystemWillNotSleep:
        # The sleep was cancelled: the loop's ticks may run again (a no-op
        # when no WillSleep cleared the gate before this).
        scale_gate.set()
    elif message_type == kIOMessageSystemHasPoweredOn:
        scale_gate.set()
        start_wake()


# SIGTERM (launchd unloading the agent, or the Mac shutting down) and SIGINT:
# kill the detached children, then exit. The wake recovery and the scaler
# tick run in sessions of their own (start_new_session), so the agent's death
# does not reach them — without this handler they would outlive the agent for
# their whole budget (a wake recovery runs minutes, a tick up to half an
# hour), flipping repositories for an agent that is gone.
#
# The globals are read without state_lock: the handler runs on the run-loop
# thread between bytecodes and must not deadlock against a thread holding
# the lock. A child that has started but not published its process yet sees
# shutting_down at publication and kills itself instead; the short sleep
# gives those threads their moment before the process goes away. A missed
# child is bounded by its budget either way.
shutting_down = False


def _terminate(_signum, _frame):
    global shutting_down
    shutting_down = True
    for proc in (wake_proc, scale_proc, *awake_procs):
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
            except OSError:
                pass
    time.sleep(0.25)
    os._exit(0)


# The callback must outlive the registration: a garbage-collected one would
# crash the process on the first power event.
_callback = IOServiceInterestCallback(on_power_event)
root_port = 0


def main():
    global root_port, deferred_wake_thread
    if not os.path.exists(HOMEFIELD):
        log(
            f"route-watcher: {HOMEFIELD} is missing; the helper must live next to "
            "homefield. Reinstall the tool or rerun "
            "`bin/homefield upgrade --auto-route`."
        )
        return 1
    port_ref = ctypes.c_void_p()
    notifier = ctypes.c_uint32()
    root_port = IOKit.IORegisterForSystemPower(
        None, ctypes.byref(port_ref), _callback, ctypes.byref(notifier)
    )
    if not root_port:
        log(
            "route-watcher: IORegisterForSystemPower failed; the watcher "
            "cannot tell when the Mac sleeps. Nothing was flipped."
        )
        return 1
    source = IOKit.IONotificationPortGetRunLoopSource(port_ref)
    if not source:
        log("route-watcher: could not get the power-event run-loop source.")
        return 1
    CF.CFRunLoopAddSource(CF.CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode)
    # Login or a restart counts as a wake (RunAtLoad): restore what is
    # pending, in its own thread so the run loop below stays free for the
    # sleep notification if the Mac goes back under immediately — unless a
    # `homefield update` is mid-transaction (update_hold_active): its
    # reload restarts this agent, and the startup wake would start a
    # stopped VM the update just chose to leave dark. The wake is deferred
    # until the update's transaction completes, not dropped, so the
    # marker's removal cannot be missed by an agent still starting (see
    # _deferred_startup_wake). A real power-event wake below is not held:
    # a Mac waking during an update still gets its VMs back.
    if update_hold_active():
        log("route-watcher: a homefield update is in progress; deferring the startup wake until it finishes")
        deferred_wake_cancel.clear()
        deferred_wake_thread = threading.Thread(target=_deferred_startup_wake, daemon=True)
        deferred_wake_thread.start()
    else:
        start_wake()
    # The demand scaler's loop (#291): one tick per interval, in a thread of
    # its own (a tick can take minutes and must never keep the run loop from
    # the next power event).
    threading.Thread(target=_scale_loop, daemon=True).start()
    if KEEP_AWAKE:
        threading.Thread(target=_awake_loop, daemon=True).start()
    # SIGTERM (the agent is unloaded) and SIGINT kill the detached children
    # before the process goes; registered here, on the main thread, where
    # signal.signal is allowed.
    signal.signal(signal.SIGTERM, _terminate)
    signal.signal(signal.SIGINT, _terminate)
    # The run loop in bounded slices, not one unbounded CFRunLoopRun: a
    # Python-level signal handler runs only at a bytecode checkpoint of the
    # main thread, and an unbounded run-loop call blocks that thread inside
    # C until the next power event — the agent would ignore launchd's
    # SIGTERM for as long as nothing happens. Half a second is far below the
    # sleep budget's granularity and costs one wakeup per slice; a power
    # event is still delivered the moment it fires (the source is in this
    # run loop, in this mode).
    while True:
        CF.CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
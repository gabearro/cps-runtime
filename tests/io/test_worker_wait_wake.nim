## At the last real epoll entry, publish from outside the scheduler. With no
## user registrations, a durable wake must now be readable from the selector.
const nimIoselector {.strdefine.} = ""
when not defined(linux) or defined(android) or nimIoselector notin ["", "epoll"]:
  echo "SKIP: requires native Linux epoll and a linker supporting --wrap"
  quit(0)
import cps/mt

{.passL: "-Wl,--wrap=epoll_wait".}
{.emit: """
#include <sys/epoll.h>
#include <errno.h>
#include <stdlib.h>
typedef void (*owner_park_gate)(int);
static __thread owner_park_gate owner_gate;
static __thread int owner_waits, owner_misses, owner_stale;
int __real_epoll_wait(int, struct epoll_event *, int, int);
static int owner_probe(int fd, struct epoll_event *out, int n) {
  int rc;
  do rc = __real_epoll_wait(fd, out, n, 0); while (rc < 0 && errno == EINTR);
  if (rc < 0) abort();
  return rc;
}
int __wrap_epoll_wait(int fd, struct epoll_event *out, int n, int timeout) {
  if (!owner_gate || timeout >= 0)
    return __real_epoll_wait(fd, out, n, timeout);
  int prior = owner_probe(fd, out, n);
  if (prior > 0) {
    if (++owner_stale > 4) abort();
    return prior;
  }
  if (++owner_waits > 2) abort();
  owner_gate(owner_waits);
  int found = owner_probe(fd, out, n);
  if (found == 0) ++owner_misses;
  return found;
}
static void owner_arm(owner_park_gate fn) {
  if (owner_gate) abort();
  owner_waits = owner_misses = owner_stale = 0;
  owner_gate = fn;
}
static int owner_finish(void) {
  if (!owner_gate) abort();
  owner_gate = NULL;
  return (owner_waits << 8) | owner_misses;
}
""".}
type
  Hook = proc(visit: cint) {.cdecl.}
  Route = enum rawPinned, injected
  Entry = enum schedulerCallback, reactorCallback
  Trial = object
    entry: Entry
    route: Route
  Report = object
    trial: Trial
    waits, misses, calls: int
    rescued: bool

proc arm(fn: Hook) {.importc: "owner_arm", nodecl, gcsafe, raises: [].}
proc finish(): cint {.importc: "owner_finish", nodecl, gcsafe, raises: [].}

var
  beginCase: Channel[Trial]
  reached, submitted: Channel[bool]
  completed: Channel[Report]
  report {.threadvar.}: Report
  typed {.threadvar.}: CpsFuture[int]
  empty {.threadvar.}: CpsVoidFuture

proc boundary(visit: cint) {.cdecl.} =
  # C has verified this was an empty indefinite wait. The worker is at
  # exactly the same instruction for each producer. No timeout or sleeps.
  try:
    if visit == 1:
      reached.send(true)
      doAssert submitted.recv()
    else:
      # Let a driver that ignores the new work return a bounded failure.
      report.rescued = true
      case report.trial.route
      of rawPinned: typed.cancel()
      of injected: empty.cancel()
  except Exception:
    quit("owner wait barrier failed", 2)

proc deliver(route: Route) =
  doAssert isSchedulerWorker and currentWorkerId == 0 and currentIoShardId == 0
  if report.rescued: return
  doAssert report.trial.route == route
  inc report.calls
  doAssert report.calls == 1
  case route
  of rawPinned: typed.complete(73)
  of injected: empty.complete()

proc pinned(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    deliver(rawPinned)

proc external() {.gcsafe.} =
  {.cast(gcsafe).}: deliver(injected)

proc waitHere() =
  let loop = getEventLoop()
  discard loop.poll() # Discard any startup wake before enabling the gate.
  doAssert loop.userIoHandleCount() == 0 and loop.pendingTimerCount() == 0
  case report.trial.route
  of rawPinned: typed = newCpsFuture[int]()
  of injected: empty = newCpsVoidFuture()
  arm(boundary)
  try:
    case report.trial.route
    of rawPinned:
      doAssert currentRuntime().blockOn(typed) == 73
    of injected:
      runCps(empty)
      empty.read()
  except CancellationError:
    doAssert report.rescued
  finally:
    let status = int(finish())
    report.waits = status shr 8
    report.misses = status and 255
    typed = nil
    empty = nil
  doAssert cast[pointer](getEventLoop()) == cast[pointer](loop)
  completed.send(report)

proc prepare() =
  report = Report(trial: beginCase.recv())
  case report.trial.entry
  of schedulerCallback: waitHere()
  of reactorCallback: getEventLoop().scheduleCallback(waitHere)

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0 and deferCurrentWorker(prepare)

beginCase.open()
reached.open()
submitted.open()
completed.open()
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
let scheduler {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
for entry in Entry:
  for route in Route:
    let trial = Trial(entry: entry, route: route)
    rt.startMtIoShards(setup)
    beginCase.send(trial)
    doAssert reached.recv()
    case route
    of rawPinned: doAssert scheduler.schedulePinnedCall(0, pinned, nil)
    of injected: scheduler.schedule(external)
    submitted.send(true)
    let r = completed.recv()
    echo "entry=", entry, " route=", route, " indefinite_waits=", r.waits,
      " missing_wakes=", r.misses, " callbacks=", r.calls, " rescued=", r.rescued
    doAssert r.trial == trial
    doAssert r.misses == 0, "external enqueue did not leave a durable selector wake"
    doAssert r.waits == 1 and not r.rescued and r.calls == 1
shutdownMtRuntime(rt)
completed.close()
submitted.close()
reached.close()
beginCase.close()
echo "PASS: external publication wakes an idle nested worker without any user fds"

## Native Linux worker. Detect an indefinite empty wait between accepting a
## callback and invoking it. No elapsed time or scheduling thresholds.
const nimIoselector {.strdefine.} = ""
when not defined(linux) or defined(android) or nimIoselector notin ["", "epoll"]:
  echo "SKIP: requires the native Linux epoll backend"
  quit(0)
import cps/[runtime, eventloop, mt]

{.passL: "-Wl,--wrap=epoll_wait".}
{.emit: """
#include <sys/epoll.h>
#include <stdlib.h>
static __thread int park_armed, park_empty;
int __real_epoll_wait(int, struct epoll_event *, int, int);
int __wrap_epoll_wait(int fd, struct epoll_event *out, int n, int timeout) {
  if (!park_armed || timeout >= 0)
    return __real_epoll_wait(fd, out, n, timeout);
  int found = __real_epoll_wait(fd, out, n, 0);
  if (found == 0) ++park_empty;
  return found;
}
static void park_arm(void) {
  if (park_armed) abort();
  park_empty = 0;
  park_armed = 1;
}
static int park_finish(void) {
  if (!park_armed) abort();
  park_armed = 0;
  return park_empty;
}
""".}
proc arm() {.importc: "park_arm", nodecl, gcsafe, raises: [].}
proc finish(): cint {.importc: "park_finish", nodecl, gcsafe, raises: [].}

type
  Route = enum probe, readyQueue, workerQueue
  Capture = object
    valid: bool
    route: Route

var
  beginCase: Channel[Route]
  completed: Channel[int]

proc receive() =
  doAssert isSchedulerWorker and currentWorkerId == 0
  completed.send(int(finish()))

proc `=destroy`(capture: Capture) {.raises: [].} =
  if capture.valid:
    doAssert isSchedulerWorker and currentWorkerId == 0
    arm()
    try:
      case capture.route
      of workerQueue: doAssert deferCurrentWorker(receive)
      of readyQueue: getEventLoop().scheduleCallback(receive)
      of probe: doAssert false
    except Exception:
      quit("Submitting from timer retirement failed", 2)

proc cancelledBody(route: Route): proc() {.closure.} =
  var held: ref Capture
  new held
  held.route = route
  held.valid = true
  result = proc() =
    doAssert not held.valid, "a cancelled timer ran"

proc prepare() =
  # The submitter has returned from scheduler setup, including any wake.
  let route = beginCase.recv()
  let loop = getEventLoop()
  discard loop.poll()
  if route == probe:
    arm()
    loop.tick() # Known empty blocking turn calibrates the linker wrapper.
    receive()
  else:
    let timer = loop.registerTimer(30_000, cancelledBody(route))
    timer.cancel()
    # The next idle turn drops the last capture and submits receive.

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0 and deferCurrentWorker(prepare)

beginCase.open()
completed.open()
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
var empty: array[Route, int]
for route in Route:
  rt.startMtIoShards(setup)
  beginCase.send(route)
  empty[route] = completed.recv()
  echo "route=", route, " indefinite_empty_waits=", empty[route]
shutdownMtRuntime(rt)
completed.close()
beginCase.close()
doAssert empty[probe] == 1, "epoll interception calibration failed"
doAssert empty[readyQueue] == 0, "queued reactor callback was skipped"
doAssert empty[workerQueue] == 0, "queued owner work was skipped"
echo "PASS: an owner checks local work again before blocking"

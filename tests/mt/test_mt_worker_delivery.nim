## A worker can install a callback dispatcher after registration. Its
## delivery may be retained and called again before the next task runs.
import cps/mt
from cps/runtime {.all.} as testDelivery import deliverWorkerCompletion

type
  Job = proc() {.closure.}
  Path = enum decline, enqueue, runAndDecline

proc exercise(index: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
    var workerQueue = move(rt.pinnedCallbackDispatcher)
    defer: rt.pinnedCallbackDispatcher = move(workerQueue)
    var retained: seq[Job]
    var delivered: int
    var path: Path
    proc deliver() =
      inc delivered
    rt.pinnedCallbackDispatcher = proc(worker: int, cb: sink Job): bool {.gcsafe.} =
      {.cast(gcsafe).}:
        doAssert worker == currentWorkerId
        retained.add cb
        if path == runAndDecline: cb()
        return path == enqueue
    for how in Path:
      path = how
      let previous = delivered
      deliverWorkerCompletion(deliver)
      doAssert retained.len == ord(how) + 1
      doAssert delivered == previous + ord(how != enqueue)
      for j in retained:
        j()
        j()
      doAssert delivered == previous + 1
    # A callback may publish another job before the first registration
    # returns. Replaying a retired job cannot consume the new delivery.
    path = enqueue
    let first = newCpsFuture[int]()
    let second = newCpsVoidFuture()
    var replies, writes: int
    proc ready() =
      if replies == 0:
        inc replies
        doAssert first.read() == 1
        second.addCallback(ready)
      else:
        inc writes
        doAssert second.finished and not second.hasError
    var hook = move(rt.pinnedCallbackDispatcher)
    rt.pinnedCallbackDispatcher = move(workerQueue)
    first.addCallback(ready)
    workerQueue = move(rt.pinnedCallbackDispatcher)
    rt.pinnedCallbackDispatcher = move(hook)
    let before = retained.len
    first.complete(1)
    doAssert retained.len == before + 1
    let retired = retained[before]
    retired()
    retired()
    doAssert replies == 1 and writes == 0
    second.complete()
    doAssert retained.len == before + 2
    retired()
    doAssert writes == 0
    let finishWrite = retained[before + 1]
    finishWrite()
    finishWrite()
    doAssert writes == 1
    retained.setLen(0)
    # A worker may use an unpinned dispatcher too.
    var old = move(rt.callbackDispatcher)
    defer: rt.callbackDispatcher = move(old)
    rt.pinnedCallbackDispatcher = nil
    rt.callbackDispatcher = proc(cb: sink Job) {.gcsafe.} =
      {.cast(gcsafe).}: retained.add cb
    let third = newCpsVoidFuture()
    third.addCallback(deliver)
    let initial = delivered
    third.complete()
    doAssert retained.len == 1 and delivered == initial
    retained[0]()
    retained[0]()
    doAssert delivered == initial + 1
    retained.setLen(0)

let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(exercise)
rt.shutdownMtRuntime()
echo "PASS: single delivery with worker fallback and retained completion callbacks"

## MT local-fast pinned callback benchmarks
##
## Measures worker-pinned local-fast completion overhead compared to
## same-worker local-fast completion.
##
## Run:
##   nim c -r --threads:on --mm:orc -d:danger benchmarks/bench_mt_local_pinned.nim

when not (compileOption("gc", "atomicArc") or compileOption("gc", "arc") or
          compileOption("gc", "orc")):
  {.error: "benchmark requires --mm:arc, --mm:orc, or --mm:atomicArc".}

import criterion
import cps/mt
import std/[atomics, os]

var cfg = newDefaultConfig()
let loop = initMtRuntime(numWorkers = 2)
let rt = currentRuntime().runtime

# Criterion executes samples sequentially. The main thread waits for one
# atomic signal at a time. Capturing a sample's local variable in both
# workers would share a managed closure environment with the waiting thread.
var done: Atomic[int]

proc waitDone() {.inline.} =
  while done.load(moAcquire) == 0:
    sleep(0)

benchmark cfg:
  proc benchLocalFastSameWorker() {.measure.} =
    done.store(0, moRelaxed)

    rt.callbackDispatcher(proc() =
      let fut = newLocalCpsVoidFuture()
      fut.addCallback(proc() =
        done.store(1, moRelease)
      )
      complete(fut)
    )

    waitDone()

  proc benchLocalFastPinnedHop() {.measure.} =
    done.store(0, moRelaxed)

    rt.callbackDispatcher(proc() =
      let owner = currentWorkerId
      let fut = newLocalCpsVoidFuture()
      fut.addCallback(proc() =
        done.store(1, moRelease)
      )
      let other = if owner == 0: 1 else: 0
      doAssert rt.pinnedCallbackDispatcher(other, proc() =
        complete(fut)
      )
    )

    waitDone()

loop.shutdownMtRuntime()

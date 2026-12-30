## Wake dispatcher fields remain callable after shutdown, but the closed
## lifetime gate prevents them from reading retired event-loop storage.
import cps/mt
from cps/runtime {.all.} as wakeGate import beginWakeBorrow

proc setup(worker: int) {.gcsafe.} =
  doAssert worker == 0

let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
doAssert rt.wakeReactor != nil
doAssert rt.wakeIoShard != nil

shutdownMtRuntime(rt)
doAssert not rt.beginWakeBorrow()
rt.wakeReactor()
rt.wakeIoShard(0)
echo "PASS: late selector wakes were rejected"

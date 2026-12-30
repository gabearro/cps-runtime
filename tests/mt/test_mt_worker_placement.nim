## A CPU mask is a placement hint. Shard state belongs to the scheduler
## worker, even if the kernel migrates that worker during a timer wait.
import std/[atomics, os, monotimes, times]
import cps/mt
when defined(linux):
  import cps/private/platform as platform

const Workers = 3

type
  Seen = object
    tid: int
    count, first: int
    fingerprint: uint64
    owner: int
  Samples = object
    startup, resumed: array[Workers, Seen]

var samples: Samples
var finished: Atomic[int]

proc observe(): Seen =
  result.owner = currentWorkerId
  result.tid = getThreadId()
  when defined(linux):
    let cpus = platform.allowedCpuIds()
    result.count = cpus.len
    if cpus.len > 0: result.first = cpus[0]
    for cpu in cpus:
      result.fingerprint = result.fingerprint * 1099511628211'u64 xor (cpu.uint64 + 1'u64)

proc init(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    samples.startup[worker] = observe()
    doAssert worker == currentIoShardId
    discard getEventLoop().registerTimer(1, proc() =
      samples.resumed[worker] = observe()
      doAssert worker == currentIoShardId
      discard finished.fetchOr(1 shl worker, moAcquireRelease))

proc verify(rt: CpsRuntime, pinned: bool) =
  let inherited = observe()
  finished.store(0, moRelease)
  doAssert rt.ioShardCount == Workers
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  try:
    rt.startMtIoShards(init)
    const target = (1 shl Workers) - 1
    let until = getMonoTime() + initDuration(seconds = 5)
    while finished.load(moAcquire) != target and getMonoTime() < until:
      sleep(1)
    doAssert finished.load(moAcquire) == target
    for i in 0 ..< Workers:
      let s = samples.startup[i]
      doAssert s == samples.resumed[i] and s.owner == i and s.tid != inherited.tid
      for j in 0 ..< i: doAssert samples.startup[j].tid != s.tid
      when defined(linux):
        if inherited.count > 0:
          if pinned:
            doAssert s.count == 1 and s.first in platform.allowedCpuIds()
          else:
            doAssert s.count == inherited.count and s.fingerprint == inherited.fingerprint
  finally:
    rt.shutdownMtRuntime()
  doAssert observe().fingerprint == inherited.fingerprint

doAssert not defaultRuntimeConfig().pinWorkers
verify(newMultiThreadRuntime(numWorkers = Workers), false)
verify(newMultiThreadRuntime(numWorkers = Workers, pinWorkers = true), true)
verify(newMultiThreadRuntime(numWorkers = Workers, pinWorkers = false), false)
var cfg = defaultRuntimeConfig()
cfg.flavor = rfMultiThread
cfg.numWorkers = Workers
verify(newRuntime(cfg), false)
cfg.pinWorkers = true
verify(newRuntime(cfg), true)
echo "PASS: inherited CPU placement keeps shard ownership and explicit pinning"

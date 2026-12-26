## Measure one worker with ready sockets, a deadline and pinned work.
##
## Run on a POSIX host from the repository root.
##   nim c -r --mm:arc -d:release benchmarks/bench_reactor_fairness.nim 128 64 36000
## The three optional arguments are socket count, reads per socket and
## synthetic callback time in nanoseconds. Use "bursts" for the last
## argument to alternate light and heavy callbacks. Add a fourth argument
## of "ready", "posted", "pinned" or "timers" to preload a burst of callbacks.
## Pass "none" for no burst. The optional fifth argument selects "wait"
## (one await per byte, the default) or "drive" (one service step per turn).
## Set CPS_FAIR_SAMPLES=1 to include the sorted observations in the JSON.
##
## Each socket starts with all its bytes available. The peer does no
## timed work. Timer lateness starts at the scheduled deadline. Pinned
## delay starts when the timer queues a task for the same worker.
## The per-socket interval includes work on all the other connections.
## intervening_reads counts services of other sockets between consecutive
## reads on one socket. A fair rotation of N busy sockets has N-1 of them.
when not defined(posix):
  {.error: "This benchmark needs POSIX socket pairs".}

import std/[algorithm, atomics, json, monotimes, nativesockets, os, strutils, times]
import std/posix as sys
import cps/[runtime, eventloop, mt, transform]
import cps/io/[tcp, streams]

const BurstCount = 384

type
  Samples = object
    timer, pinned, interval, intervening: seq[int64]
    started, first, due, burstEnd: int64
    reads, driven, closed, burstDone: int
    peers: seq[SocketHandle]
    tasks: seq[CpsVoidFuture]

var
  sockets, iterations, cost: int
  mixed, drive, includeSamples: bool
  burst: int
  done: Atomic[bool]
  stats {.threadvar.}: Samples

proc nowNs(): int64 {.inline.} = getMonoTime().ticks

proc summarize(values: var seq[int64]): JsonNode =
  if values.len == 0: return %* {"count": 0}
  values.sort()
  # Nearest rank without multiplying a potentially large sample count.
  template upper(n: int): int64 = values[values.high - values.len div n]
  result = %* {"count": values.len, "p50": upper(2), "p99": upper(100),
               "p99_9": upper(1000), "p99_99": upper(10000), "max": values[^1]}
  if includeSamples: result["samples"] = %values

proc report() =
  let finishedAt = nowNs()
  let elapsed = finishedAt - stats.started
  # The worker may finish while an overdue timer is still behind a
  # burst of earlier deadlines. Keep that lower bound out of the p99.
  let pending = if stats.due == 0: 0'i64 else: max(0'i64, finishedAt - stats.due)
  doAssert stats.reads == sockets * iterations
  doAssert stats.intervening.len == stats.reads - sockets
  doAssert stats.interval.len == stats.intervening.len
  for task in stats.tasks:
    doAssert task.finished and not task.hasError
  for fd in stats.peers: nativesockets.close(fd)
  let result = %* {
    "reads": stats.reads, "elapsed_ns": elapsed, "driven_reads": stats.driven,
    "intervening_reads": summarize(stats.intervening),
    "first_read_ns": stats.first, "burst_end_ns": stats.burstEnd,
    "timer_lateness_ns": summarize(stats.timer),
    "unfinished_timer_late_ns": pending,
    "pinned_delay_ns": summarize(stats.pinned),
    "socket_interval_ns": summarize(stats.interval)}
  reset(stats)
  echo result
  done.store(true, moRelease)

proc checkComplete() =
  if stats.closed == sockets and (burst == 0 or stats.burstDone == BurstCount):
    doAssert deferCurrentWorker(report)

proc work(ns: int) {.inline.} =
  if ns > 0:
    let until = nowNs() + ns.int64
    while nowNs() < until: discard

proc load() =
  work(22_000)
  inc stats.burstDone
  if stats.burstDone == BurstCount:
    stats.burstEnd = nowNs() - stats.started
    checkComplete()

proc pinLoad() =
  load()
  if stats.burstDone < BurstCount:
    doAssert deferCurrentWorker(pinLoad)

proc posted(ctx: pointer) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}: load()

proc armTimer()
proc onTimer() =
  if stats.started == 0: return
  let fired = nowNs()
  stats.timer.add(fired - stats.due)
  if stats.closed == sockets and (burst == 0 or stats.burstDone == BurstCount):
    stats.due = 0
    return
  armTimer()
  doAssert deferCurrentWorker(proc() = stats.pinned.add(nowNs() - fired))

proc armTimer() =
  let deadline = getMonoTime() + initDuration(milliseconds = 1)
  stats.due = deadline.ticks
  when declared(registerTimerAt):
    getEventLoop().registerTimerAt(deadline, onTimer)
  else:
    getEventLoop().registerTimer(1, onTimer)

proc waitInput(s: TcpStream): auto =
  when declared(waitReadableFrame): s.waitReadableFrame(5000)
  else: s.waitReadable(5000)

type Reader = ref object
  input: TcpStream
  previous: int64
  at, step: int

proc receive(reader: Reader) =
  let stamp = nowNs()
  if stats.reads == 0: stats.first = stamp - stats.started
  if reader.step != 0:
    stats.interval.add(stamp - reader.previous)
    stats.intervening.add(int64(stats.reads - reader.at))
  reader.previous = stamp
  var c: char
  doAssert sys.recv(reader.input.fd, addr c, 1, 0) == 1 and c == 'x'
  doAssert currentWorkerId == 0
  inc stats.reads
  reader.at = stats.reads
  if mixed:
    if reader.step mod 10 in 5 .. 7: work(59_000)
    else: work(1200)
  else:
    work(cost)
  inc reader.step

when declared(tcp.driveReadableFrame):
  proc newDriver(reader: Reader):
      proc(stopped: proc(): bool {.closure.}): bool {.closure.} =
    result = proc(stopped: proc(): bool {.closure.}): bool =
      inc stats.driven
      reader.receive()
      reader.step < iterations and not stopped()

proc finishInput(s: TcpStream) =
  s.closeImmediately()
  inc stats.closed
  checkComplete()

proc receiveIndividually(s: TcpStream): CpsVoidFuture {.cps.} =
  let reader = Reader(input: s)
  while reader.step < iterations:
    await waitInput(s)
    reader.receive()
  finishInput(s)

when declared(tcp.driveReadableFrame):
  proc receiveRepeatedly(s: TcpStream): CpsVoidFuture {.cps.} =
    let reader = Reader(input: s)
    let onReady = newDriver(reader)
    while reader.step < iterations:
      let before = reader.step
      await s.driveReadableFrame(5000, onReady)
      if before == reader.step: reader.receive()
    finishInput(s)

proc consume(s: TcpStream): CpsVoidFuture =
  when declared(tcp.driveReadableFrame):
    if drive: return receiveRepeatedly(s)
  receiveIndividually(s)

proc setup(id: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let data = repeat('x', iterations)
    for i in 0 ..< sockets:
      var p: array[2, cint]
      doAssert sys.socketpair(sys.AF_UNIX, sys.SOCK_STREAM, 0, p) == 0
      let reader = SocketHandle(p[0])
      setBlocking(reader, false)
      stats.peers.add(SocketHandle(p[1]))
      stats.tasks.add(consume(newTcpStream(reader)))
      doAssert not stats.tasks[^1].finished
      doAssert sys.send(SocketHandle(p[1]), unsafeAddr data[0], iterations, 0) == iterations
    stats.interval = newSeqOfCap[int64](sockets * iterations)
    stats.intervening = newSeqOfCap[int64](sockets * iterations)
    stats.timer = newSeqOfCap[int64](4096)
    stats.pinned = newSeqOfCap[int64](4096)
    let loop = getEventLoop()
    if burst == 4:
      doAssert deferCurrentWorker(pinLoad)
    elif burst != 0:
      for i in 0 ..< BurstCount:
        case burst
        of 1: loop.scheduleCallback(load)
        of 2: loop.postRawToEventLoop(posted, nil)
        else: loop.registerTimer(0, load)
    stats.started = nowNs()
    armTimer()

sockets = if paramCount() >= 1: parseInt(paramStr(1)) else: 128
iterations = if paramCount() >= 2: parseInt(paramStr(2)) else: 64
mixed = paramCount() >= 3 and paramStr(3) == "bursts"
cost = if paramCount() >= 3 and not mixed: parseInt(paramStr(3)) else: 36_000
if paramCount() >= 4:
  case paramStr(4)
  of "none": discard
  of "ready": burst = 1
  of "posted": burst = 2
  of "timers": burst = 3
  of "pinned": burst = 4
  else: quit("Expected none, ready, posted, pinned or timers")
if paramCount() >= 5:
  case paramStr(5)
  of "wait": discard
  of "drive":
    when declared(tcp.driveReadableFrame): drive = true
    else: quit("This runtime lacks driveReadableFrame")
  else: quit("Expected wait or drive")
includeSamples = getEnv("CPS_FAIR_SAMPLES") == "1"
doAssert sockets in 1 .. 4096 and iterations in 1 .. 4096 and cost >= 0
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
let until = getMonoTime() + initDuration(seconds = 30)
while not done.load(moAcquire) and getMonoTime() < until: os.sleep(1)
doAssert done.load(moAcquire), "timeout waiting for socket and callback completion"
shutdownMtRuntime(rt)

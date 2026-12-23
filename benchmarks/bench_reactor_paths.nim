## Local reactor, ready-await and loopback TCP operation costs.
##
## Run from the repository root with
##   nim c -r --mm:arc -d:release -d:nimAllocStats benchmarks/bench_reactor_paths.nim
##
## Each row gives the operation name, count, elapsed nanoseconds and the
## allocation counters. The first 4,096 local operations and 64 socket
## round trips per case warm up the paths. Compare the longer rows across
## repeated runs of the same memory manager on an otherwise idle machine.
import cps/[runtime, eventloop, transform]
import cps/io/[buffered, streams, tcp]
import std/[monotimes, times]
when not defined(nimAllocStats):
  {.error: "Compile with -d:nimAllocStats".}

proc ready(n: int, value: CpsFuture[int]): CpsFuture[int] {.cps.} =
  var count = 0
  for i in 0 ..< n:
    let x = await value
    count += x
  return count

proc protected(n: int, value: CpsFuture[int]): CpsFuture[int] {.cps.} =
  var count = 0
  for i in 0 ..< n:
    try:
      let x = await value
      count += x
    except CatchableError:
      return -1
  return count

var callbacks = 0
proc note() = inc callbacks
proc supply(s: AsyncStream, buf: pointer, size: int): int =
  cast[ptr char](buf)[] = 'v'
  1

let loop = getEventLoop()
let reader = newBufferedReader(AsyncStream(readIntoProc: supply), 128)
let value = completedFuture(1)

template record(name: string, n: int, work: untyped) =
  block:
    let start = getMonoTime()
    let before = getAllocStats()
    work
    let cost = getAllocStats() - before
    let elapsed = (getMonoTime() - start).inNanoseconds
    echo name, " ", n, " ", elapsed, " ", cost

proc run(n: int) =
  record("ready", n):
    doAssert ready(n, value).read() == n
  record("inside-try", n):
    doAssert protected(n, value).read() == n
  record("direct-fill", n):
    for i in 0 ..< n:
      doAssert reader.fillBuffer().read()
      doAssert reader.bufferedChar(0) == 'v'
      reader.consumeBuffered(1)
  let initial = callbacks
  record("local-post", n):
    for i in 0 ..< n div 16:
      for j in 0 ..< 16: loop.scheduleCallback(note)
      discard loop.poll()
  doAssert callbacks - initial == n
  for width in [8, 128, 4096]:
    record("timer-cancel-" & $width, n):
      for i in 0 ..< n div width:
        for j in 0 ..< width:
          let h = loop.registerTimer(60000 + (j mod 91), note)
          h.cancel()
        discard loop.poll()
        doAssert loop.pendingTimerCount() == 0
  doAssert callbacks - initial == n
  for width in [8, 128, 4096]:
    record("timer-fire-" & $width, n):
      for i in 0 ..< n div width:
        for j in 0 ..< width:
          discard loop.registerTimer(0, note)
        discard loop.poll()
        doAssert loop.pendingTimerCount() == 0
  doAssert callbacks - initial == n * 4

proc runSockets(n: int) =
  let listener = tcpListen("127.0.0.1", 0)
  let accepting = listener.accept()
  let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
  let server = runCps(accepting)
  let sender = client.AsyncStream
  let receiver = server.AsyncStream
  let letter = "a"
  let other = "b"
  # Time the complete send and receive. TCP may split the two spans,
  # so check both possible non-empty first reads.
  record("tcp-write-read", n):
    for i in 0 ..< n:
      let sent = sender.write(letter)
      runCps(sent)
      sent.read()
      doAssert runCps(receiver.read(1)) == letter
  record("tcp-vector-read", n):
    for i in 0 ..< n:
      let sent = sender.writevBorrowed(unsafeAddr letter[0], 1, unsafeAddr other[0], 1)
      runCps(sent)
      sent.read()
      let part = runCps(receiver.read(2))
      if part.len < 2:
        doAssert part == letter and runCps(receiver.read(1)) == other
      else: doAssert part == "ab"
  server.closeImmediately()
  client.closeImmediately()
  listener.close()

run(4096)
runSockets(64)
run(262144)
runSockets(8192)

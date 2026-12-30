## Every client has a fresh byte available throughout this run.
## A service counts only at a successful read. Reentry is optional. No
## batch widths, queue fields, clock reads, sleeps or selector-order oracle.
import cps/eventloop
from std/nativesockets import setBlocking, SocketHandle
from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close
import std/strutils

type Pair = array[2, cint]

proc trial(n, depth: int) =
  let loop = newEventLoop()
  loop.enableCrossThreadWake()
  var peers = newSeq[Pair](n)
  var levels, served, markers: int
  let turns = n * 4
  let possible = turns * (depth + 1)
  let supply = newString(possible + 1)
  var trace = newSeqOfCap[int](possible)
  var ends = newSeqOfCap[int](turns)
  proc mark() = inc markers
  proc watch(i: int) =
    loop.registerRead(peers[i][0].int, proc() =
      var c: char
      doAssert read(peers[i][0], addr c, 1) == 1
      inc served
      trace.add(i)
      if levels < depth:
        inc levels
        try: discard loop.poll()
        finally: dec levels
      loop.scheduleCallback(mark))
  for i in 0 ..< n:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, peers[i]) == 0
    setBlocking(SocketHandle(peers[i][0]), false)
    watch(i)
    doAssert write(peers[i][1], unsafeAddr supply[0], supply.len) == supply.len
  for t in 0 ..< turns:
    let before = served
    discard loop.poll()
    doAssert markers == served and served - before in 1 .. (depth + 1)
    ends.add(served)
  doAssert loop.userIoHandleCount() == n and loop.getStats.callbackErrors == 0
  for p in peers:
    loop.unregister(p[0].int)
    for fd in p: discard close(fd)
  loop.disableCrossThreadWake()
  echo n, " ", depth, " ", ends.join(","), " ", trace.join(",")

let previous = isSchedulerWorker
isSchedulerWorker = true
try:
  for depth in [0, 1, 2, 4]:
    for n in [2, 3, 5, 9, 15, 16, 17, 29, 31, 32, 33, 37, 47, 63, 64, 65, 66, 79, 96, 97, 113, 127, 128, 129]:
      trial(n, depth)
finally:
  isSchedulerWorker = previous

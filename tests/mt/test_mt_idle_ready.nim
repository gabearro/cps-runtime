## No heartbeat, poll driver or timer. Helpers park before publication and
## the original worker does not make progress until all input is served.
import cps/io/tcp
when declared(watchReadyTcp):
  import std/[atomics, monotimes, nativesockets, os, strutils, times]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  import cps/[mt, transform]
  import cps/io/streams

  const Workers = 3
  const Count = 72
  const Cancelled = Count
  var pairs: array[Count + 1, array[2, cint]]
  var group = newReadyTcpGroup(Workers, slotsPerWorker = Count + 1)
  var worker {.threadvar.}: IdleTcpWorker
  var tasks {.threadvar.}: seq[CpsVoidFuture]
  var clients {.threadvar.}: seq[TcpStream]
  var ready, served, retired, stopped: Atomic[int]
  var paused, releaseGate: Atomic[bool]
  var admitted: array[Count, Atomic[int]]
  var waiting: array[Workers, Atomic[int]]

  template until(condition: untyped) =
    block:
      let deadline = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < deadline, astToStr(condition)
        sleep(1)

  proc park(client: TcpStream): CpsVoidFuture {.cps.} =
    try:
      await client.waitAtMessageBoundary()
      doAssert false, "owner processed a claimed socket"
    except ConnectionClosedError:
      doAssert currentWorkerId == 0 and client.closed
      discard retired.fetchAdd(1, moRelease)

  proc available(): bool =
    waiting[currentWorkerId].store(getThreadId(), moRelease)
    true

  proc receive(client: TcpStream): char =
    doAssert client.readIntoProc(client, addr result, 1) == 1

  proc take(client: TcpStream) =
    doAssert currentWorkerId in [1, 2] and not releaseGate.load(moAcquire)
    let id = client.receive().ord
    doAssert id < Count
    doAssert admitted[id].fetchAdd(1, moAcquireRelease) == 0
    clients.add client
    # The first winner on each worker needs the other worker to progress.
    # No claim lock may span application code.
    if clients.len == 1:
      discard ready.fetchAdd(1, moAcquireRelease)
      until ready.load(moAcquire) == Workers - 1
    doAssert worker.takeIdleTcp() == nil
    discard served.fetchAdd(1, moRelease)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(if id == 1: 4 else: 16, available, take)
      if id == 0:
        for i in 0 .. Count:
          let client = newTcpStream(SocketHandle(pairs[i][0]))
          clients.add client
          doAssert worker.enrollIdleTcp(client)
          tasks.add park(client)
      doAssert getEventLoop().pendingTimerCount() == 0

  proc asleep(id: int): bool =
    # Where procfs is available, also confirm that the helper has actually
    # entered a kernel wait. There is no worker wake after this barrier.
    let tid = waiting[id].load(moAcquire)
    if tid == 0: return false
    let path = "/proc/self/task/" & $tid & "/stat"
    if not fileExists(path): return true
    let info = readFile(path)
    let tail = info.rfind(')')
    tail > 0 and info[tail + 2] == 'S'

  proc finish() =
    if currentWorkerId != 0:
      for client in clients:
        # Even-indexed clients initially had only one byte. Their original
        # descriptors needed the retirement wake even with no local input.
        let id = client.receive().ord
        var reply = char(id)
        doAssert posix.write(client.fd.cint, addr reply, 1) == 1
    else:
      doAssert tasks[Cancelled].isCancelled
      for i in 0 ..< Count: doAssert tasks[i].finished and not tasks[i].hasError
    worker.close()
    worker.close()
    for client in clients: client.closeImmediately()
    reset(clients)
    reset(tasks)
    worker = nil
    discard stopped.fetchAdd(1, moRelease)

  for pair in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: setBlocking(SocketHandle(fd), false)
  let rt = newMultiThreadRuntime(numWorkers = Workers)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(0, proc() =
    tasks[Cancelled].cancel()
    doAssert tasks[Cancelled].isCancelled
    paused.store(true, moRelease)
    until releaseGate.load(moAcquire)
    doAssert clients[Cancelled].receive().ord == Cancelled)
  until paused.load(moAcquire)
  until asleep(1) and asleep(2)
  for i in countdown(Count, 0):
    var bytes = [char(i), char(i)]
    let n = 1 + (i mod 2)
    doAssert posix.write(pairs[i][1], addr bytes[0], n) == n
  until served.load(moAcquire) == Count
  doAssert retired.load(moAcquire) == 0
  releaseGate.store(true, moRelease)
  until retired.load(moAcquire) == Count
  doAssert rt.pinnedCallbackDispatcher(0, finish)
  until stopped.load(moAcquire) == 1
  for i in countup(0, Count - 1, 2):
    var byte = char(i)
    doAssert posix.write(pairs[i][1], addr byte, 1) == 1
  for i in 1 ..< Workers:
    doAssert rt.pinnedCallbackDispatcher(i, finish)
  until stopped.load(moAcquire) == Workers
  rt.shutdownMtRuntime()
  for i, pair in pairs:
    if i < Count:
      var reply: char
      doAssert posix.read(pair[1], addr reply, 1) == 1 and reply.ord == i
    discard posix.close(pair[1])
  echo "PASS: sleeping peers served 72 sockets once without a timer or owner progress"
else:
  echo "SKIP: native Linux selector required"

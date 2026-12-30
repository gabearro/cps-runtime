## Force transitions which are difficult to reproduce with real signals and
## descriptor exhaustion. All successful I/O still uses loopback sockets.
when defined(linux) and not defined(android) and (defined(gcc) or defined(clang)):
  import std/[monotimes, nativesockets, os, strutils, times]
  from std/posix import EINTR, EAGAIN, ENOSPC, EMFILE, EIO, ECONNABORTED, EADDRNOTAVAIL,
    alarm, fcntl, FD_CLOEXEC, F_GETFD, ENOSYS, O_NONBLOCK, F_GETFL
  import cps/[eventloop, transform]
  from cps/eventloop {.all.} as loopInternals import NativeSockets
  from std/importutils import privateAccess
  from cps/private/platform import SocketAttemptLimit
  when compileOption("threads"):
    import cps/[reactorpool, mt]
  import cps/io/[tcp, streams, timeouts, udp]

  {.compile: "socket_faults.c".}
  {.passL: "-Wl,--wrap=send,--wrap=writev,--wrap=recv,--wrap=sendto,--wrap=recvfrom,--wrap=fcntl,--wrap=accept4".}
  {.passL: "-Wl,--wrap=connect,--wrap=getsockopt,--wrap=epoll_create1,--wrap=epoll_ctl,--wrap=epoll_wait,--wrap=poll,--wrap=__poll_chk,--wrap=pipe2,--wrap=pthread_create".}

  type Operation = enum
    sendCall, vectorCall, receiveCall, duplicateCall, acceptCall, dialCall,
    statusCall, addCall, waitCall, setFlagsCall, pipeCall, removeCall,
    packetOut, packetIn, recheckCall, hintAddCall, hintRenewCall

  proc inject(op, fd, count, err, limit: cint) {.importc: "socket_fault".}
  proc hits(op: cint): cint {.importc: "socket_hits".}
  proc barrier(cb: proc() {.cdecl.}) {.importc: "socket_barrier".}

  proc fault(op: Operation, fd: SocketHandle, err: cint, count = 1, limit = -1) =
    inject(op.cint, fd.cint, count.cint, err, limit.cint)

  template until(condition: untyped) =
    block:
      let deadline = getMonoTime() + initDuration(seconds = 2)
      while not (condition) and getMonoTime() < deadline:
        discard getEventLoop().poll()
      doAssert condition

  template connected(body: untyped) =
    block:
      let listener = tcpListen("127.0.0.1", 0)
      let accepting = listener.accept()
      let tx {.inject.} = runCps(tcpConnectIp("127.0.0.1", listener.localPort))
      let rx {.inject.} = runCps(accepting)
      listener.close()
      try:
        body
      finally:
        tx.closeImmediately()
        rx.closeImmediately()

  proc checkBytes(s: TcpStream, value: string) =
    var received = ""
    while received.len < value.len:
      let reading = s.AsyncStream.read(128)
      until reading.finished
      doAssert not reading.hasError and reading.read().len > 0
      received.add reading.read()
    doAssert received == value

  template test(name: static string, body: untyped) =
    if paramCount() == 0 or paramStr(1) == name:
      block:
        body
      discard getEventLoop().poll()
      doAssert getEventLoop().userIoHandleCount == 0
      doAssert getEventLoop().pendingTimerCount == 0
      echo "PASS: ", name

  var cancelRead: CpsFuture[string]
  var cancelWrite: CpsVoidFuture
  var releasedInsideCall: bool

  proc interruptRead() {.cdecl.} =
    cancelRead.cancel()
    releasedInsideCall = cancelRead.finished

  proc interruptWrite() {.cdecl.} =
    cancelWrite.cancel()
    releasedInsideCall = cancelWrite.finished

  when compileOption("gc", "atomicArc") and compileOption("threads"):
    type CancelJob = object
      target: pointer
      settled: bool

    proc cancelOnThread(job: ptr CancelJob) {.thread.} =
      {.cast(gcsafe).}:
        let target {.cursor.} = cast[CpsVoidFuture](job.target)
        target.cancel()
        job.settled = target.finished

    proc duringWrite() {.cdecl.} =
      var job = CancelJob(target: cast[pointer](cancelWrite))
      var worker: Thread[ptr CancelJob]
      createThread(worker, cancelOnThread, addr job)
      joinThread(worker)
      releasedInsideCall = job.settled

  # Initialize the main selector before any descriptor-count assertions.
  discard getEventLoop()

  test "send":
    connected:
      fault(sendCall, tx.fd, EINTR, 2)
      let write = tx.AsyncStream.write("abc")
      doAssert write.finished and not write.hasError and hits(sendCall.cint) == 2
      rx.checkBytes("abc")
      fault(sendCall, tx.fd, 0, limit = 0)
      let zero = tx.AsyncStream.write("x")
      doAssert zero.finished and zero.getError() of ConnectionClosedError

  test "writev":
    connected:
      let head = "head"
      let body = "body"
      for sent in 1 ..< head.len + body.len:
        fault(vectorCall, tx.fd, 0, limit = sent)
        var write: CpsVoidFuture
        if sent mod 2 == 0:
          tx.startWritevBorrowed(head, unsafeAddr body[0], body.len, write)
        else:
          write = tx.pollWritevBorrowed(head, unsafeAddr body[0], body.len)
        doAssert write != nil and not write.finished
        let op = if sent < head.len: vectorCall else: sendCall
        fault(op, tx.fd, EINTR, 2)
        until write.finished
        doAssert not write.hasError and hits(op.cint) == 2
        rx.checkBytes(head & body)

  test "writeProgress":
    # Drive a vector write through a sequence of short sends, interruptions
    # and would-block results. The model tracks only bytes accepted by the
    # kernel. No retry may advance an offset or release the writer early.
    connected:
      for length in [1, 4, 17]:
        let header = "abcdefghijklmnopq"[0 ..< length]
        let payload = "0123456789ABCDEF"
        let expected = header & payload
        for cancelAt in [1, length, length + 1, expected.len]:
          fault(vectorCall, tx.fd, EAGAIN)
          let write = tx.pollWritevBorrowed(header, unsafeAddr payload[0], payload.len)
          doAssert write != nil and not write.finished
          var offset = 0
          while offset < cancelAt:
            let op = if offset < length: vectorCall else: sendCall
            for code in [EINTR, EAGAIN]:
              let count = if code == EINTR: SocketAttemptLimit else: 1
              fault(op, tx.fd, code, count)
              until hits(op.cint) == count
              doAssert not write.finished
              doAssert tx.AsyncStream.write("extra").getError() of AsyncIoError
            let step = min(1 + offset mod 4, cancelAt - offset)
            fault(op, tx.fd, 0, limit = step)
            until hits(op.cint) == 1
            offset += step
            doAssert write.finished == (offset == expected.len)
          if offset == expected.len:
            write.read()
          else:
            write.cancel()
            doAssert write.isCancelled
          runCps(tx.AsyncStream.write(":end"))
          rx.checkBytes(expected[0 ..< offset] & ":end")

  test "interruptBudget":
    connected:
      fault(sendCall, tx.fd, EINTR, 64)
      let write = tx.AsyncStream.write("deferred")
      doAssert not write.finished and hits(sendCall.cint) in 1 ..< 64
      until write.finished
      doAssert not write.hasError
      fault(receiveCall, rx.fd, EINTR, 64)
      let read = rx.AsyncStream.read(100)
      doAssert not read.finished and hits(receiveCall.cint) in 1 ..< 64
      until read.finished
      doAssert read.read() == "deferred"

  test "duplicate":
    connected:
      fault(sendCall, tx.fd, EAGAIN)
      fault(duplicateCall, tx.fd, EINTR)
      let write = tx.AsyncStream.write("dup")
      doAssert not write.finished and hits(duplicateCall.cint) == 1
      until write.finished
      doAssert not write.hasError
      doAssert (fcntl(tx.writeWaitHandle().cint, F_GETFD) and FD_CLOEXEC) != 0
      rx.checkBytes("dup")

  test "accept":
    let sock = tcpListen("127.0.0.1", 0)
    for code in [EINTR, ECONNABORTED]:
      let peer = runCps(tcpConnectIp("127.0.0.1", sock.localPort))
      fault(acceptCall, sock.fd, code, 2)
      let accepting = sock.accept()
      until accepting.finished
      doAssert not accepting.hasError and hits(acceptCall.cint) == 2
      accepting.read().closeImmediately()
      peer.closeImmediately()
    sock.close()

  test "pressure":
    let sock = tcpListen("127.0.0.1", 0)
    let peer = runCps(tcpConnectIp("127.0.0.1", sock.localPort))
    fault(acceptCall, sock.fd, EMFILE, 4)
    var errors = 0
    var completed = false
    sock.acceptEach(proc(client: TcpStream) =
      completed = true
      client.closeImmediately()
    , proc(err: ref CatchableError) =
      doAssert err of AsyncIoError
      inc errors
    )
    until errors > 0
    doAssert getEventLoop().userIoHandleCount == 0
    doAssert getEventLoop().pendingTimerCount == 1
    until completed
    doAssert errors == 4
    sock.close()
    peer.closeImmediately()

  test "pressureClose":
    let sock = tcpListen("127.0.0.1", 0)
    let peer = runCps(tcpConnectIp("127.0.0.1", sock.localPort))
    fault(acceptCall, sock.fd, EMFILE)
    sock.acceptEach(proc(client: TcpStream) =
      doAssert false
    , proc(err: ref CatchableError) = sock.close())
    until sock.closed
    peer.closeImmediately()

  test "connect":
    let sock = tcpListen("127.0.0.1", 0)
    fault(dialCall, osInvalidSocket, EINTR)
    fault(statusCall, osInvalidSocket, EINTR)
    let connecting = tcpConnectIp("127.0.0.1", sock.localPort)
    until connecting.finished
    doAssert not connecting.hasError
    doAssert hits(dialCall.cint) == 1 and hits(statusCall.cint) == 1
    connecting.read().closeImmediately()
    fault(statusCall, osInvalidSocket, EIO)
    let failed = tcpConnectIp("127.0.0.1", sock.localPort)
    until failed.finished
    doAssert failed.hasError and osErrorMsg(OSErrorCode(EIO)) in failed.getError.msg
    sock.close()

  test "dialExhausted":
    let sock = tcpListen("127.0.0.1", 0)
    let accepted = sock.accept()
    fault(dialCall, osInvalidSocket, EADDRNOTAVAIL)
    let failed = tcpConnectIp("127.0.0.1", sock.localPort)
    until failed.finished
    doAssert failed.hasError and osErrorMsg(OSErrorCode(EADDRNOTAVAIL)) in failed.getError.msg
    doAssert not accepted.finished
    sock.close()
    until accepted.finished
    doAssert accepted.getError() of ConnectionClosedError

  test "readAtCancel":
    connected:
      for err in [0.cint, EAGAIN]:
        let read = rx.AsyncStream.read(4)
        read.ensureShared()
        cancelRead = withTimeout(withTimeout(read, 1000), 2000)
        runCps(tx.AsyncStream.write("data"))
        fault(receiveCall, rx.fd, err)
        barrier(interruptRead)
        until cancelRead.finished
        doAssert hits(receiveCall.cint) == 1 and not releasedInsideCall
        if err == 0:
          doAssert cancelRead.read() == "data"
        else:
          doAssert cancelRead.isCancelled and read.isCancelled
          rx.checkBytes("data")
        cancelRead = nil

  test "writeAtCancel":
    connected:
      let head = "abcd"
      let body = "efgh"
      for sent in [0, 3, 5, 8]:
        fault(vectorCall, tx.fd, EAGAIN)
        var write: CpsVoidFuture
        tx.startWritevBorrowed(head, unsafeAddr body[0], body.len, write)
        doAssert write != nil and not write.finished
        write.ensureShared()
        cancelWrite = withTimeout(withTimeout(write, 1000), 2000)
        fault(vectorCall, tx.fd, if sent == 0: EAGAIN else: 0.cint, limit = sent)
        barrier(interruptWrite)
        until cancelWrite.finished
        doAssert hits(vectorCall.cint) == 1 and not releasedInsideCall
        if sent == 8:
          doAssert not cancelWrite.hasError
        else:
          doAssert cancelWrite.isCancelled and write.isCancelled
        # A partial write cannot retract its prefix or send a cancelled tail.
        runCps(tx.AsyncStream.write("!"))
        rx.checkBytes((head & body)[0 ..< sent] & "!")
        cancelWrite = nil

  when compileOption("gc", "atomicArc") and compileOption("threads"):
    test "foreignCancellation":
      connected:
        let head = "abcd"
        let body = "efgh"
        for attempt in 0 ..< 64:
          fault(vectorCall, tx.fd, EAGAIN)
          let write = tx.pollWritevBorrowed(head, unsafeAddr body[0], body.len)
          cancelWrite = if attempt mod 2 == 0: write else: withTimeout(write, 1000)
          cancelWrite.ensureShared()
          let sent = 1 + attempt mod 8
          fault(vectorCall, tx.fd, 0, limit = sent)
          barrier(duringWrite)
          until cancelWrite.finished
          doAssert not releasedInsideCall
          doAssert cancelWrite.isCancelled == (sent < 8)
          doAssert write.isCancelled == (sent < 8)
          runCps(tx.AsyncStream.write("!"))
          rx.checkBytes((head & body)[0 ..< sent] & "!")
          cancelWrite = nil

  test "datagramInterrupt":
    let receiver = newUdpSocket()
    receiver.bindAddr("127.0.0.1", 0)
    let sender = newUdpSocket()
    fault(packetOut, sender.fd, EINTR, 2)
    doAssert sender.trySendToAddr("tested", "127.0.0.1", receiver.localPort())
    fault(packetIn, receiver.fd, EINTR, 2)
    let read = receiver.recvFrom()
    until read.finished
    doAssert read.read().data == "tested" and hits(packetIn.cint) == 2
    receiver.close()
    sender.close()

  test "datagramRetry":
    let receiver = newUdpSocket()
    receiver.bindAddr("127.0.0.1", 0)
    let sender = newUdpSocket()
    let port = receiver.localPort()
    let reading = sender.recvFrom()
    fault(packetOut, sender.fd, EAGAIN, 3)
    let a = sender.sendToAddr("do not send", "127.0.0.1", port)
    let b = sender.sendToAddrBytes(@[byte 65], "127.0.0.1", port)
    let c = sender.sendToAddr("cancel me too", "127.0.0.1", port)
    doAssert not a.finished and not b.finished and not c.finished
    a.cancel()
    c.cancel()
    until b.finished
    doAssert not b.hasError
    let response = receiver.recvFrom()
    until response.finished
    doAssert response.read().data == "A"
    fault(packetOut, sender.fd, EAGAIN)
    let last = sender.sendToAddr("old socket", "127.0.0.1", port)
    let retired = sender.fd
    sender.close()
    doAssert last.finished and last.getError() of ConnectionClosedError
    doAssert reading.finished and reading.getError() of ConnectionClosedError
    let replacement = newUdpSocket()
    doAssert replacement.fd == retired
    runCps(cpsSleep(5))
    doAssert replacement.trySendToAddr("next", "127.0.0.1", port)
    doAssert runCps(receiver.recvFrom()).data == "next"
    receiver.close()
    replacement.close()

  proc openFds(): int =
    for _ in walkDir("/proc/self/fd"): inc result

  when compileOption("threads"):
    proc startupFault(pipeNumber, workerNumber: cint) {.importc: "startup_fault".}
    proc ready(index: int) {.gcsafe.} = discard
    proc rejectSecond(index: int) {.gcsafe.} =
      if index == 1: raise newException(ValueError, "setup failed")

    proc selectorFault(n: cint) {.importc: "selector_fault".}

    # Bound a startup deadlock when run directly or by the Nimble test task.
    discard alarm(30)
    when NativeSockets:
      test "poolSelectorFailure":
        # Selector creation runs inside the runtime initialization lock.
        # The other shards must be able to finish starting and unwind.
        let before = openFds()
        selectorFault(2)
        var rejected = false
        try:
          let pool = startReactorPool(ready, numReactors = 4, pinReactors = false)
          pool.shutdown()
        except CatchableError:
          rejected = true
        doAssert rejected and openFds() == before
        let fresh = startReactorPool(ready, numReactors = 2, pinReactors = false)
        fresh.shutdown()
        doAssert openFds() == before

    test "poolSetupFailure":
      let before = openFds()
      var rejected = false
      try:
        let pool = startReactorPool(rejectSecond, numReactors = 4, pinReactors = false)
        pool.shutdown()
      except CatchableError:
        rejected = true
      doAssert rejected and openFds() == before

    test "poolStartup":
      let before = openFds()
      for mode in 0 .. 2:
        if mode == 0: startupFault(2, 0)
        elif mode == 1: startupFault(0, 3)
        else: startupFault(0, 0)
        var rejected = false
        try:
          let pool = startReactorPool(ready, numReactors = 4, pinReactors = false)
          pool.shutdown()
        except CatchableError:
          rejected = true
        doAssert rejected == (mode != 2)
        doAssert openFds() == before

    when NativeSockets:
      test "schedulerSelectorFailure":
        # Exercise both the parent selector and worker selectors, then retry.
        let before = openFds()
        for n in [1, 3, 5, 0]:
          selectorFault(n.cint)
          var rejected = false
          try:
            let rt = newMultiThreadRuntime(numWorkers = 4, pinWorkers = false)
            rt.shutdownMtRuntime()
          except CatchableError:
            rejected = true
          doAssert rejected == (n != 0)
          doAssert openFds() == before

    test "schedulerStartup":
      let before = openFds()
      for mode in 0 .. 3:
        if mode == 0: startupFault(1, 0)
        elif mode == 1: startupFault(3, 0)
        elif mode == 2: startupFault(0, 3)
        else: startupFault(0, 0)
        var rejected = false
        try:
          let rt = newMultiThreadRuntime(numWorkers = 4, pinWorkers = false)
          rt.shutdownMtRuntime()
        except CatchableError:
          rejected = true
        doAssert rejected == (mode != 3)
        doAssert openFds() == before

    discard alarm(0)

  when compileOption("threads"):
    test "manualFrameWake":
      proc wait(rx: TcpStream): CpsVoidFuture {.cps.} =
        await rx.waitReadableFrame()

      proc exercise(failFirst: bool) =
        let runtime = newCurrentThreadRuntime()
        withRuntime(runtime.toHandle):
          let loop = getEventLoop()
          connected:
            if failFirst: fault(pipeCall, osInvalidSocket, EMFILE)
            let first = wait(rx)
            doAssert not first.finished and not loop.mtActive
            if failFirst:
              doAssert hits(pipeCall.cint) == 1
              doAssert loop.wakePipeRead == osInvalidSocket
            first.cancel()
            let next = wait(rx)
            doAssert not next.finished and not loop.mtActive
            doAssert loop.wakePipeRead != osInvalidSocket
            runCps(tx.AsyncStream.write("y"))
            until next.finished
            next.read()
            rx.checkBytes("y")
          discard loop.poll()
          doAssert not loop.hasWork()

      let before = openFds()
      for retry in [false, true]:
        exercise(retry)
        doAssert openFds() == before

  test "wakeSetup":
    let loop = newEventLoop()
    let before = openFds()
    fault(pipeCall, osInvalidSocket, ENOSYS)
    fault(setFlagsCall, osInvalidSocket, EIO)
    var rejected = false
    try:
      loop.enableCrossThreadWake()
    except OSError:
      rejected = true
    doAssert rejected and not loop.mtActive
    doAssert openFds() == before
    fault(pipeCall, osInvalidSocket, 0, 0)
    fault(setFlagsCall, osInvalidSocket, 0, 0)
    loop.enableCrossThreadWake()
    for fd in [loop.wakePipeRead, loop.wakePipeWrite]:
      doAssert (fcntl(fd.cint, F_GETFL) and O_NONBLOCK) != 0
      doAssert (fcntl(fd.cint, F_GETFD) and FD_CLOEXEC) != 0
    loop.tryWakeSelector()
    doAssert loop.poll()
    loop.disableCrossThreadWake()
    doAssert openFds() == before

  test "setupError":
    let sock = tcpListen("127.0.0.1", 0)
    let before = openFds()
    fault(setFlagsCall, osInvalidSocket, EIO)
    let dial = tcpConnectIp("127.0.0.1", sock.localPort)
    doAssert dial.finished and dial.getError() of AsyncIoError
    doAssert openFds() == before
    sock.close()

  when NativeSockets:
    test "readRegistration":
      connected:
        fault(addCall, rx.fd, ENOSPC, 2)
        let read = rx.AsyncStream.read(12)
        doAssert read.finished and read.getError() of AsyncIoError
        fault(addCall, rx.fd, ENOSPC, 2)
        let ready = rx.waitReadable(1000)
        doAssert ready.finished and ready.getError() of AsyncIoError
        discard getEventLoop().poll()
        doAssert getEventLoop().pendingTimerCount == 0
        fault(addCall, rx.fd, 0, 0)
        let replacement = rx.AsyncStream.read(12)
        runCps(tx.AsyncStream.write("ok"))
        until replacement.finished
        doAssert replacement.read() == "ok"

    test "writeRegistration":
      connected:
        fault(sendCall, tx.fd, EAGAIN)
        fault(addCall, tx.writeWaitHandle(), ENOSPC, 2)
        let write = tx.AsyncStream.write("bad")
        doAssert write.finished and write.getError() of AsyncIoError
        fault(addCall, tx.writeWaitHandle(), 0, 0)
        runCps(tx.AsyncStream.write("ok"))
        rx.checkBytes("ok")

    test "acceptRegistration":
      let sock = tcpListen("127.0.0.1", 0)
      fault(addCall, sock.fd, ENOSPC, 2)
      let accepting = sock.accept()
      doAssert accepting.finished and accepting.getError() of AsyncIoError
      sock.close()

    test "datagramRegistration":
      let sock = newUdpSocket()
      fault(addCall, sock.fd, ENOSPC, 2)
      let read = sock.recvFrom()
      doAssert read.finished and read.getError() of AsyncIoError
      sock.close()

    test "frameRegistration":
      proc wait(rx: TcpStream): CpsFuture[bool] {.cps.} =
        try:
          await rx.waitReadableFrame(1000)
        except AsyncIoError:
          return true
        return false
      connected:
        fault(addCall, rx.fd, ENOSPC, 2)
        let task = wait(rx)
        until task.finished
        doAssert task.read()
        fault(addCall, rx.fd, 0, 0)
        runCps(tx.AsyncStream.write("still open"))
        rx.checkBytes("still open")

    test "driverRegistration":
      # Exercise a replacement interest, including the regular future
      # fallback used when frame handoff is disabled.
      proc wait(s: TcpStream, step: proc(done: proc(): bool {.closure.}): bool {.closure.}):
          CpsVoidFuture {.cps.} =
        await s.driveReadableFrame(1000, step)
      connected:
        var steps = 0
        proc again(done: proc(): bool {.closure.}): bool =
          doAssert not done()
          inc steps
          var ch: char
          doAssert rx.readIntoProc(rx, addr ch, 1) == 1 and ch == 'a'
          getEventLoop().unregister(rx.fd)
          fault(addCall, rx.fd, ENOSPC, 2)
          return true
        when defined(cpsSharedFuturesOnly):
          fault(addCall, rx.fd, ENOSPC, 2)
        let task = wait(rx, again)
        when not defined(cpsSharedFuturesOnly):
          doAssert not task.finished
          runCps(tx.AsyncStream.write("a"))
        until task.finished
        fault(addCall, rx.fd, 0, 0)
        doAssert task.hasError and task.getError() of AsyncIoError
        when defined(cpsSharedFuturesOnly): doAssert steps == 0
        else: doAssert steps == 1
        runCps(tx.AsyncStream.write("still open"))
        rx.checkBytes("still open")

    test "signalDriverRegistration":
      # Exercise a replacement interest, including the regular future
      # fallback used when frame handoff is disabled.
      proc wait(s: TcpStream, step: SignalReadDriver):
          CpsVoidFuture {.cps.} =
        await s.driveReadableSignal(1000, step)
      connected:
        var steps = 0
        proc again(signal: FrameSignal): bool =
          doAssert not signal.stopped
          inc steps
          var ch: char
          doAssert rx.readIntoProc(rx, addr ch, 1) == 1 and ch == 'a'
          getEventLoop().unregister(rx.fd)
          fault(addCall, rx.fd, ENOSPC, 2)
          return true
        when defined(cpsSharedFuturesOnly):
          fault(addCall, rx.fd, ENOSPC, 2)
        let task = wait(rx, again)
        when not defined(cpsSharedFuturesOnly):
          doAssert not task.finished
          runCps(tx.AsyncStream.write("a"))
        until task.finished
        fault(addCall, rx.fd, 0, 0)
        doAssert task.hasError and task.getError() of AsyncIoError
        when defined(cpsSharedFuturesOnly): doAssert steps == 0
        else: doAssert steps == 1
        runCps(tx.AsyncStream.write("still open"))
        rx.checkBytes("still open")

    test "wakeRegistration":
      let loop = newEventLoop()
      let before = openFds()
      fault(addCall, osInvalidSocket, ENOSPC, 2)
      var rejected = false
      try:
        loop.enableCrossThreadWake()
      except CatchableError:
        rejected = true
      doAssert rejected and not loop.mtActive
      doAssert openFds() == before
      fault(addCall, osInvalidSocket, 0, 0)
      loop.enableCrossThreadWake()
      loop.tryWakeSelector()
      doAssert loop.poll()
      loop.disableCrossThreadWake()
      doAssert openFds() == before

    test "connectRegistration":
      let sock = tcpListen("127.0.0.1", 0)
      let before = openFds()
      fault(addCall, osInvalidSocket, ENOSPC, 2)
      let connecting = tcpConnectIp("127.0.0.1", sock.localPort)
      doAssert connecting.finished and connecting.getError() of AsyncIoError
      doAssert openFds() == before
      sock.close()

    test "persistentRegistration":
      let sock = tcpListen("127.0.0.1", 0)
      var errors = 0
      fault(addCall, sock.fd, ENOSPC, 2)
      sock.acceptEach(proc(client: TcpStream) =
        doAssert false
      , proc(err: ref CatchableError) =
        doAssert err of AsyncIoError
        inc errors
      )
      doAssert errors == 1
      fault(addCall, sock.fd, 0, 0)
      let retry = sock.accept()
      doAssert not retry.finished
      retry.cancel()
      sock.close()

    test "remove":
      connected:
        let loop = getEventLoop()
        let read = rx.AsyncStream.read(4)
        fault(removeCall, rx.fd, EIO)
        read.cancel()
        doAssert read.isCancelled and hits(removeCall.cint) == 1
        let again = rx.AsyncStream.read(4)
        doAssert not again.finished
        runCps(tx.AsyncStream.write("next"))
        until again.finished
        doAssert again.read() == "next"

    test "frameRemove":
      proc wait(rx: TcpStream, ms: int): CpsVoidFuture {.cps.} =
        await rx.waitReadableFrame(ms)

      connected:
        let loop = getEventLoop()
        for ms in [0, 1000]:
          let abandoned = wait(rx, ms)
          doAssert not abandoned.finished
          # Let the old descriptor become readable, then cancel before
          # polling. The selector must repair the failed deletion and
          # still deliver this byte exactly once to the successor.
          runCps(tx.AsyncStream.write("x"))
          fault(removeCall, rx.fd, EIO)
          abandoned.cancel()
          doAssert abandoned.isCancelled and hits(removeCall.cint) == 1
          doAssert loop.userIoHandleCount == 0
          let current = wait(rx, 500)
          until current.finished
          current.read()
          rx.checkBytes("x")
          discard loop.poll()
          doAssert loop.pendingTimerCount == 0 and loop.userIoHandleCount == 0

    test "waitError":
      connected:
        let loop = getEventLoop()
        let read = rx.AsyncStream.read(3)
        fault(waitCall, osInvalidSocket, EIO, 3)
        var raised = false
        for i in 0 .. 2:
          try:
            discard loop.poll()
          except CatchableError:
            raised = true
            break
        doAssert raised and not read.finished
        fault(waitCall, osInvalidSocket, 0, 0)
        runCps(tx.AsyncStream.write("abc"))
        until read.finished
        doAssert read.read() == "abc"

    from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close

    when declared(ReadyTcpGroup) and not defined(cpsSharedFuturesOnly):
      from std/posix import dup

      proc waitAtBoundary(s: TcpStream): CpsVoidFuture {.cps.} =
        await s.waitAtMessageBoundary()

      proc openPair(pair: var array[2, cint]): TcpStream =
        doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
        for fd in pair: setBlocking(SocketHandle(fd), false)
        newTcpStream(SocketHandle(pair[0]))

      proc sendByte(fd: cint, b: char) =
        var byte = b
        doAssert posix.write(fd, addr byte, 1) == 1

      proc takeByte(s: TcpStream, b: char) =
        var byte: char
        doAssert s.readIntoProc(s, addr byte, 1) == 1 and byte == b

      test "readyHintErrors":
        # A failed auxiliary operation must keep the original read viable,
        # avoid an endless retry on the same input and recover next time.
        for op in [hintAddCall, hintRenewCall, duplicateCall, recheckCall]:
          let group = newReadyTcpGroup(2, slotsPerWorker = 1)
          let owner = group.openIdleTcpWorker(0)
          let peer = group.openIdleTcpWorker(1)
          var pair: array[2, cint]
          let s = openPair(pair)
          doAssert owner.enrollIdleTcp(s)
          if op == hintAddCall: fault(op, s.fd, ENOSPC)
          let first = s.waitAtBoundary()
          doAssert not first.finished
          pair[1].sendByte('a')
          case op
          of hintRenewCall:
            fault(recheckCall, s.fd, EINTR)
            fault(op, s.fd, ENOSPC)
          of duplicateCall: fault(op, s.fd, EMFILE)
          of recheckCall: fault(op, s.fd, EIO)
          else: discard
          doAssert peer.takeIdleTcp() == nil and hits(op.cint) == 1
          doAssert peer.takeIdleTcp() == nil
          runCps(first)
          s.takeByte('a')
          let second = s.waitAtBoundary()
          doAssert not second.finished
          pair[1].sendByte('b')
          # An interruption, unlike a hard failure, retries this same wait.
          fault(recheckCall, s.fd, EINTR)
          doAssert peer.takeIdleTcp() == nil and hits(recheckCall.cint) == 1
          let claimed = peer.takeIdleTcp()
          doAssert claimed != nil and claimed.fd != s.fd
          claimed.takeByte('b')
          doAssert owner.takeIdleTcp(false) == nil
          doAssert second.finished and second.getError() of ConnectionClosedError
          claimed.closeImmediately()
          owner.close()
          peer.close()
          discard posix.close(pair[1])

      test "readyHintReplacement":
        let group = newReadyTcpGroup(2, slotsPerWorker = 1)
        let owner = group.openIdleTcpWorker(0)
        let peer = group.openIdleTcpWorker(1)
        var first, second: array[2, cint]
        let old = openPair(first)
        doAssert owner.enrollIdleTcp(old)
        let abandoned = old.waitAtBoundary()
        doAssert not abandoned.finished
        abandoned.cancel()
        doAssert abandoned.isCancelled
        # An alias keeps the old file description registered after a
        # failed deletion. Reuse its slot, number and wait generation.
        let alias = posix.dup(first[0])
        doAssert alias >= 0
        fault(removeCall, old.fd, EIO)
        old.closeImmediately()
        doAssert hits(removeCall.cint) == 1
        first[1].sendByte('x')
        let fresh = openPair(second)
        doAssert second[0] == first[0] and owner.enrollIdleTcp(fresh)
        let waiting = fresh.waitAtBoundary()
        doAssert not waiting.finished
        second[1].sendByte('y')
        # The first hint is stale even though the new socket is readable.
        doAssert peer.takeIdleTcp() == nil and not waiting.finished
        let claimed = peer.takeIdleTcp()
        doAssert claimed != nil
        claimed.takeByte('y')
        var byte: char
        doAssert posix.read(alias, addr byte, 1) == 1 and byte == 'x'
        doAssert owner.takeIdleTcp(false) == nil and fresh.closed
        doAssert waiting.finished and waiting.getError() of ConnectionClosedError
        claimed.closeImmediately()
        owner.close()
        peer.close()
        for fd in [alias, first[1], second[1]]: discard posix.close(fd)

    test "nestedProbeInterrupted":
      # The winner of the first kernel selection can be either socket.
      # Interrupt two attempts to claim the other member of the batch.
      let loop = getEventLoop()
      privateAccess(typeof(loop[]))
      var peers: array[2, array[2, cint]]
      var served: array[2, int]
      var entered = 0
      proc listener(index: int): proc() {.closure.} =
        result = proc() =
          let fd = peers[index][0]
          var x: char
          doAssert posix.read(fd, addr x, 1) == 1 and x == 'q'
          loop.unregister(fd.int)
          inc served[index]
          inc entered
          if entered == 1:
            let epoch = loop.ioBatch
            let start = loop.nextReady
            let rest = loop.pendingEvents
            doAssert rest == 1
            fault(recheckCall, SocketHandle(peers[1-index][0]), EINTR, 2)
            for attempt in 1 .. 2:
              doAssert not loop.poll()
              doAssert hits(recheckCall.cint) == attempt.cint
              doAssert loop.nextReady == start and loop.pendingEvents == rest
              doAssert loop.ioBatch == epoch and entered == 1
            doAssert loop.poll() and entered == 2 and loop.ioBatch == epoch
      for i in 0 .. 1:
        doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, peers[i]) == 0
        let fd = SocketHandle(peers[i][0])
        setBlocking(fd, false)
        loop.armReadWatch(fd, listener(i))
        var token = 'q'
        doAssert posix.write(peers[i][1], addr token, 1) == 1
      doAssert loop.poll() and served == [1, 1]
      doAssert not loop.poll()
      for pair in peers:
        for fd in pair: discard posix.close(fd)

    when NativeSockets:
      from cps/private/socket_selector import fd
      test "interruptedAfterDryPeer":
        # Match the fault to the third FD in the actual kernel batch.
        # Each nested poll first observes a live but now dry registration.
        let loop = newEventLoop()
        privateAccess(typeof(loop[]))
        var peers: array[3, array[2, cint]]
        var served, idle, target: int
        proc take(key: int) =
          var x: char
          doAssert posix.read(cint(key), addr x, 1) == 1 and x == 'q'
        proc listener(key: int): proc() {.closure.} =
          result = proc() =
            inc served
            doAssert served == 1 or (served == 2 and key == target)
            take(key)
            loop.unregister(key)
            if served != 1: return
            let epoch = loop.ioBatch
            let start = loop.nextReady
            doAssert loop.pendingEvents == 2
            idle = loop.readyEvents[][start].fd
            target = loop.readyEvents[][start + 1].fd
            take(idle)
            fault(recheckCall, SocketHandle(target), EINTR, 2)
            for attempt in 1 .. 2:
              doAssert not loop.poll()
              doAssert hits(recheckCall.cint) == attempt.cint
              doAssert loop.ioBatch == epoch and served == 1
              doAssert loop.nextReady == start and loop.pendingEvents == 2
            doAssert loop.poll() and served == 2 and loop.ioBatch == epoch
            doAssert loop.pendingEvents == 0
        for p in peers.mitems:
          doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, p) == 0
          let handle = SocketHandle(p[0])
          setBlocking(handle, false)
          loop.armReadWatch(handle, listener(int(p[0])))
          var token = 'q'
          doAssert posix.write(p[1], addr token, 1) == 1
        doAssert loop.poll() and served == 2
        doAssert not loop.poll() and loop.userIoHandleCount == 1
        loop.unregister(idle)
        for p in peers:
          for raw in p: discard posix.close(raw)

    test "renewalProbeInterrupted":
      # A replacement waiting in the priority FIFO must keep its place
      # through EINTR. Falling through to epoll would deliver too early.
      let loop = newEventLoop()
      var pair: array[2, cint]
      doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
      let fd = SocketHandle(pair[0])
      var obsolete, calls = 0
      loop.armReadWatch(fd, proc() = inc obsolete)
      loop.armReadWatch(fd, proc() =
        inc calls
        loop.unregister(fd.int))
      var token = 'q'
      doAssert posix.write(pair[1], addr token, 1) == 1
      fault(recheckCall, fd, EINTR, 2)
      for attempt in 1 .. 2:
        doAssert not loop.poll() and calls == 0 and obsolete == 0
        doAssert hits(recheckCall.cint) == attempt.cint
      doAssert loop.poll() and calls == 1 and obsolete == 0
      doAssert not loop.poll() and loop.userIoHandleCount == 0
      for raw in pair: discard posix.close(raw)

    test "waitInterruptedSweep":
      when NativeSockets:
        connected:
          let loop = getEventLoop()
          privateAccess(typeof(loop[]))
          let read = rx.AsyncStream.read(3)
          runCps(tx.AsyncStream.write("abc"))
          let batch = loop.ioBatch
          let storage = cast[pointer](loop.readyEvents)
          fault(waitCall, osInvalidSocket, EINTR, 3)
          for attempt in 1 .. 3:
            discard loop.poll()
            doAssert loop.ioBatch == batch and not read.finished
            doAssert loop.pendingEvents == 0 and not loop.inDispatch
          doAssert hits(waitCall.cint) == 3
          discard loop.poll()
          doAssert loop.ioBatch == batch + 1 and cast[pointer](loop.readyEvents) == storage
          until read.finished
          doAssert read.read() == "abc"
          discard loop.poll()
          doAssert loop.pendingEvents == 0 and not loop.inDispatch

    test "waitInterrupted":
      connected:
        let read = rx.AsyncStream.read(3)
        runCps(tx.AsyncStream.write("abc"))
        fault(waitCall, osInvalidSocket, EINTR)
        discard getEventLoop().poll()
        doAssert not read.finished and hits(waitCall.cint) == 1
        until read.finished
        doAssert read.read() == "abc"
else:
  echo "SKIP: syscall interposition requires Linux and a GNU-compatible linker"

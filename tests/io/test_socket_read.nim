## Native socket readers preserve pending operations through replacement,
## close, cancellation and nested polling.
when defined(linux):
  import std/[monotimes, nativesockets, times]
  import cps/[runtime, eventloop, transform]
  import cps/io/[tcp, streams, buffered]
  import cps/private/socket_stream

  type Pair = tuple[rx, tx: TcpStream]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 5)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        discard getEventLoop().poll()

  proc openPair(): Pair =
    let listener = tcpListen("127.0.0.1", 0, noDelay = true)
    defer: listener.close()
    let accepted = listener.accept()
    let tx = runCps(tcpConnectIp("127.0.0.1", listener.localPort))
    (runCps(accepted), tx)

  proc close(p: Pair) =
    p.rx.closeImmediately()
    p.tx.closeImmediately()

  proc sendNow(tx: TcpStream, data: string) =
    # Only the sending peer writes here. No reactor turn can deliver
    # a notification between sending the bytes and closing or cancelling.
    let sent = nativesockets.send(tx.fd, unsafeAddr data[0], data.len.cint, 0'i32)
    doAssert sent == data.len

  proc ordinary(rx, tx: TcpStream) =
    var ch: char
    doAssert rx.readIntoProc(rx, addr ch, 1) == -1
    let first = rx.waitReadable(1000)
    doAssert not first.finished
    doAssert rx.readIntoProc(rx, addr ch, 1) == -2
    doAssert rx.readIntoError.msg == "Read already pending"
    rx.readIntoError = nil
    first.cancel()
    doAssert first.isCancelled
    let reading = rx.AsyncStream.read(1)
    doAssert not reading.finished
    tx.sendNow("A")
    until reading.finished
    doAssert reading.read() == "A"

    let cancelled = rx.AsyncStream.read(1)
    cancelled.cancel()
    doAssert cancelled.isCancelled
    let notice = rx.waitReadable(1000)
    tx.sendNow("BCDE")
    until notice.finished
    doAssert not notice.hasError
    # A queued readiness notification cannot consume any input. The old
    # cancellation callback must leave the new one-shot reservation alone.
    let obsolete = rx.waitReadable(1000)
    doAssert not obsolete.finished
    obsolete.cancel()
    let replacement = rx.waitReadable(1000)
    until replacement.finished
    doAssert not replacement.hasError and obsolete.isCancelled
    let reader = newBufferedReader(rx.AsyncStream, 2)
    let exact = reader.readExact(4)
    until exact.finished
    doAssert exact.read() == "BCDE"

    let started = getMonoTime()
    let deadline = rx.waitReadable(2)
    until deadline.finished
    doAssert deadline.getError() of streams.TimeoutError
    doAssert getMonoTime() >= started + initDuration(milliseconds = 2)
    doAssert rx.readIntoProc(rx, addr ch, 1) == -1

  proc checked(drive: SignalReadDriver): ScopedReadDriver =
    template step(input, interrupted: untyped): bool =
      block:
        doAssert not interrupted()
        let again = drive(input)
        doAssert interrupted() == input.stopped
        again
    socket_stream.scopedReadDriver(step)

  proc waitInput(rx: TcpStream, ms: int, step: SignalReadDriver): CpsVoidFuture {.cps.} =
    await socket_stream.socketReadableScoped(rx, ms, checked(step))

  proc pollByte(rx: TcpStream): char =
    var ch: char
    doAssert rx.readIntoProc(rx, addr ch, 1) == 1
    ch

  proc frames(rx, tx: TcpStream) =
    let loop = getEventLoop()
    var seen = ""
    var running = false
    proc collect(signal: FrameSignal): bool =
      doAssert not signal.stopped and not running
      running = true
      seen.add rx.pollByte()
      if seen.len == 1:
        discard loop.poll()
        doAssert seen.len == 1
      running = false
      seen.len < 6

    discard loop.hasWork()
    let expired = waitInput(rx, 2, collect)
    until expired.finished
    doAssert expired.getError() of streams.TimeoutError and seen.len == 0

    discard loop.hasWork()
    let abandoned = waitInput(rx, 1000, collect)
    until loop.pendingTimerCount() > 0 or abandoned.finished
    doAssert not abandoned.finished
    abandoned.cancel()
    doAssert abandoned.isCancelled
    let surviving = waitInput(rx, 1000, collect)
    tx.sendNow("abcdef")
    until surviving.finished
    doAssert not surviving.hasError and seen == "abcdef"

    # A nested read owns the next byte. A true return from the old driver
    # cannot steal its notification or renew the previous deadline.
    var nested: CpsFuture[string]
    proc redirect(signal: FrameSignal): bool =
      doAssert not signal.stopped and rx.pollByte() == 'g'
      nested = rx.AsyncStream.read(1)
      true
    let prior = waitInput(rx, 1000, redirect)
    tx.sendNow("g")
    until prior.finished
    doAssert not prior.hasError and nested != nil and not nested.finished
    tx.sendNow("h")
    until nested.finished
    doAssert nested.read() == "h"
    seen = ""
    let again = waitInput(rx, 1000, collect)
    tx.sendNow("ijklmn")
    until again.finished
    doAssert not again.hasError and seen == "ijklmn"

  proc exercise() =
    let p = openPair()
    defer: p.close()
    ordinary(p.rx, p.tx)
    when not defined(cpsSharedFuturesOnly):
      frames(p.rx, p.tx)
    p.tx.sendNow("tail")
    p.tx.closeImmediately()
    let reader = newBufferedReader(p.rx.AsyncStream, 1)
    let rest = reader.readExact(4)
    until rest.finished
    doAssert rest.read() == "tail"
    let eof = p.rx.AsyncStream.read(1)
    until eof.finished
    doAssert eof.read().len == 0

  proc closePending(parked: bool) =
    let p = openPair()
    defer: p.close()
    var calls: int
    proc never(signal: FrameSignal): bool =
      inc calls
      false
    let loop = getEventLoop()
    discard loop.hasWork()
    let waiting = if parked: waitInput(p.rx, 1000, never) else: p.rx.waitReadable(1000)
    until loop.pendingTimerCount() > 0 or waiting.finished
    doAssert not waiting.finished
    p.tx.sendNow("retired")
    p.rx.closeImmediately()
    until waiting.finished
    doAssert waiting.getError() of ConnectionClosedError and calls == 0

  let rt = newCurrentThreadRuntime()
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  let loop = getEventLoop()
  exercise()
  for i in 0 ..< 6:
    closePending(i mod 2 == 1)
  until not loop.hasWork()
  echo "PASS native socket reads"

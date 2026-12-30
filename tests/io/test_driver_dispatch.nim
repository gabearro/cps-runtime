## Observe a dispatcher installed inside a synchronous read step.
import cps/[runtime, eventloop, transform]
import cps/io/[tcp, streams]
from std/os import sleep
import std/[monotimes, times]

when not defined(cpsSharedFuturesOnly):
  block testDispatchDuringDriver:
    proc checkDispatchDuringDriver() =
      let listener = tcpListen("127.0.0.1", 0)
      let accepting = listener.accept()
      let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
      let peer = runCps(accepting)
      let loop = getEventLoop()
      let rt = loop.ownerRuntime
      let previous = rt.callbackDispatcher
      var deferred: seq[proc() {.closure.}]
      var calls = 0
      proc enqueue(cb: sink proc() {.closure.}) {.gcsafe.} =
        {.cast(gcsafe).}: deferred.add move(cb)
      proc drive(signal: FrameSignal): bool =
        inc calls
        var b: char
        doAssert peer.readIntoProc(peer, addr b, 1) == 1 and b == 'x'
        rt.callbackDispatcher = enqueue
        return true
      proc receive(s: TcpStream, input: SignalReadDriver): CpsVoidFuture {.cps.} =
        await s.driveReadableSignal(5000, input)
      try:
        runCps(client.AsyncStream.write("x"))
        let task = receive(peer, drive)
        let deadline = getMonoTime() + initDuration(milliseconds = 500)
        while calls == 0 and getMonoTime() < deadline:
          if not loop.poll(): sleep(1)
        # The driver consumed the only byte. If the driver was parked
        # again, completion would need another write or the long timeout.
        rt.callbackDispatcher = previous
        let jobs = move(deferred)
        for job in jobs: job()
        discard loop.poll()
        doAssert calls == 1 and task.finished
        task.read()
        doAssert loop.pendingTimerCount() == 0
      finally:
        rt.callbackDispatcher = previous
        peer.closeImmediately()
        client.closeImmediately()
        listener.close()
    let owner = newCurrentThreadRuntime()
    setMainRuntime(owner)
    setCurrentRuntime(owner)
    for local in [false, true]:
      setLocalFutureDefault(local)
      checkDispatchDuringDriver()
    echo "PASS: installing a dispatcher during a read step"

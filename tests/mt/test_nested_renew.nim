## On a worker, a recursive poll that receives an unrelated event must not
## leak its final timed rearm into the outer callback budget. Check order.
import std/monotimes
import cps/mt
when defined(posix):
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  from std/nativesockets import setBlocking, SocketHandle

  type Kind = enum timer, ready, post

  proc check(kind: Kind) =
    let loop = getEventLoop()
    var pairs: array[3, array[2, cint]]
    for pair in pairs.mitems:
      doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
      setBlocking(SocketHandle(pair[0]), false)
    defer:
      for pair in pairs:
        loop.unregister(SocketHandle(pair[0]))
        for fd in pair: discard posix.close(fd)

    proc send(i: int) =
      var mark = 'a'
      doAssert posix.write(pairs[i][1], addr mark, 1) == 1
    proc take(i: int) =
      var ch: char
      doAssert posix.read(pairs[i][0], addr ch, 1) == 1 and ch == 'a'

    var calls, pulses, seen: int
    let probe = SocketHandle(pairs[2][0])
    let distant = loop.registerTimer(60_000, proc() = doAssert false)
    defer: distant.cancel()
    loop.armReadWatch(probe, proc() =
      loop.disarmReadWatch(probe)
      take(2)
      inc pulses
      proc unexpected() = doAssert false, "spurious second pulse"
      loop.rearmReadWatch(probe, unexpected, getMonoTime()))

    proc install(i: int) =
      loop.registerRead(int(pairs[i][0]), proc() =
        take(i)
        loop.unregister(SocketHandle(pairs[i][0]))
        inc calls
        if calls == 1:
          # Preserve the second registration and its initial kernel event.
          # Keep its fd empty only for the duration of the nested poll.
          let other = 1 - i
          take(other)
          send(2)
          for attempt in 0 ..< 16:
            if pulses == 1: break
            discard loop.poll()
          doAssert pulses == 1 and calls == 1
          send(other)
          case kind
          of timer: loop.registerTimer(0, proc() = seen = calls)
          of ready: loop.scheduleCallback(proc() = seen = calls)
          of post:
            loop.postToEventLoop(proc() {.gcsafe.} =
              {.cast(gcsafe).}: seen = calls))
    for i in 0..1:
      install(i)
      send(i)
    for attempt in 0 ..< 64:
      if calls == 2 and seen > 0: break
      discard loop.poll()
    doAssert calls == 2 and pulses == 1
    doAssert seen == 1, $kind & " ran after " & $seen & " socket callbacks"

  proc setup(worker: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      doAssert worker == currentWorkerId
      for kind in Kind:
        for iteration in 0 ..< 8:
          discard getEventLoop().poll()
          check(kind)

  let rt = newMultiThreadRuntime(numWorkers = 1)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup, numShards = 1)
  shutdownMtRuntime(rt)

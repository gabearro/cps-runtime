import cps/eventloop

when defined(posix):
  from std/posix import pipe, write, read, close
  from std/importutils import privateAccess

  proc savedCount(loop: EventLoop): int =
    privateAccess(typeof(loop[]))
    loop.pendingEvents

  proc storage(loop: EventLoop): pointer =
    privateAccess(typeof(loop[]))
    cast[pointer](loop.readyEvents)

  proc workerStorage() =
    let previous = isSchedulerWorker
    isSchedulerWorker = true
    defer: isSchedulerWorker = previous
    let loop = newEventLoop()
    doAssert loop.savedCount == 0 and loop.storage != nil
    loop.enableCrossThreadWake()
    defer: loop.disableCrossThreadWake()
    let owner = loop.storage
    discard loop.poll()
    doAssert loop.storage == owner

  workerStorage()

  proc exerciseBatch(width: int, nested, replace: bool, dry = false, fail = false) =
    let loop = newEventLoop()
    loop.enableCrossThreadWake()
    let oldWorker = isSchedulerWorker
    isSchedulerWorker = true
    defer:
      isSchedulerWorker = oldWorker
      loop.disableCrossThreadWake()
    var fds = newSeq[array[2, cint]](width)
    for p in fds.mitems: doAssert pipe(p) == 0
    defer:
      for p in fds:
        discard close(p[0])
        discard close(p[1])

    var seen = newSeq[bool](width)
    var calls, posts, innerCalls, expected, generation: int
    var started, replaced: bool
    var dryThrough, restored, nestedCount: int
    var nestedBuffer: pointer
    var failedFd = -1
    let recordPost = proc() = inc posts
    proc listen(index, ticket: int) =
      let fd = fds[index][0]
      loop.registerRead(fd.int, proc() =
        doAssert ticket == expected and not seen[index] and not replaced
        seen[index] = true
        var token: char
        if calls < 2 or calls >= dryThrough:
          doAssert read(fd, addr token, 1) == 1
        loop.unregister(fd.int)
        inc calls
        if calls == 2:
          if replace:
            inc expected
            for i in 0 ..< width:
              if not seen[i]:
                var x: char
                doAssert read(fds[i][0], addr x, 1) == 1
                loop.unregister(fds[i][0].int)
                listen(i, expected)
            replaced = true
            if fail:
              # A failure belongs to this registration. A replacement for
              # the same descriptor must survive and wait for fresh data.
              failedFd = index
              loop.registerRead(fd.int, proc() =
                var x: char
                doAssert not replaced and calls == width
                doAssert read(fd, addr x, 1) == 1
                inc restored
                loop.unregister(fd.int))
          if dryThrough > 0:
            # Drain even the pipes outside the returned batch.
            # An intervening empty poll must leave its buffer intact.
            for i in 0 ..< width:
              if not seen[i]:
                var x: char
                doAssert read(fds[i][0], addr x, 1) == 1
          if nested:
            started = true
            let count = calls
            discard loop.poll()
            innerCalls = calls - count
            nestedCount = loop.savedCount
            nestedBuffer = loop.storage
          if fail:
            doAssert replace
            loop.scheduleCallback(recordPost)
            raise newException(ValueError, "retired read callback")
        loop.scheduleCallback(recordPost))
    proc pulse(i: int) =
      var token = 'x'
      doAssert write(fds[i][1], addr token, 1) == 1
    for phase in 0 .. 2:
      for v in seen.mitems: v = false
      calls = 0
      posts = 0
      started = false
      replaced = false
      innerCalls = 0
      dryThrough = 0
      restored = 0
      failedFd = -1
      nestedBuffer = nil
      nestedCount = 0
      inc generation
      expected = generation * 2
      for i in 0 ..< width:
        listen(i, expected)
        pulse(i)
      var ticks = 0
      while (calls < width or posts < width) and ticks < width * 4 + 8:
        let available = loop.savedCount
        let oldStorage = loop.storage
        discard loop.poll()
        if nestedCount > 0:
          # All active invocations share one owner and consume from its head.
          doAssert loop.storage == nestedBuffer and loop.savedCount == nestedCount
          doAssert nestedBuffer == oldStorage
          nestedCount = 0
        if not nested and not replace and available > 0:
          # Each callback yields after one event. Later turns must
          # consume the buffer in place without replacing its owner.
          doAssert oldStorage != nil and loop.storage == oldStorage
          doAssert loop.savedCount == available - 1
        inc ticks
        if ticks == 1:
          doAssert calls == 1 and posts == 1
          # Only events already returned can survive an empty nested poll.
          # A short first fetch may have no suffix after callback two.
          if dry and loop.savedCount > 1:
            dryThrough = calls + loop.savedCount
            doAssert dryThrough <= width
        if ticks == dryThrough:
          # Each callback posts work and yields. The saved events must all
          # arrive before sending new bytes to the other descriptors.
          doAssert calls == dryThrough and posts == dryThrough
          discard loop.poll()
          doAssert calls == dryThrough and posts == dryThrough
          for i in 0 ..< width:
            if not seen[i]: pulse(i)
        if replaced:
          # Replacing a registration must invalidate an old ready event,
          # including when a nested turn can see the suspended batch.
          for i in 0 .. 2:
            discard loop.poll()
            doAssert calls == 2
          for i in 0 ..< width:
            if not seen[i]: pulse(i)
          replaced = false
      doAssert calls == width and posts == width
      if fail:
        doAssert restored == 0 and failedFd >= 0
        doAssert loop.userIoHandleCount == 1
        pulse(failedFd)
        discard loop.poll()
        doAssert restored == 1
      doAssert loop.userIoHandleCount == 0
      if nested:
        doAssert started
        if not replace: doAssert innerCalls == ord(dryThrough == 0)
      if not nested and not replace: doAssert ticks == width
      for i in 0 .. 1: discard loop.poll()
      doAssert loop.getStats.callbackErrors == int64(ord(fail) * (phase + 1))
      doAssert calls == width and posts == width
  for width in [1, 2, 4, 8, 16, 32, 63]:
    exerciseBatch(width, false, false)
  for nested in [false, true]:
    exerciseBatch(17, nested, true, fail = true)
    for replace in [false, true]:
      exerciseBatch(17, nested, replace)
  when defined(linux) or defined(macosx):
    # Cross the small, standard and double-fetch worker limits.
    for width in [17, 33, 65, 97]: exerciseBatch(width, true, false, true)
  echo "PASS: preempted I/O batches, recursive polling and registration replacement"

import cps/eventloop

when defined(posix):
  from std/posix import pipe, write, read, close

  proc exerciseBatch(width: int, nested, replace: bool, dry = false) =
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
    let recordPost = proc() = inc posts
    proc listen(index, ticket: int) =
      let fd = fds[index][0]
      loop.registerRead(fd.int, proc() =
        doAssert ticket == expected and not seen[index] and not replaced
        seen[index] = true
        var token: char
        if not dry or calls < 2:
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
          if dry:
            # The outer poll has already returned these ready descriptors.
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
      inc generation
      expected = generation * 2
      for i in 0 ..< width:
        listen(i, expected)
        pulse(i)
      var ticks = 0
      while (calls < width or posts < width) and ticks < width * 4 + 8:
        discard loop.poll()
        inc ticks
        if ticks == 1:
          doAssert calls == 1 and posts == 1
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
      doAssert loop.userIoHandleCount == 0
      if nested:
        doAssert started
        if not replace: doAssert innerCalls == ord(not dry)
      if not nested and not replace: doAssert ticks == width
      for i in 0 .. 1: discard loop.poll()
      doAssert loop.getStats.callbackErrors == 0
      doAssert calls == width and posts == width
  for width in [1, 2, 4, 8, 16, 32, 63]:
    exerciseBatch(width, false, false)
  for nested in [false, true]:
    for replace in [false, true]:
      exerciseBatch(17, nested, replace)
  when defined(linux) or defined(macosx): exerciseBatch(17, true, false, true)
  echo "PASS: preempted I/O batches, recursive polling and registration replacement"

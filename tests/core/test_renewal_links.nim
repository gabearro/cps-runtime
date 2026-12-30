## Compare the native renewal list with an independent sequence model.
## No callback, timer, thread scheduling or native event order is assumed.
when (defined(linux) and not defined(android)) or defined(macosx):
  import cps/private/socket_selector {.all.}
  from std/importutils import privateAccess
  from std/nativesockets import SocketHandle, setBlocking
  from std/selectors import Event
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close

  type
    Phase = enum active, held, absent
    Watch = object
      pair: array[2, cint]
      phase: Phase
      ready, served: bool
      reservation: ReplacementGrant

  const Count = 137
  proc exercise() =
    let s = newSocketSelector[int]()
    var state: array[Count, Watch]
    var order: seq[int]
    var token = 'x'
    template fd(i: int): SocketHandle = SocketHandle(state[i].pair[0])
    for i in 0 ..< Count:
      doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, state[i].pair) == 0
      setBlocking(fd(i), false)
      s.registerHandle(fd(i), {Event.Read}, i)
    defer:
      s.close()
      for w in state:
        for f in w.pair: discard close(f)

    proc drop(i: int) =
      let at = order.find(i)
      if at >= 0: order.delete(at)
    proc renew(i: int) =
      if not state[i].served and i notin order: order.add(i)
      state[i].served = false
    proc claim(i: int) =
      s.claimGrant(fd(i).int)
      drop(i)
      state[i].served = true
    proc reserve(i: int) =
      state[i].reservation = s.unregisterForReplacement(fd(i))
      state[i].phase = if state[i].served: absent else: held
      state[i].served = false
    proc install(i: int, matching: bool) =
      let keep = matching and state[i].phase == held
      if keep: renew(i)
      else: drop(i)
      s.registerHandle(fd(i), {Event.Read}, i,
        if keep: state[i].reservation else: default(ReplacementGrant))
      state[i].phase = active
    proc toggle(i: int) =
      if state[i].ready: doAssert read(state[i].pair[0], addr token, 1) == 1
      else: doAssert write(state[i].pair[1], addr token, 1) == 1
      state[i].ready = not state[i].ready
    proc validate() =
      privateAccess(typeof(s[]))
      privateAccess(Interest[int])
      var id = s.first
      var previous: uint32
      var seen: array[Count, bool]
      for i in order:
        doAssert not seen[i] and state[i].phase != absent
        seen[i] = true
        doAssert id == uint32(int(fd(i))) + 1
        let p = addr slot(s, fd(i))
        doAssert p.earlier == previous and p.grant == queued
        previous = id
        id = p.later
      doAssert id == 0 and s.last == previous
      var live = 0
      for i in 0 ..< Count:
        let p = addr slot(s, fd(i))
        doAssert p.replacing == (state[i].phase == held)
        doAssert (p.generation != 0) == (state[i].phase != absent)
        doAssert s.contains(fd(i)) == (state[i].phase == active)
        if state[i].phase == active:
          inc live
          doAssert p.data == i
        if not seen[i]:
          doAssert p.grant == (if state[i].served: delivered else: unserved)
          doAssert p.earlier == 0 and p.later == 0
      doAssert live == s.count

    proc probe(room: int, consume: bool) =
      var events: array[64, SocketEvent]
      var expected: seq[int]
      var keep: seq[int]
      var remaining = 64
      for i in order:
        if remaining <= 0 or state[i].phase == held:
          keep.add(i)
        elif state[i].ready:
          keep.add(i)
          if expected.len < room: expected.add(i)
          else: remaining = 0
        dec remaining
      order = move(keep)
      let n = s.recheck(events.toOpenArray(0, room - 1))
      doAssert n == expected.len
      for j,i in expected:
        let p = s.registration(events[j])
        doAssert p != nil and p[] == i
        if consume: claim(i)
      validate()

    # Cross the probe boundary with every entry in the prefix held.
    for i in 0 ..< Count:
      s.noteRearm(fd(i))
      renew(i)
      if i < 65: reserve(i)
      toggle(i)
    probe(3, false)
    install(63, true)
    probe(1, true)
    for i in countdown(64, 0):
      if state[i].phase == held: install(i, true)
    validate()
    probe(32, true)

    # Repeated claims, renewals, dry probes, failed transfers and number reuse.
    var rng = 0xa2e174u32
    proc choose(n: int): int =
      rng = rng xor (rng shl 13)
      rng = rng xor (rng shr 17)
      rng = rng xor (rng shl 5)
      int(rng mod uint32(n))
    for step in 0 ..< 8192:
      let i = choose(Count)
      let action = choose(12)
      case state[i].phase
      of held:
        if action < 3:
          s.discardReplacement(fd(i))
          state[i].phase = absent
          drop(i)
        else: install(i, action >= 5)
      of absent:
        install(i, false)
      of active:
        case action
        of 0, 1: reserve(i)
        of 2:
          s.unregister(fd(i))
          state[i].phase = absent
          state[i].served = false
          drop(i)
        of 3: claim(i)
        of 4, 5: toggle(i)
        of 6, 7: probe(1 + choose(32), action == 7)
        of 8:
          s.refreshHandle(fd(i))
          renew(i)
        else:
          s.noteRearm(fd(i))
          renew(i)
      validate()
    echo "PASS: 8192 renewal transitions, 137 sockets, held head, dry probes and reuse"

  exercise()
else:
  echo "SKIP: native socket selector required"

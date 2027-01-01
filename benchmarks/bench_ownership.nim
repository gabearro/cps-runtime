## Count user payload copies and Nim allocations in public delivery paths.
##   nim c -r --mm:arc -d:release -d:nimAllocStats benchmarks/bench_ownership.nim
## Run in a single process per build. Compare the second pass at each mode.
## A retained input and a repeatable read are intentional copy controls.
import cps

when not defined(nimAllocStats):
  {.error: "Compile with -d:nimAllocStats".}

type Payload = object
  bytes: seq[byte]

var copies: int

proc `=copy`(dest: var Payload, source: Payload) =
  inc copies
  dest.bytes = source.bytes

proc payload(i: int): Payload =
  result.bytes = newSeq[byte](256)
  result.bytes[0] = byte(i and 255)

proc relay(input: sink Payload, ready: CpsVoidFuture): CpsFuture[Payload] {.cps.} =
  await ready
  return input

proc direct(input: Payload, ready: CpsVoidFuture): CpsPoll[int] {.cps.} =
  let delivered = await relay(input, ready)
  return int(delivered.bytes[0])

proc directOwned(i: int, ready: CpsVoidFuture): CpsPoll[int] {.cps.} =
  let delivered = await relay(payload(i), ready)
  return int(delivered.bytes[0])

proc run(n: int, local: bool) =
  setLocalFutureDefault(local)
  let channel = newAsyncChannel[Payload](1)
  let ready = completedVoidFuture()
  template measure(path: string, operation: untyped) =
    block:
      copies = 0
      let start = getAllocStats()
      for i {.inject.} in 0 ..< n:
        let expected {.inject.} = byte(i and 255)
        operation
      let allocations = getAllocStats() - start
      echo path, " local=", local, " n=", n, " copies=", copies, " ", allocations

  measure("complete"):
    let answer = newCpsFuture[Payload]()
    answer.complete(payload(i))
    doAssert answer.readBorrowed().bytes[0] == expected
  measure("owned"):
    let answer = newCpsFuture[Payload]()
    answer.completeOwned(payload(i))
    doAssert answer.readBorrowed().bytes[0] == expected
  measure("completed"):
    let answer = completedFuture(payload(i))
    doAssert answer.readBorrowed().bytes[0] == expected
  measure("completed-local"):
    let answer = completedLocalFuture(payload(i))
    doAssert answer.readBorrowed().bytes[0] == expected
  measure("retained"):
    var input = payload(i)
    let answer = completedFuture(input)
    input.bytes[0] = expected xor 1
    doAssert answer.readBorrowed().bytes[0] == expected
  measure("repeatable"):
    let answer = completedFutureOwned(payload(i))
    var output = answer.read()
    output.bytes[0] = expected xor 1
    doAssert answer.readBorrowed().bytes[0] == expected
  measure("channel"):
    doAssert channel.trySend(payload(i))
    let delivered = channel.recv()
    doAssert delivered.readBorrowed().bytes[0] == expected
  measure("direct-await"):
    let outcome = direct(payload(i), ready)
    doAssert outcome.future == nil and outcome.value == int(expected)
  measure("direct-owned"):
    let outcome = directOwned(i, ready)
    doAssert outcome.future == nil and outcome.value == int(expected)
  measure("all-tasks"):
    let a = spawn(completedFutureOwned(payload(i)))
    let b = spawn(completedFutureOwned(payload(i)))
    let combined = allTasks([a, b])
    doAssert combined.readBorrowed()[1].bytes[0] == expected
  channel.close()

for local in [false, true]:
  run(32, local)
  run(4096, local)

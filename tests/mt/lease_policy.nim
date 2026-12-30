## Compile the same regression with the eager policy (default) or
## -d:TestProgressBatch=1 through the runtime's existing batch limit.
import cps/io/tcp

const TestProgressBatch {.intdefine.} = 0

when declared(newLeaseTcpGroup):
  static: doAssert TestProgressBatch in 0 .. MaxIdleTcpBatch

  proc testLeaseGroup*(workers, slotsPerWorker: int): LeaseTcpGroup =
    when TestProgressBatch > 0:
      newProgressTcpGroup(workers, slotsPerWorker)
    else:
      newLeaseTcpGroup(workers, slotsPerWorker)

  func testLeaseBudget*(normal: int): int =
    if TestProgressBatch > 0: TestProgressBatch else: normal

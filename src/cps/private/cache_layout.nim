## Alignment used to separate independently written queue cursors.
## Choose it once for the target. Ordering and progress do not depend on
## the actual line size. Raw worker storage uses the type's alignment.
const CpsCacheLineBytes* {.intdefine.} = 64

static:
  doAssert CpsCacheLineBytes >= 32 and
    (CpsCacheLineBytes and (CpsCacheLineBytes - 1)) == 0,
    "CpsCacheLineBytes must be a power of two of at least 32"

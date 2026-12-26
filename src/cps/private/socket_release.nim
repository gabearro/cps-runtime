## Final descriptor release, after the selector and pending I/O are retired.
import std/nativesockets
import ../eventloop

when defined(macosx) and compileOption("threads") and
    (compileOption("gc", "atomicArc") or compileOption("gc", "arc") or compileOption("gc", "orc")):
  from ../mt/mtruntime import tryDeferSocketRelease

proc releaseSocketFd*(loop: EventLoop, fd: SocketHandle, deferRelease: bool) {.inline.} =
  ## Close synchronously unless a macOS reactor accepts the final release.
  ## The runtime takes ownership of the descriptor only on success.
  when declared(tryDeferSocketRelease):
    if deferRelease:
      try:
        if loop.tryDeferSocketRelease(cint(fd)): return
      except CatchableError:
        discard
  fd.close()

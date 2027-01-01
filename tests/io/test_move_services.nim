## Ownership at file, subprocess, resolver and proxy completion boundaries.
## No external DNS, server or proxy is required.

import std/[os, strutils, tempfiles]
import cps/[runtime, eventloop]
import cps/io/[files, streams, proxy, dns, timeouts]
when defined(posix):
  import cps/io/process

proc checkFiles() =
  let (file, path) = createTempFile("cps-owned-", ".txt")
  file.close()
  defer: removeFile(path)
  let expected = repeat("line\n", 15000)
  var source = expected
  let writing = asyncWriteFile(path, source)
  source[0] = 'X'
  runCps(writing)
  writing.read()

  # Growth and truncation between opening the file and its first read.
  let growing = asyncReadFile(path)
  let extra = open(path, fmAppend)
  extra.write("tail")
  extra.close()
  var copy = runCps(growing)
  doAssert copy == expected & "tail"
  copy[0] = 'Y'
  doAssert growing.readBorrowed() == expected & "tail"

  let shrinking = asyncReadFile(path)
  writeFile(path, "tiny")
  doAssert runCps(shrinking) == "tiny"
  doAssert shrinking.readBorrowed().capacity < 1024

  let stream = newFileStream(path).AsyncStream
  defer: stream.close()
  let full = stream.read(2)
  doAssert runCps(full) == "ti"
  let short = stream.read(65536)
  doAssert runCps(short) == "ny"
  doAssert short.readBorrowed().capacity < 1024
  doAssert runCps(stream.read(65536)) == ""
  doAssert full.readBorrowed() == "ti"

proc checkProxy(cancel: bool) =
  let reply = newCpsFuture[string]()
  var closes = 0
  let transport = AsyncStream()
  transport.readProc = proc(s: AsyncStream, size: int): CpsFuture[string] = reply
  transport.writeProc = proc(s: AsyncStream, data: string): CpsVoidFuture =
    doAssert data.startsWith("CONNECT target.test:443 HTTP/1.1\r\n")
    completedVoidFuture()
  transport.closeProc = proc(s: AsyncStream) = inc closes
  var host = "target."
  host.add("test")
  let pending = proxyTunnel(transport, httpProxy("proxy.test", 8080), host, 443)
  doAssert not pending.finished
  host[0] = 'X'
  if cancel: pending.cancel()
  var wire = "HTTP/1.1 200 OK\r\nX-Reply: yes\r\n\r\n" & host
  reply.completeOwned(move(wire))
  if cancel:
    doAssert pending.isCancelled
  else:
    let tunnel = runCps(pending)
    doAssert tunnel.targetHost == "target.test"
    doAssert runCps(tunnel.AsyncStream.read(host.len)) == host
    doAssert reply.readBorrowed().endsWith(host)
    tunnel.AsyncStream.close()
  doAssert closes == 1

proc checkResolver() =
  var host = "127.0.0."
  host.add("42")
  let answer = asyncResolve(host)
  host[^1] = '3'
  let wrapped = withTimeout(answer, 1000)
  var copy = wrapped.read()
  copy[0][0] = 'X'
  doAssert answer.readBorrowed() == @["127.0.0.42"]
  doAssert wrapped.readBorrowed() == answer.readBorrowed()

when defined(posix):
  proc checkProcess() =
    let expected = repeat("this is a line\n", 9000)
    var input = expected
    let child = exec("/bin/sh", @["-c", "cat; echo detail >&2; exit 7"], input = input)
    input[0] = 'X'
    var copy = runCps(child)
    doAssert copy.exitCode == 7 and copy.stdout == expected and copy.stderr == "detail\n"
    copy.stdout[0] = 'Y'
    copy.stderr.setLen(0)
    doAssert child.readBorrowed().stdout == expected
    doAssert child.readBorrowed().stderr == "detail\n"

checkFiles()
checkProxy(false)
checkProxy(true)
checkResolver()
when defined(posix): checkProcess()
echo "PASS: I/O service ownership across callbacks and retained results"

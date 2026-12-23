## No public DNS, interface changes or privileged ports.
include cps/io/dns
import cps/io/timeouts

proc exercise(): CpsVoidFuture {.cps.} =
  let server = newUdpSocket()
  server.bindAddr("127.0.0.1", 0)
  let ns = Nameserver(address: "127.0.0.1", family: AF_INET, port: server.localPort)
  var sockets: seq[UdpSocket]
  let factory: DnsSocketFactory = proc(family: Domain): UdpSocket =
    doAssert family == AF_INET
    result = newUdpSocket(family)
    result.bindAddr("127.0.0.1", 0)
    sockets.add(result)
  let request = queryScoped("fixture.example.test", TypeA, ns, 1000, factory)
  let query = await server.recvFrom()
  doAssert query.address == "127.0.0.1" and query.port == sockets[0].localPort()
  var response = query.data
  response[2] = '\x81'
  response[3] = '\x80'
  response[7] = '\x01'
  response.add("\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x1e\x00\x04\x7f\x00\x00\x01")
  await server.sendToAddr(response, query.address, query.port)
  let answer = await request
  doAssert answer.answers.len == 1 and parseIpv4(answer.answers[0].rdata) == "127.0.0.1"
  let abandoned = queryScoped("cancel.example.test", TypeA, ns, 1000, factory)
  discard await server.recvFrom()
  abandoned.cancel()
  let silent = queryScoped("timeout.example.test", TypeA, ns, 20, factory)
  await waitAll([silent])
  doAssert silent.hasError and silent.getError() of TimeoutError
  await cpsSleep(10)
  doAssert sockets.len == 3
  for sock in sockets: doAssert sock.closed
  server.close()

let checked = withTimeout(exercise(), 3000)
runCps(checked)
checked.read()
echo "PASS: scoped DNS uses and closes the supplied socket on reply, cancellation and timeout"

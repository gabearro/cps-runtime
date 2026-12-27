## Read macOS's active IP routers without spawning route/scutil or
## assuming a subnet size. A point-to-point connection may have no router.

{.passL: "-framework SystemConfiguration -framework CoreFoundation".}
{.emit: """
#include <SystemConfiguration/SystemConfiguration.h>
#include <net/if.h>
static int cps_copy_ipv4_router(char *buffer, int length) {
  CFPropertyListRef state = SCDynamicStoreCopyValue(NULL, CFSTR("State:/Network/Global/IPv4"));
  if (!state) return 0;
  int ok = 0;
  if (CFGetTypeID(state) == CFDictionaryGetTypeID()) {
    CFStringRef router = (CFStringRef)CFDictionaryGetValue(
        (CFDictionaryRef)state, kSCPropNetIPv4Router);
    if (router && CFGetTypeID(router) == CFStringGetTypeID()) {
      ok = CFStringGetCString(router, buffer, length, kCFStringEncodingASCII);
    }
  }
  CFRelease(state);
  return ok;
}
static unsigned int cps_copy_ipv6_router(char *buffer, int length) {
  CFPropertyListRef state = SCDynamicStoreCopyValue(NULL, CFSTR("State:/Network/Global/IPv6"));
  if (!state) return 0;
  unsigned int index = 0;
  if (CFGetTypeID(state) == CFDictionaryGetTypeID()) {
    CFStringRef router = (CFStringRef)CFDictionaryGetValue(
        (CFDictionaryRef)state, kSCPropNetIPv6Router);
    CFStringRef device = (CFStringRef)CFDictionaryGetValue(
        (CFDictionaryRef)state, kSCDynamicStorePropNetPrimaryInterface);
    char name[IF_NAMESIZE];
    if (router && device && CFGetTypeID(router) == CFStringGetTypeID() &&
        CFGetTypeID(device) == CFStringGetTypeID() &&
        CFStringGetCString(router, buffer, length, kCFStringEncodingASCII) &&
        CFStringGetCString(device, name, sizeof(name), kCFStringEncodingASCII)) {
      index = if_nametoindex(name);
    }
  }
  CFRelease(state);
  return index;
}
""".}

proc copyIpv4Router(buffer: cstring, length: cint): cint
    {.importc: "cps_copy_ipv4_router", nodecl.}

proc copyIpv6Router(buffer: cstring, length: cint): cuint
    {.importc: "cps_copy_ipv6_router", nodecl.}

proc darwinDefaultRouter6*(): tuple[address: string, interfaceIndex: cuint] =
  ## A link-local gateway is meaningful only on the selected interface.
  var address: array[64, char]
  let buf = cast[cstring](addr address[0])
  let idx = copyIpv6Router(buf, address.len.cint)
  if idx != 0:
    let value = $buf
    let zone = value.find('%')
    return ((if zone < 0: value else: value[0 ..< zone]), idx)

proc darwinDefaultRouter*(): string =
  ## Empty when the system has no primary IPv4 gateway.
  var address: array[16, char]
  let buf = cast[cstring](addr address[0])
  if copyIpv4Router(buf, address.len.cint) != 0:
    result = $buf

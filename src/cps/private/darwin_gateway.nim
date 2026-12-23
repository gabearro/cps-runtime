## Read macOS's active IPv4 router without spawning route/scutil or
## assuming a subnet size. A point-to-point connection may have no router.

{.passL: "-framework SystemConfiguration -framework CoreFoundation".}
{.emit: """
#include <SystemConfiguration/SystemConfiguration.h>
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
""".}

proc copyIpv4Router(buffer: cstring, length: cint): cint
    {.importc: "cps_copy_ipv4_router", nodecl.}

proc darwinDefaultRouter*(): string =
  ## Empty when the system has no primary IPv4 gateway.
  var address: array[16, char]
  let buf = cast[cstring](addr address[0])
  if copyIpv4Router(buf, address.len.cint) != 0:
    result = $buf

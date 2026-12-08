/* force-included when building LLVM for iOS: drop "unavailable on iOS" markers (fork, system, ...)
   so LLVM's process-spawning code compiles. It is never executed: odcc runs everything in-process. */
#include <Availability.h>
#undef __IOS_PROHIBITED
#define __IOS_PROHIBITED

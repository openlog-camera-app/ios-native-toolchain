// In-process Swift frontend entry for iOS (no exec). Calls swift::performFrontend.
#include "swift/FrontendTool/FrontendTool.h"
#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/SmallVector.h"
#include <cstdio>
extern "C" int odswift_main(int argc, const char **argv) {
  llvm::SmallVector<const char *, 64> args(argv + 1, argv + argc);
  return swift::performFrontend(args, argv[0], (void *)&odswift_main, nullptr);
}
#ifdef ODSWIFT_TEST_MAIN
int main(int argc, const char **argv) { return odswift_main(argc, argv); }
#endif
// ASTGen (swift-syntax) is not built; stub the one symbol Sema references.
extern "C" __attribute__((weak)) int swift_ASTGen_evaluatePoundIfCondition() { return -1; }

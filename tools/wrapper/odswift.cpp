// In-process Swift frontend entry for iOS (no exec). Calls swift::performFrontend.
#include "swift/FrontendTool/FrontendTool.h"
#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/SmallVector.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <unistd.h>
#include <fcntl.h>
extern "C" int odswift_main(int argc, const char **argv) {
  llvm::SmallVector<const char *, 64> args(argv + 1, argv + argc);
  return swift::performFrontend(args, argv[0], (void *)&odswift_main, nullptr);
}
// Same shape as odcc_cc: runs the frontend in-process, captures stderr/stdout into *log (malloc'd).
extern "C" int odswift_run(int argc, const char **argv, char **log) {
  std::string tdir = getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp";
  std::string tp = tdir + "/odswiftXXXXXX";
  std::vector<char> tmpl(tp.begin(), tp.end()); tmpl.push_back(0);
  int fd = mkstemp(tmpl.data());
  int se = dup(2), so = dup(1);
  if (fd >= 0) { fflush(stderr); fflush(stdout); dup2(fd, 2); dup2(fd, 1); }
  int rc = odswift_main(argc, argv);
  if (fd >= 0) { fflush(stderr); fflush(stdout); dup2(se, 2); dup2(so, 1); }
  close(se); close(so);
  std::string out;
  if (fd >= 0) {
    lseek(fd, 0, SEEK_SET); char buf[4096]; ssize_t n;
    while ((n = read(fd, buf, sizeof buf)) > 0) out.append(buf, n);
    close(fd); unlink(tmpl.data());
  }
  if (log) *log = strdup(out.c_str());
  return rc;
}
#ifdef ODSWIFT_TEST_MAIN
int main(int argc, const char **argv) { return odswift_main(argc, argv); }
#endif
// ASTGen (swift-syntax) is not built; stub the one symbol Sema references.
extern "C" __attribute__((weak)) int swift_ASTGen_evaluatePoundIfCondition() { return -1; }

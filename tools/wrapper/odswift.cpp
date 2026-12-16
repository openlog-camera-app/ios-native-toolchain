// In-process Swift frontend entry for iOS (no exec). Calls swift::performFrontend.
#include "swift/FrontendTool/FrontendTool.h"
#include "llvm/ADT/ArrayRef.h"
#include "llvm/ADT/SmallVector.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <mutex>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
// Which Swift release this framework was built from. The app shows it so a device test cannot be mistaken for a
// run on a different compiler. ODSWIFT_SWIFT_TAG is passed by the build that links the framework.
#ifndef ODSWIFT_SWIFT_TAG
#define ODSWIFT_SWIFT_TAG "unknown"
#endif
extern "C" const char *odswift_version(void) { return ODSWIFT_SWIFT_TAG; }

extern "C" int odswift_main(int argc, const char **argv) {
  llvm::SmallVector<const char *, 64> args(argv + 1, argv + argc);
  return swift::performFrontend(args, argv[0], (void *)&odswift_main, nullptr);
}
// The frontend recurses deeply on real code and the caller is a GCD worker with a small stack, so it runs
// on a thread with a stack of its own. One build at a time: the frontend is not reentrant, and the log
// capture below redirects process-global fds.
static std::mutex g_odswift_mutex;
namespace {
struct RunArgs {
  int argc;
  const char **argv;
  int rc;
};
void *run_body(void *p) {
  RunArgs *a = static_cast<RunArgs *>(p);
  a->rc = odswift_main(a->argc, a->argv);
  return nullptr;
}
} // namespace

// Same shape as odcc_cc: runs the frontend in-process, captures stderr/stdout into *log (malloc'd).
extern "C" int odswift_run(int argc, const char **argv, char **log) {
  std::lock_guard<std::mutex> guard(g_odswift_mutex);
  std::string tdir = getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp";
  std::string tp = tdir + "/odswiftXXXXXX";
  std::vector<char> tmpl(tp.begin(), tp.end()); tmpl.push_back(0);
  int fd = mkstemp(tmpl.data());
  if (fd < 0) {
    if (log) *log = strdup("odswift: could not create a log file in TMPDIR");
    return 1;
  }
  int se = dup(2), so = dup(1);
  fflush(stderr); fflush(stdout); dup2(fd, 2); dup2(fd, 1);
  RunArgs ra{argc, argv, 1};
  pthread_attr_t attr;
  pthread_t th;
  int rc;
  if (pthread_attr_init(&attr) == 0 && pthread_attr_setstacksize(&attr, 256u * 1024u * 1024u) == 0 &&
      pthread_create(&th, &attr, run_body, &ra) == 0) {
    pthread_join(th, nullptr);
    rc = ra.rc;
    pthread_attr_destroy(&attr);
  } else {
    // No thread means no stack of our own; run inline rather than fail the build.
    rc = odswift_main(argc, argv);
  }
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

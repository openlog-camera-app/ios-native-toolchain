// odcc: run clang -cc1 and lld (Mach-O) inside the host process. No fork/exec.
#include "odcc.h"

#include "clang/Basic/Diagnostic.h"
#include "clang/Basic/DiagnosticOptions.h"
#include "clang/CodeGen/ObjectFilePCHContainerOperations.h"
#include "clang/Driver/Compilation.h"
#include "clang/Driver/Driver.h"
#include "clang/Driver/Job.h"
#include "clang/Frontend/CompilerInstance.h"
#include "clang/Frontend/CompilerInvocation.h"
#include "clang/Frontend/TextDiagnosticPrinter.h"
#include "clang/FrontendTool/Utils.h"
#include "lld/Common/Driver.h"
#include "llvm/Support/CrashRecoveryContext.h"
#include "llvm/Support/ManagedStatic.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Support/raw_ostream.h"

#include <pthread.h>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

LLD_HAS_DRIVER(macho)

using namespace clang;

static std::once_flag g_init;
static void initTargets() {
  LLVMInitializeAArch64TargetInfo();
  LLVMInitializeAArch64Target();
  LLVMInitializeAArch64TargetMC();
  LLVMInitializeAArch64AsmPrinter();
  LLVMInitializeAArch64AsmParser();
}

static int runCC1(llvm::ArrayRef<const char *> cc1Args, llvm::raw_ostream &os) {
  auto Clang = std::make_unique<CompilerInstance>();
  auto PCHOps = Clang->getPCHContainerOperations();
  PCHOps->registerWriter(std::make_unique<ObjectFilePCHContainerWriter>());
  PCHOps->registerReader(std::make_unique<ObjectFilePCHContainerReader>());

  IntrusiveRefCntPtr<DiagnosticIDs> DiagID(new DiagnosticIDs());
  IntrusiveRefCntPtr<DiagnosticOptions> DiagOpts = new DiagnosticOptions();
  TextDiagnosticPrinter *Early = new TextDiagnosticPrinter(os, &*DiagOpts);
  DiagnosticsEngine EarlyDiags(DiagID, &*DiagOpts, Early);
  bool ok = CompilerInvocation::CreateFromArgs(Clang->getInvocation(), cc1Args,
                                               EarlyDiags, "/odcc/clang");
  if (!ok) return 1;
  Clang->createDiagnostics(new TextDiagnosticPrinter(os, &Clang->getDiagnosticOpts()));
  if (!Clang->hasDiagnostics()) return 1;
  ok = ExecuteCompilerInvocation(Clang.get());
  return ok ? 0 : 1;
}

static int doCC(const std::vector<std::string> &userArgs, std::string &out) {
  std::call_once(g_init, initTargets);
  llvm::raw_string_ostream os(out);
  IntrusiveRefCntPtr<DiagnosticOptions> DiagOpts = new DiagnosticOptions();
  TextDiagnosticPrinter *Client = new TextDiagnosticPrinter(os, &*DiagOpts);
  IntrusiveRefCntPtr<DiagnosticIDs> DiagID(new DiagnosticIDs());
  DiagnosticsEngine Diags(DiagID, &*DiagOpts, Client);
  driver::Driver D("/odcc/clang", "arm64-apple-ios15.0", Diags, "odcc");
  D.setCheckInputsExist(true);
  std::vector<const char *> args;
  args.push_back("clang");
  for (auto &s : userArgs) args.push_back(s.c_str());
  std::unique_ptr<driver::Compilation> C(D.BuildCompilation(args));
  if (!C || Diags.hasErrorOccurred()) { os.flush(); return 1; }
  int rc = 0;
  for (auto &J : C->getJobs()) {
    auto &Cmd = llvm::cast<driver::Command>(J);
    const auto &A = Cmd.getArguments();
    if (A.empty() || std::string(A[0]) != "-cc1") {
      os << "odcc: unsupported driver job: " << Cmd.getExecutable() << "\n";
      rc = 1; break;
    }
    std::vector<const char *> cc1;
    for (size_t i = 1; i < A.size(); i++) {
      if (!strcmp(A[i], "-disable-free")) continue;
      cc1.push_back(A[i]);
    }
    rc = runCC1(cc1, os);
    if (rc) break;
  }
  os.flush();
  return rc;
}

static int doLD(const std::vector<std::string> &userArgs, std::string &out) {
  std::call_once(g_init, initTargets);
  llvm::raw_string_ostream os(out);
  std::vector<const char *> args;
  args.push_back("ld64.lld");
  for (auto &s : userArgs) args.push_back(s.c_str());
  lld::Result r = lld::lldMain(args, os, os, {{lld::Darwin, &lld::macho::link}});
  os.flush();
  return r.retCode;
}

struct Job {
  bool isLD;
  std::vector<std::string> args;
  std::string out;
  int rc = 99;
};

static void *threadMain(void *p) {
  Job *j = (Job *)p;
  j->rc = j->isLD ? doLD(j->args, j->out) : doCC(j->args, j->out);
  return nullptr;
}

static std::mutex g_lock;
static int runJob(bool isLD, int argc, const char *const *argv, char **log) {
  std::lock_guard<std::mutex> g(g_lock);
  Job j; j.isLD = isLD;
  for (int i = 0; i < argc; i++) j.args.push_back(argv[i]);
  pthread_attr_t attr; pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, (size_t)256 << 20);
  pthread_t t;
  if (pthread_create(&t, &attr, threadMain, &j) != 0) {
    j.out = "odcc: cannot create big-stack thread\n"; j.rc = 98;
  } else pthread_join(t, nullptr);
  if (log) *log = strdup(j.out.c_str());
  return j.rc;
}

extern "C" {
int odcc_cc(int argc, const char *const *argv, char **log) { return runJob(false, argc, argv, log); }
int odcc_ld(int argc, const char *const *argv, char **log) { return runJob(true, argc, argv, log); }
void odcc_free(char *p) { free(p); }
const char *odcc_version(void) { return "odcc llvm-19.1.7 aarch64"; }
}

#include "odcc.h"
#include <cstdio>
#include <cstring>
int main(int argc, char **argv) {
  if (argc < 2) { fprintf(stderr, "usage: odcc-test cc|ld args...\n"); return 2; }
  char *log = nullptr;
  int rc = !strcmp(argv[1], "cc") ? odcc_cc(argc - 2, argv + 2, &log) : odcc_ld(argc - 2, argv + 2, &log);
  if (log) { fputs(log, stderr); odcc_free(log); }
  fprintf(stderr, "[odcc rc=%d]\n", rc);
  return rc;
}

#ifndef ODCC_H
#define ODCC_H
#ifdef __cplusplus
extern "C" {
#endif
/* In-process clang (cc1) and lld (Mach-O) for arm64 Apple targets.
   argv excludes the program name. *log receives malloc'd diagnostics text (free with odcc_free).
   Both calls run on an internal big-stack thread and are serialized. Return 0 on success. */
int odcc_cc(int argc, const char *const *argv, char **log);
int odcc_ld(int argc, const char *const *argv, char **log);
void odcc_free(char *p);
const char *odcc_version(void);
#ifdef __cplusplus
}
#endif
#endif

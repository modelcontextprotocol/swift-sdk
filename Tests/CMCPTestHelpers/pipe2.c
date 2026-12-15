#if defined(__linux__)
#define _GNU_SOURCE
#include <fcntl.h>
#include <unistd.h>
#include "CMCPTestHelpers.h"

int mcp_test_pipe_cloexec(int fds[2]) {
    return pipe2(fds, O_CLOEXEC);
}
#else
/* Non-empty translation unit for non-Linux targets (ISO C forbids empty TUs). */
typedef int mcp_test_helpers_non_linux_unused;
#endif

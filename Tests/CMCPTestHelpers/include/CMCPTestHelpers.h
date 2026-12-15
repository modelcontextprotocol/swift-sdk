#ifndef CMCP_TEST_HELPERS_H
#define CMCP_TEST_HELPERS_H

#if defined(__linux__)
/// Creates a pipe with `O_CLOEXEC` set atomically via `pipe2(2)` so Linux test helpers
/// stay compatible with the `swift-system` `1.0.0` floor declared in `Package.swift`.
int mcp_test_pipe_cloexec(int fds[2]);
#endif

#endif

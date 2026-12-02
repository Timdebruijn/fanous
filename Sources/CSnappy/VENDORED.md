Vendored from https://github.com/google/snappy at commit 9c28114a38866f6deeaa826db918293bc28ae410 (release 1.3.1, 2026-09-18). snappy-stubs-public.h was generated from the .in template for macOS (HAVE_SYS_UIO_H=1). License: BSD-3-Clause, see LICENSE.

## Local changes

- B562 (2026-12-02): 29 explicit `static_cast`s in `snappy.cc` where upstream converts `size_t`, `uint64_t` or a pointer difference to `uint32_t` or `int` implicitly (`-Wshorten-64-to-32`, which the Swift 6.4 toolchain's build system turns on for C targets). Each cast names the type the value already became; nothing else changes. Upstream builds with GCC/CMake and does not see the warning.

To carry the change over a re-vendor: `git diff ad7206bc^ ad7206bc -- Sources/CSnappy/snappy.cc` is the whole change; apply it to the new `snappy.cc` with `git apply`, by hand where a line moved (each cast wraps one expression in a `static_cast`).

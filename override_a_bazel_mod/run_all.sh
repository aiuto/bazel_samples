#!/bin/sh
# Build and run //:app and @some_tool//:tool in each variant.
# Each line says which zlib version and which BUILD file the binary got.
cd "$(dirname "$0")"
for v in problem shim archive_override; do
  echo "== $v"
  (cd "$v" && bazel run --ui_event_filters=-info,-stderr --noshow_progress //:app 2>/dev/null && bazel run --ui_event_filters=-info,-stderr --noshow_progress @some_tool//:tool 2>/dev/null)
done

# Windows test helper for the command-line quoting round-trip in
# tests/test_windows.nim.
#
# Runs as the session program inside a ConPTY: writes its own argv (the
# command line mpx built, parsed back by CommandLineToArgvW) to the file
# named by MPX_ARGV_OUT, one element per line, then stays alive so the
# session is still standing when the test compares. The path rides in an
# environment variable on purpose: every argv element then belongs to the
# quoting test itself.

import std/[os, strutils]

proc main() =
  var lines: seq[string]
  for p in commandLineParams():
    lines.add p
  let outPath = getEnv("MPX_ARGV_OUT")
  if outPath.len > 0:
    writeFile(outPath, lines.join("\n"))
  echo "ARGVDUMP ", lines.len
  sleep(60000)

main()

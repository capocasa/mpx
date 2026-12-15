# Windows test helper for the large-paste stress test in
# tests/test_windows.nim.
#
# Runs as the session program inside a ConPTY: puts its console input
# in raw byte mode (line input, echo and signal processing off), prints
# READY, and counts the bytes that arrive until the ENDMARK line shows
# up. The count is written both to stdout and to the result file named
# by argv[1] ("DONE COUNT=<n>"), so the test can assert the exact paste
# size without hunting through the captured stream: a dropped or split
# frame in the client's outbound queue shows up as a short count, a
# desync, or a disconnected client. The process then stays alive so the
# session is still standing when the test asserts on it.

import std/[os, strutils]
import mpx/win

const
  EndMark = "ENDMARK"
  BufSize = 4096

proc writeAllOut(hOut: Handle, s: string) =
  var off = 0
  while off < s.len:
    var written: int32
    if writeFile(hOut, unsafeAddr s[off], int32(s.len - off),
                 addr written, nil) == 0 or written <= 0:
      return
    off += written

proc main() =
  let outPath = if paramCount() >= 1: paramStr(1) else: "win_echo.out"
  let hIn = getStdHandle(STD_INPUT_HANDLE)
  let hOut = getStdHandle(STD_OUTPUT_HANDLE)
  var mode: DWORD
  if getConsoleMode(hIn, addr mode) != 0:
    let raw = mode and not (ENABLE_LINE_INPUT or ENABLE_ECHO_INPUT or
                            ENABLE_PROCESSED_INPUT)
    discard setConsoleMode(hIn, raw)
  writeAllOut(hOut, "READY\r\n")
  var acc = ""
  var buf: array[BufSize, byte]
  var done = false
  while true:
    var n: int32
    if readFile(hIn, addr buf[0], BufSize.int32, addr n, nil) == 0:
      break  # console gone (session killed)
    if n <= 0:
      continue  # console non-character event, not EOF
    var chunk = newString(n)
    copyMem(addr chunk[0], addr buf[0], n.int)
    acc.add chunk
    if not done:
      let idx = acc.find(EndMark)
      if idx >= 0:
        done = true
        writeAllOut(hOut, "COUNT=" & $idx & " DONE\r\n")
        try:
          writeFile(outPath, "DONE COUNT=" & $idx & "\r\n")
        except CatchableError:
          discard

main()

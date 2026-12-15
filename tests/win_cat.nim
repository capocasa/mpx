# Windows test helper for the two-client synchronization test in
# tests/test_windows.nim.
#
# Runs as the session program inside a ConPTY: puts its console input
# in raw byte mode, prints LINEECHO READY, then echoes every byte it
# receives back to stdout. A line typed in one attached client has to
# travel through that client's stdin pipe, the daemon, the pty, and
# back out through the pty to land in every attached client's output
# stream. Keeps running so the session stays up until the test kills it.

import mpx/win

const BufSize = 4096

proc writeAllOut(hOut: Handle, s: string) =
  var off = 0
  while off < s.len:
    var written: int32
    if writeFile(hOut, unsafeAddr s[off], int32(s.len - off),
                 addr written, nil) == 0 or written <= 0:
      return
    off += written

proc main() =
  let hIn = getStdHandle(STD_INPUT_HANDLE)
  let hOut = getStdHandle(STD_OUTPUT_HANDLE)
  var mode: DWORD
  if getConsoleMode(hIn, addr mode) != 0:
    let raw = mode and not (ENABLE_LINE_INPUT or ENABLE_ECHO_INPUT or
                            ENABLE_PROCESSED_INPUT)
    discard setConsoleMode(hIn, raw)
  writeAllOut(hOut, "LINEECHO READY\r\n")
  var buf: array[BufSize, byte]
  while true:
    var n: int32
    if readFile(hIn, addr buf[0], BufSize.int32, addr n, nil) == 0:
      break  # console gone (session killed)
    if n <= 0:
      continue  # console non-character event, not EOF
    var chunk = newString(n)
    copyMem(addr chunk[0], addr buf[0], n.int)
    writeAllOut(hOut, chunk)

main()

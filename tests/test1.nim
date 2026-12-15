# POSIX-only unit tests: unix sockets and pty job control.
#
# Platform-neutral tests live in tests/test_unit.nim and run on both
# platforms. Run with: nimble test.

import std/[unittest, os, strutils, times]

when not defined(windows):
  import std/posix except SocketHandle
  import mpx/[pty, session, protocol]

  test "socketPath folds long names under sun_path":
    # macOS sun_path is 92 bytes; a deep TMPDIR plus a long name overflows it
    var sa: Sockaddr_un
    let limit = sa.sun_path.len
    let long = repeat("x", 300)
    let p = socketPath(long)
    check p.len < limit
    check p == socketPath(long)          # deterministic across processes
    check socketPath(long) != socketPath(long & "y")
    check p.splitFile.ext == EndpointExt
    check "xxxx" in p                    # readable prefix survives the fold

  # PTY tests
  test "pty roundtrip":
    let p = openPty("/bin/cat", [], 80, 24)
    check p.progPid > 0  # known to the daemon, so suspend can signal the group
    let msg = "hello\n"
    discard p.write(msg.cstring, msg.len)
    sleep(50)
    var buf: array[256, char]
    let n = p.read(addr buf, buf.len)
    check n > 0
    let got = cast[string](buf[0..<n])
    check "hello" in got
    p.close()

  test "pty suspend stops the program's group, resume thaws it":
    # Ctrl-Z in a command session is SIGTSTP to the program's group: the
    # whole job freezes (sh and its sleep child), output goes silent, and
    # SIGCONT starts it again.
    let script = "while true; do echo tick; sleep 0.1; done"
    let p = openPty("/bin/sh", ["-c", script], 80, 24)
    let fl = fcntl(p.masterFd, F_GETFL)
    discard fcntl(p.masterFd, F_SETFL, fl or O_NONBLOCK)

    proc drain(ms: int): string =
      let deadline = getTime() + initDuration(milliseconds = ms)
      var buf: array[4096, char]
      while getTime() < deadline:
        let n = posix.read(p.masterFd, addr buf[0], buf.len)
        if n > 0:
          result.add cast[string](buf[0..<n])
        else:
          sleep 20

    check "tick" in drain(700)
    p.suspend()
    discard drain(300)  # a tick already in flight may land; let it
    check "tick" notin drain(400)
    p.resume()
    check "tick" in drain(700)
    discard kill(-p.progPid, SIGKILL)
    p.close()

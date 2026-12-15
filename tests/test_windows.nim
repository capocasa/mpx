# mpx Windows runtime test: the beck-verified flow, scripted
#
# Run with: nimble test (on Windows), which builds mpx.exe first.
#
# Working directory: the suite drives mpx.exe as a relative path, so it
# must sit in the current directory (the repo root under `nimble test`,
# or wherever the cross-compiled pair was copied). The guard below
# fails clearly when it is missing.
#
# Covers: new cmd (daemon spawn, ConPTY child, TCP listener, .port
# file), attach roundtrip through the vetted TCP path, Ctrl-G detach,
# stdin-EOF detach, snapshot on reattach, default-shell probe, ls,
# large-paste stress through the client's outbound queue, kill with the
# whole pty child tree (job object) and file sweep.

import std/[os, osproc, strutils, streams]
from std/net import parseIpAddress
from std/winlean import SocketHandle, closesocket, accept, `==`,
  openProcess, closeHandle, waitForSingleObject, SYNCHRONIZE, WAIT_TIMEOUT,
  DWORD
from mpx/win import initWinsock
import mpx/[runtime, protocol]

const Session = "winsmoke"
const Shell = "winshell"
const Paste = "winpaste"
const ArgvSession = "win argv"

let Bin = "mpx.exe"
# Session program for the large-paste stress test (tests/win_echo.nim).
let EchoHelper = "win_echo.exe"
# Session program for the command-line quoting round-trip (tests/win_argv.nim).
let ArgvHelper = "win_argv.exe"

if not fileExists(Bin):
  stderr.writeLine "test_windows: " & Bin & " not found in " & getCurrentDir()
  stderr.writeLine "the suite drives " & Bin & " from the working directory; " &
    "run `nimble test` (which builds it first) or `nimble c --hints:off " &
    "-o:mpx.exe src/mpx.nim` from the repo root"
  quit 1

proc runMpx(args: seq[string], chunks: seq[string] = @[],
            closeAfterMs = 0, secs = 30): tuple[output: string, exitCode: int] =
  ## chunks land as separate pipe writes 500ms apart so a lone BEL
  ## reaches the client in its own ReadFile and exercises the real
  ## Ctrl-G detach path. closeAfterMs > 0 holds stdin open after the
  ## chunks, letting snapshots land before EOF ends the client.
  let p = startProcess(Bin, args = args, options = {poStdErrToStdOut})
  for c in chunks:
    sleep(500)
    try:
      p.inputStream.write(c)
      p.inputStream.flush()
    except OSError, IOError:
      # child died before reading stdin; the exitCode assert below
      # carries its stderr
      break
  if closeAfterMs > 0:
    sleep(closeAfterMs)
    p.inputStream.close()
  discard p.waitForExit(secs * 1000)
  if p.running:
    p.kill()
  result.output = p.outputStream.readAll()
  result.exitCode = p.peekExitCode()
  p.close()

const IdOld = "identold"   # dies hard mid-run, port gets re-claimed
const IdNew = "identnew"   # the younger daemon that takes the freed port
const TreeSession = "wintree"   # mpx kill must take the child tree down
const JobSession = "winjob"     # taskkill must take it down via job close

proc pidAlive(pid: int): bool =
  ## The question `Get-Process -Id <pid>` answers: is there a process
  ## with this pid? OpenProcess refuses a pid nobody holds, and a
  ## signaled handle means the process has already exited.
  if pid <= 0:
    return false
  let h = openProcess(SYNCHRONIZE, 0, pid.DWORD)
  if h == 0:
    return false
  result = waitForSingleObject(h, 0) == WAIT_TIMEOUT
  discard closeHandle(h)

proc waitPidGone(pid: int, secs = 10): bool =
  for _ in 0 ..< secs * 10:
    if not pidAlive(pid):
      return true
    sleep(100)
  false

proc startPidSession(session: string):
    tuple[daemonPid, childPid, grandPid: int] =
  ## Starts a session whose program records its own pid and spawns a
  ## grandchild in a console of its own that records its pid too, then
  ## both idle. The grandchild is the one only the job object can reap:
  ## a daemon death takes its console client down with the conhost, but
  ## a process off that console outlives it. The lone BEL detaches the
  ## client and leaves the daemon running.
  let dir = getTempDir() / "mpx_tree_test"
  createDir(dir)
  let childPidPath = dir / "child.pid"
  let grandPidPath = dir / "grandchild.pid"
  let grandScript = dir / "grand.ps1"
  let childScript = dir / "child.ps1"
  for f in [childPidPath, grandPidPath]:
    if fileExists(f):
      removeFile(f)
  writeFile(grandScript,
    "$PID | Set-Content '" & grandPidPath.replace("'", "''") & "'\n" &
    "Start-Sleep 300\n")
  writeFile(childScript,
    "$PID | Set-Content '" & childPidPath.replace("'", "''") & "'\n" &
    "Start-Process -WindowStyle Hidden -FilePath powershell.exe " &
    "-ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File'," &
    "'" & grandScript.replace("'", "''") & "')\n" &
    "Start-Sleep 300\n")
  let started = runMpx(@["new", session, "--", "powershell.exe",
                         "-NoProfile", "-ExecutionPolicy", "Bypass",
                         "-File", childScript],
                       chunks = @["\a"], secs = 40)
  doAssert started.exitCode == 0,
    "pid session " & session & " failed: " & started.output
  proc readPid(path: string): int =
    ## Poll up to 20s: powershell needs a moment to start and write.
    for _ in 0 ..< 200:
      if fileExists(path):
        try:
          result = readFile(path).strip.parseInt
        except ValueError:
          result = 0
        if result > 0:
          return
      sleep(100)
  result.childPid = readPid(childPidPath)
  doAssert result.childPid > 0, "child never recorded its pid in " & childPidPath
  result.grandPid = readPid(grandPidPath)
  doAssert result.grandPid > 0,
    "grandchild never recorded its pid in " & grandPidPath
  result.daemonPid =
    readFile(mpxDir() / (session & ".pid")).strip.parseInt

# Sweep leftovers from a previous run; kill of a dead session is
# expected to die (stale-file cleanup), the exit code is ignored
for s in [Session, Shell, IdOld, IdNew, "winargs", Paste, ArgvSession,
          TreeSession, JobSession]:
  discard runMpx(@["kill", s], secs = 15)

# new cmd: daemon spawns detached, client attaches, `echo zkmark`
# roundtrips through the pty, then Ctrl-G (a lone BEL chunk) detaches
let first = runMpx(@["new", Session, "cmd"],
                   chunks = @["echo zkmark\r", "\a"])
doAssert first.exitCode == 0,
  "new+attach roundtrip failed (" & $first.exitCode & "): " & first.output
doAssert "zkmark" in first.output,
  "expected zkmark roundtripped through the pty: " & first.output
echo "test: new cmd, live roundtrip, Ctrl-G detach verified"

# Reattach: the snapshot carries the previous output; stdin EOF with
# no input ends the client
let snap = runMpx(@["attach", Session], closeAfterMs = 1500)
doAssert snap.exitCode == 0, "reattach failed: " & snap.output
doAssert "zkmark" in snap.output,
  "snapshot missing previous output: " & snap.output
echo "test: reattach snapshot verified"

# A session with the default shell (pwsh/powershell/cmd probe)
let shell = runMpx(@["new", Shell], closeAfterMs = 1500)
doAssert shell.exitCode == 0,
  "default-shell session failed: " & shell.output
echo "test: default-shell session verified"

# ls lists both sessions
let lsOut = runMpx(@["ls"], secs = 15)
doAssert Session in lsOut.output and Shell in lsOut.output,
  "ls missing sessions: " & lsOut.output
echo "test: ls lists both sessions"

# Command arguments ride along: `cmd /k echo winargmark` keeps the shell
# alive after echoing, so the mark must come back through the pty
let argOut = runMpx(@["new", "winargs", "cmd", "/k", "echo", "winargmark"],
                    chunks = @["\a"])
doAssert argOut.exitCode == 0, "new with command args failed: " & argOut.output
doAssert "winargmark" in argOut.output,
  "command arguments were dropped: " & argOut.output
echo "test: command arguments passed through verified"

# Identity: a hard-killed daemon's stale .port names a port the next
# daemon re-claims in the base-port scan. ls and attach must not be
# fooled into seeing the dead session behind the younger daemon.
let startOld = runMpx(@["new", IdOld, "cmd"], chunks = @["\a"])
doAssert startOld.exitCode == 0, "identity setup failed: " & startOld.output
let oldPid = readFile(mpxDir() / (IdOld & ".pid")).strip.parseInt
let tk = execCmdEx("taskkill /F /PID " & $oldPid)
doAssert tk.output.len > 0 and "SUCCESS" in tk.output.toUpperAscii,
  "taskkill of the old daemon failed: " & tk.output
sleep(1000)  # let the port go free before the next daemon scans
let startNew = runMpx(@["new", IdNew, "cmd"], chunks = @["\a"])
doAssert startNew.exitCode == 0, "younger session failed: " & startNew.output
doAssert fileExists(mpxDir() / (IdOld & ".port")),
  "identity test needs the stale .port to still exist"
let idLs = runMpx(@["ls"], secs = 15)
doAssert IdNew in idLs.output, "ls missing the live session: " & idLs.output
doAssert IdOld notin idLs.output,
  "stale .port resurrected a dead session in ls: " & idLs.output
let idAtt = runMpx(@["attach", IdOld], closeAfterMs = 1000)
doAssert idAtt.exitCode != 0, "attach to a dead session must fail"
doAssert "cleaned stale" in idAtt.output,
  "expected stale-file cleanup on attach, got: " & idAtt.output
doAssert not fileExists(mpxDir() / (IdOld & ".port")),
  "attach should have swept the stale .port"
echo "test: stale .port identity verified (ls, attach)"

# Outbound queue under a stalled peer: the client socket is nonblocking
# under WSAEventSelect, so a big paste exceeds what the kernel buffers.
# This fake daemon accepts the attach, answers it, then stops reading
# while 1 MiB is pumped through mpx stdin: the client's send has to hit
# WSAEWOULDBLOCK and queue the rest instead of dropping or splitting
# frames. Once the peer reads again the whole paste must arrive in
# order, followed by the detach frame queued behind it.
block:
  const QSession = "winqueue"
  const QueuePaste = 1024 * 1024
  let portFile = mpxDir() / (QSession & ".port")
  if fileExists(portFile):
    removeFile(portFile)
  var payload = newStringOfCap(QueuePaste)
  for lineNo in 0 ..< QueuePaste div 64:
    var line = "Q" & align($lineNo, 6, '0') & ":"
    while line.len < 63:
      line.add 'q'
    payload.add line
    payload.add '\r'
  doAssert payload.len == QueuePaste

  initWinsock()
  var listenFd = SocketHandle(-1)
  var qport = 0
  for p in 4820 ..< 4880:
    try:
      listenFd = listenTcp(parseIpAddress("127.0.0.1"), p)
      qport = p
      break
    except OSError:
      continue
  doAssert listenFd != SocketHandle(-1),
    "no free loopback port for the queue test"
  writeFile(portFile, "127.0.0.1:" & $qport)

  let c = startProcess(Bin, args = @["attach", QSession],
                       options = {poStdErrToStdOut})
  let cfd = accept(listenFd, nil, nil)
  doAssert cfd != SocketHandle(-1), "queue test accept failed"
  discard closesocket(listenFd)
  setRecvTimeoutMs(cfd, 15000)
  let (akind, apayload) = recvMsg(cfd)
  doAssert akind == mkAttach, "expected mkAttach, got " & $akind
  doAssert cast[string](apayload) == QSession,
    "attach named the wrong session: " & cast[string](apayload)
  doAssert sendMsg(cfd, mkAttached, [0'u8]), "mkAttached send failed"

  # Stall here: read nothing while the paste fills the client's queue.
  var off = 0
  while off < payload.len:
    let n = min(16384, payload.len - off)
    c.inputStream.write(payload[off ..< off + n])
    off += n
  c.inputStream.flush()
  sleep(500)
  c.inputStream.write("\a")  # lone BEL: detach queued behind the paste
  c.inputStream.flush()
  sleep(200)

  var got = newStringOfCap(QueuePaste)
  var sawResize = false
  var sawDetach = false
  var frames = 0
  while not sawDetach and frames < 100000:
    let (k, pl) = recvMsg(cfd)
    inc frames
    case k
    of mkInput:
      var chunk = newString(pl.len)
      if pl.len > 0:
        copyMem(addr chunk[0], addr pl[0], pl.len)
      got.add chunk
    of mkResize:
      sawResize = true
    of mkDetach:
      sawDetach = true
    else:
      discard
  discard closesocket(cfd)
  discard c.waitForExit(20 * 1000)
  if c.running:
    c.kill()
  let cOut = c.outputStream.readAll()
  let cCode = c.peekExitCode()
  c.close()
  if fileExists(portFile):
    removeFile(portFile)
  doAssert sawResize, "client never sent its initial resize: " & cOut
  doAssert sawDetach, "detach frame never arrived behind the queued paste"
  doAssert got.len == payload.len,
    "stalled-peer paste lost bytes: got " & $got.len & " of " &
    $payload.len & " client output: " & cOut
  doAssert got == payload,
    "stalled-peer paste arrived mangled or out of order"
  doAssert cCode == 0 and "session ended" notin cOut,
    "client failed after the queued paste (exit " & $cCode & "): " & cOut
  echo "test: stalled-peer paste (" & $payload.len & " bytes) queued and flushed intact"

# Large paste stress: 128 KiB written through mpx stdin must reach the
# session program whole. The client socket is nonblocking under
# WSAEventSelect, so this overruns the send buffer and exercises the
# outbound queue and FD_WRITE; a dropped or split frame desyncs the
# daemon's frame parser and disconnects the client. win_echo.exe counts
# the bytes that arrive before the ENDMARK line and records the count in
# a file, so the assertion is exact rather than a substring hunt.
block:
  if not fileExists(EchoHelper):
    stderr.writeLine "test_windows: " & EchoHelper & " not found in " &
      getCurrentDir() & "; compile tests/win_echo.nim to " & EchoHelper &
      " (or run `nimble test`, which builds both)"
    quit 1
  const Lines = 2048       # 2048 x 64 = 128 KiB
  const LineLen = 64       # 63 chars + CR
  var payload = newStringOfCap(Lines * LineLen)
  for i in 0 ..< Lines:
    var line = "P" & align($i, 6, '0') & ":"
    while line.len < LineLen - 1:
      line.add 'x'
    payload.add line
    payload.add '\r'
  let total = payload.len

  let helper = getCurrentDir() / EchoHelper
  let resultPath = getCurrentDir() / "win_echo.out"
  if fileExists(resultPath):
    removeFile(resultPath)
  let p = startProcess(Bin, args = @["new", Paste, helper, resultPath],
                       options = {poStdErrToStdOut})
  sleep(1500)  # session up and the helper in raw mode
  var off = 0
  while off < payload.len:
    let n = min(4096, payload.len - off)
    p.inputStream.write(payload[off ..< off + n])
    off += n
  p.inputStream.write("ENDMARK\r")
  p.inputStream.flush()
  var done = false
  for _ in 0 ..< 600:  # up to 60s for the paste to drain
    if fileExists(resultPath) and "DONE" in readFile(resultPath):
      done = true
      break
    if not p.running:
      break
    sleep(100)
  sleep(700)  # let the count line reach the client's stdout
  p.inputStream.close()  # stdin EOF: clean client exit
  discard p.waitForExit(20 * 1000)
  if p.running:
    p.kill()
  let captured = p.outputStream.readAll()
  let code = p.peekExitCode()
  p.close()
  doAssert done, "large paste never finished: " & captured
  let result = readFile(resultPath)
  doAssert ("DONE COUNT=" & $total) in result,
    "large paste lost or mangled bytes (expected " & $total & "): " & result &
    " client output: " & captured
  doAssert code == 0 and "session ended" notin captured,
    "client desynced or disconnected during large paste (exit " & $code &
    "): " & captured
  doAssert "COUNT=" & $total & " DONE" in captured,
    "count line missing from client output: " & captured
  removeFile(resultPath)
  echo "test: large paste (" & $total & " bytes) roundtripped intact"

# Argument quoting across both command lines mpx builds: `mpx new <name>
# -- <cmd> <args>` passes the args through the daemon re-exec (quoteArg
# in src/mpx.nim) and then through the ConPTY child command line
# (openPty). The helper dumps its own argv, as parsed back out of that
# command line, so the comparison is exact. The session name carries a
# space too, so it has to survive the daemon re-exec the same way.
block:
  if not fileExists(ArgvHelper):
    stderr.writeLine "test_windows: " & ArgvHelper & " not found in " &
      getCurrentDir() & "; compile tests/win_argv.nim to " & ArgvHelper &
      " (or run `nimble test`, which builds both)"
    quit 1
  let argvPath = getCurrentDir() / "win_argv.out"
  putEnv("MPX_ARGV_OUT", argvPath)
  if fileExists(argvPath):
    removeFile(argvPath)
  let trickyArgs = @["a b", "a\"b", "a\\", "a\\\"b", "a\\\\", "",
                     "tab\there", "trail b\\",
                     "h\xc3\xa9llo \xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e"]
  var argvArgs = @["new", ArgvSession, "--", getCurrentDir() / ArgvHelper]
  for a in trickyArgs:
    argvArgs.add a
  let argvRun = runMpx(argvArgs, chunks = @["\a"], secs = 40)
  doAssert argvRun.exitCode == 0,
    "new with quoted args failed (" & $argvRun.exitCode & "): " & argvRun.output
  doAssert "ARGVDUMP" in argvRun.output,
    "argv helper never printed through the pty: " & argvRun.output
  let expectedDump = trickyArgs.join("\n")
  var dumped = ""
  for _ in 0 ..< 100:  # up to 10s for the helper to write its dump
    if fileExists(argvPath):
      dumped = readFile(argvPath)
      if dumped == expectedDump:
        break
    sleep(100)
  doAssert dumped == expectedDump,
    "argv did not round-trip.\nexpected: " & repr(expectedDump) &
    "\ngot:      " & repr(dumped) & "\nclient output: " & argvRun.output
  removeFile(argvPath)
  putEnv("MPX_ARGV_OUT", "")
  echo "test: command-line quoting round-tripped " & $trickyArgs.len & " args"

# mpx kill takes the whole child tree down, not just the daemon: the
# pty child sits in a job object with kill-on-close, so its descendants
# die with the daemon however the daemon dies.
block:
  let pids = startPidSession(TreeSession)
  doAssert pidAlive(pids.daemonPid),
    "daemon pid " & $pids.daemonPid & " was not running before kill"
  doAssert pidAlive(pids.childPid),
    "child pid " & $pids.childPid & " was not running before kill"
  doAssert pidAlive(pids.grandPid),
    "grandchild pid " & $pids.grandPid & " was not running before kill"
  # A stale lock like the one an auto-named session claims: kill sweeps
  # it along with the endpoint and pid files.
  writeFile(mpxDir() / (TreeSession & ".lock"), "stale")
  let k = runMpx(@["kill", TreeSession], secs = 20)
  doAssert k.exitCode == 0, "kill " & TreeSession & " failed: " & k.output
  doAssert "killed " & $pids.daemonPid in k.output,
    "kill did not report the daemon pid: " & k.output
  doAssert waitPidGone(pids.daemonPid),
    "daemon pid " & $pids.daemonPid & " still exists after kill"
  doAssert waitPidGone(pids.childPid),
    "pty child pid " & $pids.childPid & " survived kill"
  doAssert waitPidGone(pids.grandPid),
    "pty grandchild pid " & $pids.grandPid & " survived kill"
  for ext in [".port", ".pid", ".lock"]:
    doAssert not fileExists(mpxDir() / (TreeSession & ext)),
      TreeSession & ext & " survived kill"
  removeDir(getTempDir() / "mpx_tree_test")
  echo "test: kill took daemon " & $pids.daemonPid & ", child " &
    $pids.childPid & " and grandchild " & $pids.grandPid & " down, " &
    "swept files"

# A daemon that dies hard (taskkill, a crash) still reaps its child
# tree: the kernel closes the job handle on process teardown and
# kill-on-close does the rest. Nothing in mpx gets to run on this path,
# and the detached grandchild is the proof: a console client goes down
# with the conhost, an off-console process only a job can take.
block:
  let pids = startPidSession(JobSession)
  doAssert pidAlive(pids.childPid),
    "child pid " & $pids.childPid & " was not running before taskkill"
  doAssert pidAlive(pids.grandPid),
    "grandchild pid " & $pids.grandPid & " was not running before taskkill"
  let tk = execCmdEx("taskkill /F /PID " & $pids.daemonPid)
  doAssert "SUCCESS" in tk.output.toUpperAscii,
    "taskkill of the daemon failed: " & tk.output
  doAssert waitPidGone(pids.daemonPid),
    "daemon pid " & $pids.daemonPid & " survived taskkill"
  doAssert waitPidGone(pids.childPid),
    "pty child pid " & $pids.childPid & " outlived the taskkill"
  doAssert waitPidGone(pids.grandPid),
    "pty grandchild pid " & $pids.grandPid & " outlived the taskkill: " &
    "the job object did not reap it"
  # The endpoint files are the daemon's to sweep, and a hard kill gives
  # it no chance: mpx kill of the dead session sweeps them and dies.
  discard runMpx(@["kill", JobSession], secs = 20)
  for ext in [".port", ".pid", ".lock"]:
    doAssert not fileExists(mpxDir() / (JobSession & ext)),
      JobSession & ext & " survived the stale sweep"
  removeDir(getTempDir() / "mpx_tree_test")
  echo "test: taskkill on the daemon reaped child " & $pids.childPid &
    " and grandchild " & $pids.grandPid & " via job close"

# kill sweeps processes and files
for s in [Session, Shell, IdNew, "winargs", Paste, ArgvSession]:
  let k = runMpx(@["kill", s], secs = 20)
  doAssert k.exitCode == 0, "kill " & s & " failed: " & k.output
  doAssert not fileExists(mpxDir() / (s & ".port")),
    s & " .port file survived kill"
  doAssert not fileExists(mpxDir() / (s & ".pid")),
    s & " .pid file survived kill"
echo "test: kill and file sweep verified"

echo "ALL WINDOWS TESTS PASSED"

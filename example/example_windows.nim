# mpx Windows example: full session flow against the real mpx.exe
#
# Run with: nimble example (on Windows; builds mpx.exe first)

import std/[os, osproc, strutils, streams, monotimes]
from std/winlean import openProcess, closeHandle, waitForSingleObject,
  SYNCHRONIZE, WAIT_TIMEOUT, DWORD
import mpx/runtime

const
  Listen = "127.0.0.1:4534"

let Bin = getCurrentDir() / "mpx.exe"

proc nowMs(): int64 = getMonoTime().ticks div 1_000_000

type
  ReaderArg = tuple[stream: Stream, chan: ptr Channel[string]]
  Client = ref object
    p: Process
    ch: Channel[string]
    reader: Thread[ReaderArg]
    output: string
    closed: bool
    inputClosed: bool
    exitCode: int

var liveClients: seq[Client]

proc readLoop(a: ReaderArg) {.thread.} =
  while true:
    var buf = newString(4096)
    let n = a.stream.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    buf.setLen(n)
    a.chan[].send(buf)

proc startClient(args: seq[string],
                 env: seq[(string, string)] = @[]): Client =
  ## Starts mpx.exe with piped stdio. The reader thread feeds a channel so
  ## the main flow can wait for markers while the client stays attached.
  ## env overrides are live only across the spawn: Windows copies the
  ## environment block into the child at CreateProcess.
  var saved: seq[tuple[key, val: string]]
  for (k, v) in env:
    saved.add (k, getEnv(k))
    putEnv(k, v)
  var p: Process
  try:
    p = startProcess(Bin, args = args, options = {poStdErrToStdOut})
  finally:
    for (k, old) in saved:
      if old.len == 0:
        delEnv(k)
      else:
        putEnv(k, old)
  let c = Client(p: p)
  c.ch.open()
  createThread(c.reader, readLoop, (p.outputStream, addr c.ch))
  liveClients.add c
  c

proc drain(c: Client) =
  while true:
    let (ok, chunk) = c.ch.tryRecv()
    if not ok:
      break
    c.output.add chunk

proc pump(c: Client, ms: int) =
  let deadline = nowMs() + int64(ms)
  while true:
    c.drain()
    let left = deadline - nowMs()
    if left <= 0:
      break
    sleep(int(min(left, 10'i64)))

proc waitFor(c: Client, needle: string, secs: int): bool =
  let deadline = nowMs() + int64(secs) * 1000
  while true:
    c.drain()
    if needle in c.output:
      return true
    if nowMs() >= deadline:
      return false
    if not c.p.running:
      # Let the reader thread deliver whatever the exited client wrote.
      c.pump(100)
      return needle in c.output
    sleep(20)

proc finish(c: Client) =
  if c.closed:
    return
  c.closed = true
  joinThread(c.reader)
  c.drain()
  c.ch.close()
  c.exitCode = c.p.peekExitCode()
  c.p.close()

proc waitExit(c: Client, secs: int): int =
  if c.closed:
    return c.exitCode
  let deadline = nowMs() + int64(secs) * 1000
  while c.p.running and nowMs() < deadline:
    c.pump(30)
  if c.p.running:
    c.p.kill()
    discard c.p.waitForExit(2000)
  else:
    discard c.p.waitForExit(1000)
  c.finish()
  c.exitCode

proc closeInput(c: Client) =
  if not c.inputClosed:
    c.inputClosed = true
    try:
      c.p.inputStream.close()
    except CatchableError:
      discard

proc writeData(c: Client, s: string): bool =
  try:
    c.p.inputStream.write(s)
    c.p.inputStream.flush()
    result = true
  except CatchableError:
    result = false

proc expectIn(c: Client, needle: string, secs: int, what: string) =
  if not c.waitFor(needle, secs):
    let saw = c.output
    discard c.waitExit(2)
    doAssert false, what & " (missing " & repr(needle) & "): " & saw

proc detachBell(c: Client, secs = 20): int =
  ## A lone BEL only detaches when it arrives in its own read: wait for
  ## the previous input to have been consumed, then send the one byte.
  sleep(500)
  discard c.writeData("\a")
  c.waitExit(secs)

proc runCmd(args: seq[string], secs = 30): tuple[output: string, exitCode: int] =
  let c = startClient(args)
  let code = c.waitExit(secs)
  (c.output, code)

proc lsHas(outp, name: string): bool =
  for line in outp.splitLines:
    if line.strip == name:
      return true
  false

proc readPid(session: string): int =
  let p = mpxDir() / (session & ".pid")
  for _ in 0 ..< 100:
    if fileExists(p):
      try:
        let v = readFile(p).strip.parseInt
        if v > 0:
          return v
      except ValueError:
        discard
    sleep(50)
  0

proc pidAlive(pid: int): bool =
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

proc waitPidFile(c: Client, path: string, secs: int): int =
  let deadline = nowMs() + int64(secs) * 1000
  while nowMs() < deadline:
    c.pump(50)
    if fileExists(path):
      try:
        let v = readFile(path).strip.parseInt
        if v > 0:
          return v
      except ValueError:
        discard
  0

proc mpxPids(): seq[int] =
  ## Image-level process snapshot used to catch leaked daemons/clients.
  let r = execCmdEx("tasklist /FI \"IMAGENAME eq mpx.exe\" /FO CSV /NH")
  for line in r.output.splitLines:
    let l = line.strip
    if l.toLowerAscii.startsWith("\"mpx.exe\""):
      let parts = l.split("\",\"")
      if parts.len >= 2:
        try:
          result.add parts[1].strip(chars = {'"'}).parseInt
        except ValueError:
          discard

proc killSession(name: string, expectKilled = true): int =
  let pid = readPid(name)
  let k = runCmd(@["kill", name], 25)
  doAssert k.exitCode == 0, "kill " & name & " failed: " & k.output
  if expectKilled and pid > 0:
    doAssert (("killed " & $pid) in k.output),
      "kill did not report daemon pid " & $pid & ": " & k.output
  if pid > 0:
    doAssert waitPidGone(pid),
      "daemon pid " & $pid & " survived kill of " & name
  for ext in [".port", ".pid", ".lock", ".err"]:
    doAssert not fileExists(mpxDir() / (name & ext)),
      name & ext & " survived kill"
  pid

if not fileExists(Bin):
  stderr.writeLine "example_windows: " & Bin & " not found"
  stderr.writeLine "run `nimble example` (which builds mpx.exe first) or " &
    "`nimble c --hints:off -o:mpx.exe src/mpx.nim` from the repo root"
  quit 1

let tag = $getCurrentProcessId()
let DefName = "exdef" & tag
let ArgName = "exarg" & tag
let DashName = "exdash" & tag
let BellName = "exbell" & tag
let TreeName = "extree" & tag
let StaleName = "exstale" & tag
let ConcName = "exconc" & tag
let RemName = "exrem" & tag
let allNames = @[DefName, ArgName, DashName, BellName, TreeName,
                 StaleName, ConcName, RemName]

let treeDir = getTempDir() / ("mpx_example_tree_" & tag)
let emptyTmp = getTempDir() / ("mpx_example_empty_" & tag)
var tempDirs = @[treeDir, emptyTmp]

# Start from a clean slate for our unique names (a previous aborted run
# can only exist if the pid was reused).
for s in allNames:
  discard runCmd(@["kill", s], 20)

let baselinePids = mpxPids()

try:
  # Default shell session: no command given, so the daemon probes
  # pwsh/powershell/COMSPEC/cmd. A shell prompt arrives, then stdin EOF
  # detaches cleanly and the session stays up.
  let def = startClient(@["new", DefName])
  expectIn(def, ">", 30, "default shell never printed a prompt")
  def.closeInput()
  let defCode = def.waitExit(20)
  doAssert defCode == 0, "default shell EOF detach failed (" & $defCode & ")"
  doAssert fileExists(mpxDir() / (DefName & ".port")),
    "default shell session did not stay up after EOF detach"
  echo "example: default shell session and stdin EOF detach verified"

  # Explicit command and arguments: cmd stays alive after echoing the mark.
  let argMark = "argmark" & tag
  let arg = startClient(@["new", ArgName, "cmd", "/k", "echo", argMark])
  expectIn(arg, argMark, 20, "explicit command args never reached cmd")
  let argCode = arg.detachBell()
  doAssert argCode == 0, "new cmd detach failed (" & $argCode & ")"
  echo "example: explicit command and args verified"

  # `--` guards the command's own dash flags from mpx: -NoProfile would
  # otherwise be parsed as an unknown mpx option.
  let dashMark = "dashmark" & tag
  let dash = startClient(@["new", DashName, "--", "powershell.exe",
                           "-NoProfile", "-Command",
                           "Write-Output " & dashMark &
                           "; Start-Sleep -Seconds 120"])
  expectIn(dash, dashMark, 30, "-- separator did not pass -NoProfile through")
  let dashCode = dash.detachBell()
  doAssert dashCode == 0, "new -- powershell detach failed (" & $dashCode & ")"
  echo "example: -- separator before command args verified"

  # Reattach snapshot, lone-BEL detach, and EOF detach: the snapshot must
  # carry output from before the detach and the session must survive both.
  let bellMark = "bellmark" & tag
  let bellSetup = startClient(@["new", BellName, "cmd", "/k", "echo", bellMark])
  expectIn(bellSetup, bellMark, 20, "attach fixture never printed its mark")
  let bellSetupCode = bellSetup.detachBell()
  doAssert bellSetupCode == 0, "bell fixture detach failed: " & $bellSetupCode

  let bell1 = startClient(@["attach", BellName])
  expectIn(bell1, bellMark, 20, "reattach snapshot missing previous output")
  let bell1Code = bell1.detachBell()
  doAssert bell1Code == 0, "attach lone-BEL detach failed (" & $bell1Code & ")"
  var lsOut = runCmd(@["ls"]).output
  doAssert lsHas(lsOut, BellName),
    "lone BEL must detach without killing the session: " & lsOut
  echo "example: attach/detach with lone BEL and snapshot on reattach verified"

  let bell2 = startClient(@["attach", BellName])
  expectIn(bell2, bellMark, 20, "second attach snapshot missing previous output")
  bell2.closeInput()
  let bell2Code = bell2.waitExit(20)
  doAssert bell2Code == 0, "stdin EOF detach failed (" & $bell2Code & ")"
  lsOut = runCmd(@["ls"]).output
  doAssert lsHas(lsOut, BellName),
    "stdin EOF must detach without killing the session: " & lsOut
  echo "example: stdin EOF detach kept the session alive verified"

  # ls lists every live session started so far.
  for s in [DefName, ArgName, DashName, BellName]:
    doAssert lsHas(lsOut, s), "ls missing " & s & ": " & lsOut
  echo "example: ls lists active sessions verified"

  # Normal kill sweep removes each session's daemon and endpoint files.
  for s in [DefName, ArgName, DashName, BellName]:
    discard killSession(s)
  echo "example: kill swept daemons and endpoint files verified"

  # kill takes the whole child tree down: the pty child sits in a job
  # object with kill-on-close, so an off-console grandchild dies too.
  createDir(treeDir)
  let childPidPath = treeDir / "child.pid"
  let grandPidPath = treeDir / "grandchild.pid"
  let grandScript = treeDir / "grand.ps1"
  let childScript = treeDir / "child.ps1"
  writeFile(grandScript,
    "$PID | Set-Content '" & grandPidPath.replace("'", "''") & "'\n" &
    "Start-Sleep 300\n")
  writeFile(childScript,
    "$PID | Set-Content '" & childPidPath.replace("'", "''") & "'\n" &
    "Start-Process -WindowStyle Hidden -FilePath powershell.exe " &
    "-ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File'," &
    "'" & grandScript.replace("'", "''") & "')\n" &
    "Start-Sleep 300\n")
  let tree = startClient(@["new", TreeName, "--", "powershell.exe",
                           "-NoProfile", "-ExecutionPolicy", "Bypass",
                           "-File", childScript])
  let childPid = waitPidFile(tree, childPidPath, 30)
  let grandPid = waitPidFile(tree, grandPidPath, 30)
  if childPid == 0 or grandPid == 0:
    discard tree.waitExit(2)
  doAssert childPid > 0 and grandPid > 0,
    "pid fixture never recorded child (" & $childPid & ") and grandchild (" &
    $grandPid & ")"
  let treeCode = tree.detachBell()
  doAssert treeCode == 0, "tree fixture detach failed (" & $treeCode & ")"
  let treeDaemonPid = readPid(TreeName)
  doAssert treeDaemonPid > 0, "tree daemon pid missing"
  doAssert pidAlive(treeDaemonPid) and pidAlive(childPid) and pidAlive(grandPid),
    "tree processes were not running before kill"
  writeFile(mpxDir() / (TreeName & ".lock"), "stale")
  let treeKill = runCmd(@["kill", TreeName], 25)
  doAssert treeKill.exitCode == 0, "kill " & TreeName & " failed: " & treeKill.output
  doAssert (("killed " & $treeDaemonPid) in treeKill.output),
    "kill did not report the daemon pid: " & treeKill.output
  doAssert waitPidGone(treeDaemonPid), "daemon survived kill"
  doAssert waitPidGone(childPid), "pty child survived kill"
  doAssert waitPidGone(grandPid), "off-console grandchild survived kill"
  for ext in [".port", ".pid", ".lock"]:
    doAssert not fileExists(mpxDir() / (TreeName & ext)),
      TreeName & ext & " survived kill"
  echo "example: kill swept daemon, child and grandchild tree verified"

  # Stale .port cleanup: a hard-killed (taskkill) daemon leaves its .port
  # and .pid files; attach fails cleanly and sweeps them.
  let staleSetup = startClient(@["new", StaleName, "cmd", "/k", "echo", "stalemark"])
  expectIn(staleSetup, "stalemark", 20, "stale fixture never printed")
  let staleSetupCode = staleSetup.detachBell()
  doAssert staleSetupCode == 0, "stale fixture detach failed: " & $staleSetupCode
  let stalePid = readPid(StaleName)
  doAssert stalePid > 0, "stale fixture daemon pid missing"
  let tk = execCmdEx("taskkill /F /PID " & $stalePid)
  doAssert "SUCCESS" in tk.output.toUpperAscii,
    "taskkill of stale fixture failed: " & tk.output
  doAssert waitPidGone(stalePid), "stale fixture daemon survived taskkill"
  doAssert fileExists(mpxDir() / (StaleName & ".port")),
    "taskkill should leave the stale .port behind"
  let staleAttach = runCmd(@["attach", StaleName], 30)
  doAssert staleAttach.exitCode != 0, "attach to a dead session must fail"
  doAssert "cleaned stale" in staleAttach.output,
    "expected stale .port cleanup message, got: " & staleAttach.output
  doAssert not fileExists(mpxDir() / (StaleName & ".port")),
    "attach should have swept the stale .port"
  doAssert not fileExists(mpxDir() / (StaleName & ".pid")),
    "attach should have swept the stale .pid"
  echo "example: stale .port cleanup verified"

  # Concurrent two clients on one session: input from either appears in
  # both, lone-BEL detaching A leaves B attached, kill ends B.
  let concMark = "concinit" & tag
  let concSetup = startClient(@["new", ConcName, "cmd", "/k", "echo", concMark])
  expectIn(concSetup, concMark, 20, "concurrent fixture never printed")
  let concSetupCode = concSetup.detachBell()
  doAssert concSetupCode == 0, "concurrent fixture detach failed"
  let cliA = startClient(@["attach", ConcName])
  let cliB = startClient(@["attach", ConcName])
  try:
    expectIn(cliA, concMark, 20, "client A snapshot missing initial output")
    expectIn(cliB, concMark, 20, "client B snapshot missing initial output")
    let markA = "fromA" & tag
    doAssert cliA.writeData("echo " & markA & "\r"),
      "could not write to client A"
    expectIn(cliA, markA, 20, "client A did not receive its own input")
    expectIn(cliB, markA, 20, "client B did not mirror client A's input")
    let markB = "fromB" & tag
    doAssert cliB.writeData("echo " & markB & "\r"),
      "could not write to client B"
    expectIn(cliB, markB, 20, "client B did not receive its own input")
    expectIn(cliA, markB, 20, "client A did not mirror client B's input")
    let aCode = cliA.detachBell()
    doAssert aCode == 0, "client A lone-BEL detach failed (" & $aCode & ")"
    let afterA = "afterA" & tag
    doAssert cliB.writeData("echo " & afterA & "\r"),
      "could not write to client B after A detached"
    expectIn(cliB, afterA, 20,
             "client B stopped receiving after client A detached")
    let concKill = runCmd(@["kill", ConcName], 25)
    doAssert concKill.exitCode == 0,
      "kill " & ConcName & " failed: " & concKill.output
    let bCode = cliB.waitExit(20)
    doAssert bCode != 0,
      "client B should end nonzero when the session is killed"
    for ext in [".port", ".pid", ".lock"]:
      doAssert not fileExists(mpxDir() / (ConcName & ext)),
        ConcName & ext & " survived kill"
  finally:
    if not cliA.closed:
      discard cliA.waitExit(2)
    if not cliB.closed:
      discard cliB.waitExit(2)
  echo "example: concurrent two clients mirrored input and detach verified"

  # Remote attach scan: the client has an empty TEMP, so no local .port
  # exists; it scans the -l base port window and finds the daemon.
  let remMark = "remotemark" & tag
  let remSetup = startClient(@["new", RemName, "-l", Listen, "cmd", "/k",
                              "echo", remMark])
  expectIn(remSetup, remMark, 20, "remote fixture never printed")
  let remSetupCode = remSetup.detachBell()
  doAssert remSetupCode == 0, "remote fixture detach failed"
  createDir(emptyTmp)
  let emptyPort = emptyTmp / "mpx" / (RemName & ".port")
  doAssert not fileExists(emptyPort),
    "empty temp should have no local .port before remote attach"
  let remoteClient = startClient(@["attach", RemName, "-l", Listen],
                                 env = @[("TEMP", emptyTmp), ("TMP", emptyTmp)])
  try:
    expectIn(remoteClient, remMark, 30,
             "remote -l attach scan did not find the session")
    doAssert not fileExists(emptyPort),
      "remote client should not have a local .port"
  finally:
    if not remoteClient.closed:
      discard remoteClient.waitExit(2)
  let remoteClient2 = startClient(@["attach", RemName, "-l", Listen],
                                  env = @[("TEMP", emptyTmp), ("TMP", emptyTmp)])
  expectIn(remoteClient2, remMark, 30,
           "second remote -l attach scan did not find the session")
  remoteClient2.closeInput()
  let remoteCode = remoteClient2.waitExit(20)
  doAssert remoteCode == 0, "remote attach EOF detach failed (" & $remoteCode & ")"
  discard killSession(RemName)
  echo "example: remote -l attach scan verified"

  # No leaked daemons: ls is clean, endpoint files are gone, and no
  # mpx.exe process beyond the pre-run baseline remains.
  let finalLs = runCmd(@["ls"]).output
  for s in allNames:
    doAssert not lsHas(finalLs, s), "session still listed in ls: " & s
    for ext in [".port", ".pid", ".lock", ".err"]:
      doAssert not fileExists(mpxDir() / (s & ext)),
        "leftover " & s & ext & " after cleanup"
  var leaked: seq[int]
  for pid in mpxPids():
    if pid notin baselinePids:
      leaked.add pid
  doAssert leaked.len == 0, "leaked mpx.exe processes: " & $leaked
  echo "example: no leaked daemons or endpoint files verified"
  echo "example: all passed"
finally:
  for c in liveClients:
    if not c.closed:
      discard c.waitExit(2)
  for s in allNames:
    discard runCmd(@["kill", s], 20)
  for d in tempDirs:
    if dirExists(d):
      removeDir(d)

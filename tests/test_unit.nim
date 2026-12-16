# Platform-neutral unit tests: run on POSIX and Windows.
#
# Run with: nimble test, which also runs the platform suites
# (tests/test1.nim on POSIX, tests/test_windows.nim on Windows).
#
# Nothing here may import std/posix or spawn a pty: those tests stay in
# tests/test1.nim. Endpoint naming goes through EndpointExt so the same
# expectations hold for .sock on POSIX and .port on Windows.

import std/[unittest, os, strutils]
import mpx/[protocol, session, log, config, cli, runtime, model]
import ttty/[terminal, grid]
when defined(windows):
  from mpx/win import initWinsock, windowsBuild, conPtyAvailable,
    ConPtyMinBuild, PassthroughMinBuild, PSEUDOCONSOLE_PASSTHROUGH_MODE
  import mpx/pty  # quoteArg lives in the Windows branch
  import std/times  # the Windows log path test pins the year in the name

when defined(windows):
  # isActive and the session probes use Winsock; WSAStartup must run
  # before the first socket call in the process.
  initWinsock()

proc tempTestDir(tag: string): string =
  ## Per-process scratch directory so runs never share session endpoints.
  getTempDir() / ("mpx_test_" & tag & "_" & $getCurrentProcessId())

# Protocol tests
suite "protocol framing":
  test "frame roundtrip":
    let payload = @[byte 0, 1, 2, 3, 250, 255]
    var buf = frameBytes(mkOutput, payload)
    check buf.len == 6 + payload.len
    check buf[0] == 2'u8                # protocol version
    check buf[1] == byte(ord(mkOutput))
    var kind: MsgKind
    var got: seq[byte]
    check takeFrame(buf, kind, got)
    check kind == mkOutput
    check got == payload
    check buf.len == 0
    check not takeFrame(buf, kind, got)

  test "empty payload roundtrip":
    var buf = frameBytes(mkDetach, [])
    check buf.len == 6
    var kind: MsgKind
    var got: seq[byte]
    check takeFrame(buf, kind, got)
    check kind == mkDetach
    check got.len == 0

  test "incomplete headers and payloads are held back":
    var full = frameBytes(mkInput, @[byte 65, 66, 67])
    var kind: MsgKind
    var got: seq[byte]
    for cut in 0 ..< full.len:
      var partial = full[0 ..< cut]
      check not takeFrame(partial, kind, got)
      check partial.len == cut  # an incomplete frame is left untouched

  test "malformed version header raises":
    var buf = frameBytes(mkInput, @[byte 1])
    buf[0] = 3'u8
    var kind: MsgKind
    var got: seq[byte]
    expect(IOError):
      discard takeFrame(buf, kind, got)

  test "oversize length header raises":
    var buf = frameBytes(mkOutput, @[byte 1])
    # 0xFFFFFFFF payload length: past the protocol's 0xFFFFFF cap
    buf[2] = 0xFF'u8
    buf[3] = 0xFF'u8
    buf[4] = 0xFF'u8
    buf[5] = 0xFF'u8
    var kind: MsgKind
    var got: seq[byte]
    expect(IOError):
      discard takeFrame(buf, kind, got)

  test "frameBytes rejects payloads past the cap":
    expect(IOError):
      discard frameBytes(mkOutput, newSeq[byte](0x1000000))

# Session path and endpoint naming
test "socketPath sits under mpxDir with the platform endpoint extension":
  let path = socketPath("test")
  check "mpx" in path
  check path.endsWith("test" & EndpointExt)
  check path == mpxDir() / "test" & EndpointExt

test "mpxDir falls back when the runtime dir is unwritable":
  let base = getTempDir()
  let blocked = base / ("mpx_blocked_runtime_" & $getCurrentProcessId())
  removeFile(blocked)
  writeFile(blocked, "not a directory")
  when defined(windows):
    # runtimeDir prefers TEMP; point it at a regular file so mpxDir has
    # to fall through to getTempDir (GetTempPath checks TMP first).
    let oldTemp = getEnv("TEMP")
    let oldTmp = getEnv("TMP")
    putEnv("TEMP", blocked)
    putEnv("TMP", base)
  else:
    let oldRuntime = getEnv("XDG_RUNTIME_DIR")
    putEnv("XDG_RUNTIME_DIR", blocked)
  try:
    let dir = mpxDir()
    check dir != blocked / "mpx"
    check dirExists(dir)
  finally:
    when defined(windows):
      putEnv("TEMP", oldTemp)
      putEnv("TMP", oldTmp)
    else:
      putEnv("XDG_RUNTIME_DIR", oldRuntime)
    removeFile(blocked)

test "cleanSessionFiles sweeps endpoint, pid, lock and err":
  let dir = tempTestDir("clean")
  removeDir(dir)
  createDir(dir / "mpx")
  when defined(windows):
    let oldTemp = getEnv("TEMP")
    putEnv("TEMP", dir)
  else:
    let oldRuntime = getEnv("XDG_RUNTIME_DIR")
    putEnv("XDG_RUNTIME_DIR", dir)
  let name = "mpxtest_" & $getCurrentProcessId()
  try:
    for ext in [EndpointExt, ".pid", ".lock", ".err"]:
      writeFile(dir / "mpx" / (name & ext), "")
    check pathPresent(dir / "mpx" / (name & EndpointExt))
    cleanSessionFiles(name)
    for ext in [EndpointExt, ".pid", ".lock", ".err"]:
      check not pathPresent(dir / "mpx" / (name & ext))
  finally:
    cleanSessionFiles(name)
    when defined(windows):
      putEnv("TEMP", oldTemp)
    else:
      putEnv("XDG_RUNTIME_DIR", oldRuntime)
    removeDir(dir)

test "resolveSession named passes through":
  check resolveSession("work") == "work"

test "defaultName is cwd basename":
  let temp = getTempDir()
  let realCwd = getCurrentDir()
  let realHome = getEnv("HOME")
  let realUserProfile = getEnv("USERPROFILE")
  putEnv("HOME", "/nonexistent_home")
  when defined(windows):
    putEnv("USERPROFILE", "/nonexistent_home")
  try:
    setCurrentDir(temp)
    check defaultName() == lastPathPart(temp)
  finally:
    setCurrentDir(realCwd)
    putEnv("HOME", realHome)
    when defined(windows):
      putEnv("USERPROFILE", realUserProfile)

# CLI tests
suite "cli":
  test "no flags means plain defaults":
    let o = parseCliArgs(@["daemon", "work"])
    check o.listen == ""
    check o.port == 0
    check not o.log
    check o.sessions == @["daemon", "work"]

  test "short and long listen":
    check parseCliArgs(@["daemon", "work", "-l", "10.0.0.4:4534"]).listen == "10.0.0.4:4534"
    check parseCliArgs(@["daemon", "work", "--listen", "10.0.0.4:4534"]).listen == "10.0.0.4:4534"
    check parseCliArgs(@["daemon", "work", "--listen=10.0.0.4:4534"]).listen == "10.0.0.4:4534"
    check parseCliArgs(@["-l", "10.0.0.4:4534", "daemon", "work"]).listen == "10.0.0.4:4534"

  test "port flag":
    check parseCliArgs(@["-p", "4534", "daemon"]).port == 4534
    check parseCliArgs(@["--port=9999", "daemon"]).port == 9999
    expect(ValueError):
      discard parseCliArgs(@["-p", "0", "daemon"])
    expect(ValueError):
      discard parseCliArgs(@["-p", "notanumber", "daemon"])

  test "log flag variants":
    check parseCliArgs(@["daemon", "--log"]).log
    check parseCliArgs(@["daemon", "--log=true"]).log
    check parseCliArgs(@["daemon", "--log=false"]).log == false
    expect(ValueError):
      discard parseCliArgs(@["daemon", "--log=maybe"])

  test "unknown flag errors":
    expect(ValueError):
      discard parseCliArgs(@["daemon", "--frobnicate"])
    expect(ValueError):
      discard parseCliArgs(@["daemon", "-x"])

  test "bare command owns the rest of argv":
    check parseCliArgs(@["3code", "-r"]).sessions == @["3code", "-r"]
    check parseCliArgs(@["sh", "-c", "echo hi"]).sessions == @["sh", "-c", "echo hi"]
    let o = parseCliArgs(@["-l", "10.0.0.4:4534", "3code", "-r"])
    check o.listen == "10.0.0.4:4534"
    check o.sessions == @["3code", "-r"]
    # With a command word, the command's flags still need `--`
    expect(ValueError):
      discard parseCliArgs(@["daemon", "3code", "-r"])

  test "double dash stops option parsing":
    # The sentinel is kept: main splits the session name from the command
    # on it (an auto name can BE an existing command).
    let o = parseCliArgs(@["daemon", "work", "--", "sh", "-c", "echo hi"])
    check o.sessions == @["daemon", "work", "--", "sh", "-c", "echo hi"]
    check not o.log and o.listen == ""
    check parseCliArgs(@["--", "-l"]).sessions == @["--", "-l"]
    check parseCliArgs(@["daemon", "-"]).sessions == @["daemon", "-"]

  test "daemon re-exec shape keeps flags before the sentinel":
    # What `new` execs: flags are options until `--`, positionals after
    let o = parseCliArgs(@["daemon", "mpx", "-l", "10.0.0.4:4534", "--", "/bin/bash"])
    check o.sessions == @["daemon", "mpx", "--", "/bin/bash"]
    check o.listen == "10.0.0.4:4534"

  test "missing value errors":
    expect(ValueError):
      discard parseCliArgs(@["daemon", "-l"])
    expect(ValueError):
      discard parseCliArgs(@["daemon", "--listen"])

  test "listen validation errors":
    expect(ValueError):
      discard parseCliArgs(@["daemon", "-l", "no-port-here"])
    expect(ValueError):
      discard parseCliArgs(@["daemon", "-l", "host:0"])
    expect(ValueError):
      discard parseCliArgs(@["daemon", "-l", "10.0.0.4:notanumber"])

  test "version and help":
    check parseCliArgs(@["--version"]).version
    check parseCliArgs(@["-v"]).version
    check parseCliArgs(@["--help"]).help
    check parseCliArgs(@["-h"]).help
    expect(ValueError):
      discard parseCliArgs(@["--version=false"])

  test "toConfig merges listen and port":
    check toConfig(parseCliArgs(@["-l", "10.0.0.4:4534"])).listen == "10.0.0.4:4534"
    check toConfig(parseCliArgs(@["-p", "4534"])).listen == "0.0.0.0:4534"
    check toConfig(parseCliArgs(@["-l", "10.0.0.4:9000", "-p", "4534"])).listen == "10.0.0.4:4534"
    check toConfig(parseCliArgs(@["--log"])).log

suite "command resolution":
  test "unambiguous prefixes":
    check matchModes("d") == @["daemon"]
    check matchModes("da") == @["daemon"]
    check matchModes("a") == @["attach"]
    check matchModes("at") == @["attach"]
    check matchModes("n") == @["new"]
    check matchModes("ne") == @["new"]
    check matchModes("l") == @["ls"]
    check matchModes("k") == @["kill"]
    check matchModes("ki") == @["kill"]

  test "full names resolve to themselves":
    for m in ["daemon", "attach", "new", "ls", "kill"]:
      check matchModes(m) == @[m]

  test "no match means the word is a new-argument, not a command":
    check matchModes("htop").len == 0
    check matchModes("work").len == 0
    check matchModes("list").len == 0

  test "empty prefix is ambiguous":
    check matchModes("").len == 5

suite "config":
  test "parseListen splits host and port":
    let (ip, port) = parseListen("10.0.0.4:4534")
    check ip.address_v4 == [byte 10, 0, 0, 4]
    check port == 4534

  test "parseListen rejects malformed values":
    expect(ValueError):
      discard parseListen("no-port-here")
    expect(ValueError):
      discard parseListen(":4534")
    expect(ValueError):
      discard parseListen("10.0.0.4:0")
    expect(ValueError):
      discard parseListen("10.0.0.4:65536")

suite "session name validation":
  proc rejects(name: string): bool =
    try:
      validateSessionName(name)
      false
    except ValueError:
      true

  test "rejects names that escape mpxDir or break endpoint files":
    for bad in ["", ".", "..", "a/b", "/abs", "../x", "x/../y",
                "a\\b", "\\abs", "C:\\x", "a\0b", "a\nb", "a\rb",
                "a\tb", "a\x1fb", "a\x7fb"]:
      check rejects(bad)
      check not isValidSessionName(bad)

  test "accepts ordinary names on every platform":
    for good in ["work", "mpx", "~", "a.b", "a-b_c", "COM1x",
                 "mixed Case", "100%", "caf\xc3\xa9"]:
      check not rejects(good)
      check isValidSessionName(good)

  test "windows-only filename rules apply only on windows":
    when defined(windows):
      for bad in ["a<b", "a>b", "a:b", "a\"b", "a|b", "a?b", "a*b",
                  "trail.", "trail ", "CON", "con", "Con", "CON.txt",
                  "con.log", "PRN", "aux", "NUL", "NUL.port", "COM1",
                  "com9", "COM1.txt", "LPT1", "lpt9", "lPt9.log",
                  "CON .txt"]:
        check rejects(bad)
        check not isValidSessionName(bad)
      for good in ["console", "COM", "COM0", "COM10", "LPT0", "nul_",
                   "a.b.c", " leading"]:
        check not rejects(good)
    else:
      for allowed in ["a<b", "a:b", "a|b", "a?b", "a*b", "trail.",
                      "trail ", "CON", "COM1", "NUL.txt", "back\"quote"]:
        check not rejects(allowed)

  test "length cap is enforced on windows only":
    let max = repeat("a", MaxSessionNameLen)
    check not rejects(max)
    when defined(windows):
      check rejects(max & "a")
      check rejects(repeat("a", 300))
    else:
      check not rejects(repeat("a", 300))

  test "resolveSession rejects invalid names before touching endpoints":
    let dir = tempTestDir("invalid")
    removeDir(dir)
    createDir(dir / "mpx")
    when defined(windows):
      let oldTemp = getEnv("TEMP")
      putEnv("TEMP", dir)
    else:
      let oldRuntime = getEnv("XDG_RUNTIME_DIR")
      putEnv("XDG_RUNTIME_DIR", dir)
    try:
      for bad in ["a/b", "..", ".", "a\\b", "nul\0x"]:
        expect(ValueError):
          discard resolveSession(bad)
      var entries = 0
      for _ in walkDir(dir / "mpx"):
        inc entries
      check entries == 0
    finally:
      when defined(windows):
        putEnv("TEMP", oldTemp)
      else:
        putEnv("XDG_RUNTIME_DIR", oldRuntime)
      removeDir(dir)

  test "defaultName falls back to mpx at a filesystem or drive root":
    let realCwd = getCurrentDir()
    let realHome = getEnv("HOME")
    let realUserProfile = getEnv("USERPROFILE")
    putEnv("HOME", "/nonexistent_home")
    when defined(windows):
      putEnv("USERPROFILE", "/nonexistent_home")
    let root =
      when defined(windows): getEnv("SystemDrive", "C:") & "\\"
      else: "/"
    try:
      setCurrentDir(root)
      check defaultName() == "mpx"
    finally:
      setCurrentDir(realCwd)
      putEnv("HOME", realHome)
      when defined(windows):
        putEnv("USERPROFILE", realUserProfile)

suite "resolveSession":
  setup:
    let dir = tempTestDir("sessions")
    removeDir(dir)
    createDir(dir / "mpx")
    when defined(windows):
      let realTemp = getEnv("TEMP")
      putEnv("TEMP", dir)
    else:
      let realRuntime = getEnv("XDG_RUNTIME_DIR")
      putEnv("XDG_RUNTIME_DIR", dir)
    let realCwd = getCurrentDir()
    let realHome = getEnv("HOME")
    let realUserProfile = getEnv("USERPROFILE")
    putEnv("HOME", "/nonexistent_home")
    when defined(windows):
      putEnv("USERPROFILE", "/nonexistent_home")
    setCurrentDir(dir)
    let base = lastPathPart(dir)

  teardown:
    setCurrentDir(realCwd)
    putEnv("HOME", realHome)
    when defined(windows):
      putEnv("USERPROFILE", realUserProfile)
      putEnv("TEMP", realTemp)
    else:
      putEnv("XDG_RUNTIME_DIR", realRuntime)
    removeDir(dir)

  test "empty name defaults to cwd basename":
    check resolveSession("") == base

  test "counter deconflicts":
    check resolveSession("") == base
    writeFile(dir / "mpx" / (base & EndpointExt), "")
    check resolveSession("") == (base & "0")
    writeFile(dir / "mpx" / ((base & "0") & EndpointExt), "")
    check resolveSession("") == (base & "1")

  test "unrelated session does not affect numbering":
    writeFile(dir / "mpx" / ("foo" & EndpointExt), "")
    check resolveSession("") == base

  test "homedir defaults to ~":
    let fakeHome = getTempDir() / ("mpx_test_home_" & $getCurrentProcessId())
    removeDir(fakeHome)
    createDir(fakeHome)
    try:
      setCurrentDir(fakeHome)
      putEnv("HOME", fakeHome)
      when defined(windows):
        putEnv("USERPROFILE", fakeHome)
      check defaultName() == "~"
    finally:
      setCurrentDir(dir)
      removeDir(fakeHome)

suite "logging":
  test "disabled by default":
    let dir = tempTestDir("log_off")
    removeDir(dir)
    let oldXdg = getEnv("XDG_DATA_HOME")
    let oldLocalAppData = getEnv("LOCALAPPDATA")
    putEnv("XDG_DATA_HOME", dir)
    when defined(windows):
      putEnv("LOCALAPPDATA", dir)
    try:
      let l = initLogger()
      l.info "hello log"
      l.close()
      check not dirExists(dir / "mpx")
    finally:
      putEnv("XDG_DATA_HOME", oldXdg)
      when defined(windows):
        putEnv("LOCALAPPDATA", oldLocalAppData)
      removeDir(dir)

  test "enabled via initLogger(true)":
    let dir = tempTestDir("log_on")
    removeDir(dir)
    let oldXdg = getEnv("XDG_DATA_HOME")
    let oldLocalAppData = getEnv("LOCALAPPDATA")
    putEnv("XDG_DATA_HOME", dir)
    when defined(windows):
      putEnv("LOCALAPPDATA", dir)
    try:
      check logFilePath().startsWith(dir)
      let l = initLogger(true)
      l.info "hello log"
      l.close()
      check fileExists(l.path)
      check l.path.startsWith(dir)
      check "hello log" in readFile(l.path)
    finally:
      putEnv("XDG_DATA_HOME", oldXdg)
      when defined(windows):
        putEnv("LOCALAPPDATA", oldLocalAppData)
      removeDir(dir)

  when defined(windows):
    test "windows log file is LOCALAPPDATA/mpx/mpx-YYYY.log":
      let dir = tempTestDir("log_locallow")
      removeDir(dir)
      let oldLocal = getEnv("LOCALAPPDATA")
      let oldAppData = getEnv("APPDATA")
      let oldHome = getEnv("USERPROFILE")
      putEnv("LOCALAPPDATA", dir)
      try:
        let expected = dir / "mpx" / ("mpx-" & now().format("yyyy") & ".log")
        check logFilePath() == expected
        let l = initLogger(true)
        l.info "hello windows log"
        l.close()
        check l.path == expected
        check fileExists(expected)
        check "hello windows log" in readFile(expected)
      finally:
        putEnv("LOCALAPPDATA", oldLocal)
        putEnv("APPDATA", oldAppData)
        putEnv("USERPROFILE", oldHome)
        removeDir(dir)

    test "windows log path falls back to APPDATA then home":
      let dir = tempTestDir("log_fallback")
      removeDir(dir)
      let oldLocal = getEnv("LOCALAPPDATA")
      let oldAppData = getEnv("APPDATA")
      let oldHome = getEnv("USERPROFILE")
      try:
        putEnv("LOCALAPPDATA", "")
        putEnv("APPDATA", dir)
        check logFilePath().startsWith(dir / "mpx")
        putEnv("APPDATA", "")
        putEnv("USERPROFILE", dir)
        check logFilePath() == dir / "AppData" / "Local" / "mpx" /
                                ("mpx-" & now().format("yyyy") & ".log")
      finally:
        putEnv("LOCALAPPDATA", oldLocal)
        putEnv("APPDATA", oldAppData)
        putEnv("USERPROFILE", oldHome)
        removeDir(dir)

when defined(windows):
  suite "windows capabilities":
    test "build query reaches the ConPTY floor":
      let build = windowsBuild()
      check build >= ConPtyMinBuild
      check conPtyAvailable()
      check PSEUDOCONSOLE_PASSTHROUGH_MODE == 8'i32
      check PassthroughMinBuild >= ConPtyMinBuild

test "requireSession rejects empty and invalid":
  expect(ValueError):
    discard requireSession("")
  expect(ValueError):
    discard requireSession("a/b")
  expect(ValueError):
    discard requireSession("..")
  check requireSession("x") == "x"

test "isActive false for a missing session":
  let dir = tempTestDir("isactive")
  removeDir(dir)
  createDir(dir)
  when defined(windows):
    let oldTemp = getEnv("TEMP")
    putEnv("TEMP", dir)
  else:
    let oldRuntime = getEnv("XDG_RUNTIME_DIR")
    putEnv("XDG_RUNTIME_DIR", dir)
  let name = "missing_" & $getCurrentProcessId()
  try:
    check not isActive(name)
  finally:
    cleanSessionFiles(name)
    when defined(windows):
      putEnv("TEMP", oldTemp)
    else:
      putEnv("XDG_RUNTIME_DIR", oldRuntime)
    removeDir(dir)

when defined(windows):
  test "daemonEndpoint reads host:port and legacy plain ports":
    let dir = tempTestDir("endpoint")
    removeDir(dir)
    createDir(dir)
    let oldTemp = getEnv("TEMP")
    putEnv("TEMP", dir)
    let name = "ep_" & $getCurrentProcessId()
    try:
      let path = socketPath(name)
      writeFile(path, "10.0.0.5:4534")
      check daemonEndpoint(name) == ("10.0.0.5", 4534)
      check daemonPort(name) == 4534
      writeFile(path, "0.0.0.0:4535\n")
      check daemonEndpoint(name) == ("0.0.0.0", 4535)
      check localHost("0.0.0.0") == "127.0.0.1"
      check localHost("10.0.0.5") == "10.0.0.5"
      writeFile(path, "4534")  # legacy plain-integer file
      check daemonEndpoint(name) == ("127.0.0.1", 4534)
      writeFile(path, "garbage")
      check daemonEndpoint(name) == ("", 0)
      writeFile(path, "127.0.0.1:0")
      check daemonEndpoint(name) == ("", 0)
      writeFile(path, "not-an-ip:4534")
      check daemonEndpoint(name) == ("", 0)
      removeFile(path)
      check daemonEndpoint(name) == ("", 0)
    finally:
      cleanSessionFiles(name)
      putEnv("TEMP", oldTemp)
      removeDir(dir)

  test "quoteArg matches CommandLineToArgvW rules":
    # Exact outputs of the Win32 argv inverse: each value is the command
    # line fragment CreateProcessW carries for one argv element, so
    # CommandLineToArgvW parses it back to the original element.
    check quoteArg("") == "\"\""  # empty -> ""
    check quoteArg("plain") == "plain"
    check quoteArg("a b") == "\"a b\""
    check quoteArg("a\tb") == "\"a\tb\""
    check quoteArg("a\"b") == "\"a\\\"b\""  # a"b -> "a\"b"
    check quoteArg("a\\") == "a\\"
    check quoteArg("a\\\"b") == "\"a\\\\\\\"b\""  # a\"b -> "a\\\"b"
    check quoteArg("a\\\\") == "a\\\\"
    check quoteArg("a b\\") == "\"a b\\\\\""  # trailing \ doubled
    check quoteArg("a b\\\\") == "\"a b\\\\\\\\\""
    check quoteArg("a\\b c") == "\"a\\b c\""  # inner \ untouched
    # h\xc3\xa9llo \u65e5\u672c\u8a9e: unicode with a space, and bare
    check quoteArg("h\xc3\xa9llo \xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e") ==
      "\"h\xc3\xa9llo \xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\""
    check quoteArg("\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e") ==
      "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e"

  test "defaultShell probes shells then falls back to COMSPEC":
    # The probe order is pwsh.exe, powershell.exe, COMSPEC, cmd.exe. An
    # empty PATH hides the two powershells, so COMSPEC is what answers.
    let oldPath = getEnv("PATH")
    let oldComspec = getEnv("COMSPEC")
    let cmdExe = findExe("cmd.exe")
    let dir = tempTestDir("shell")
    removeDir(dir)
    createDir(dir)
    try:
      putEnv("PATH", "")
      putEnv("COMSPEC", cmdExe)
      check defaultShell() == cmdExe
      # A COMSPEC that does not exist is no help; cmd.exe is the floor.
      putEnv("COMSPEC", dir / "nosuchshell.exe")
      check defaultShell() == "cmd.exe"
      putEnv("COMSPEC", "")
      check defaultShell() == "cmd.exe"
      # powershell.exe on PATH still wins over COMSPEC.
      writeFile(dir / "powershell.exe", "")
      putEnv("PATH", dir)
      putEnv("COMSPEC", cmdExe)
      check defaultShell() == dir / "powershell.exe"
      # pwsh.exe wins over powershell.exe when both are there.
      writeFile(dir / "pwsh.exe", "")
      check defaultShell() == dir / "pwsh.exe"
    finally:
      putEnv("PATH", oldPath)
      putEnv("COMSPEC", oldComspec)
      removeDir(dir)

test "suspend and resume frames round-trip":
  var buf: seq[byte]
  buf.add frameBytes(mkSuspend, [])
  buf.add frameBytes(mkResume, [])
  var kind: MsgKind
  var payload: seq[byte]
  check takeFrame(buf, kind, payload) and kind == mkSuspend and payload.len == 0
  check takeFrame(buf, kind, payload) and kind == mkResume and payload.len == 0
  check not takeFrame(buf, kind, payload)

# Snapshot tests (now in ttty)
test "renderAnsi empty":
  let term = newTerminal(80, 24, 0)
  let snap = term.grid.renderAnsi(80, 24)
  check snap.startsWith("\x1b[2J\x1b[H")
  check snap.endsWith("\x1b[0m")

test "renderAnsi with content":
  let term = newTerminal(80, 24, 0)
  term.write("hello")
  let snap = term.grid.renderAnsi(80, 24)
  check "hello" in snap

test "grid resize":
  let term = newTerminal(80, 24, 0)
  term.write("hello")
  term.grid.resize(40, 10)
  check term.grid.width == 40
  check term.grid.height == 10
  let snap = term.grid.renderAnsi(40, 10)
  check "hello" in snap

suite "attach model":
  test "screen-relative rows land on the visible screen after scrolling":
    # Shell output past one screen, then a full repaint the way ConPTY
    # sends one (ESC[H plus every screen row): the repaint belongs on the
    # visible screen. Left in ttty's scrollback it scrolled the modelled
    # screen away and an attach got stale rows plus a cursor in the wrong
    # cell.
    var m = newModel(80, 10, 1000)
    for i in 1 .. 30:
      m.feed("LINE" & $i & "\r\n")
    m.feed("\x1b[2J\x1b[HROW1\r\nROW2\r\nROW3\r\nROW4\r\nROW5\r\n" &
           "ROW6\r\nROW7\r\nROW8\r\nROW9\r\nROW10")
    let g = m.term.grid
    check g.rows.len == 10
    check g.rowText(0) == "ROW1"
    check g.rowText(9) == "ROW10"
    check m.history.len > 0        # the scrolled-off rows are kept
    check m.history[0] == "LINE1"
    let snap = m.renderSnapshot()
    check snap.startsWith("LINE1\r\n")  # history replays first, as text
    check snap.endsWith("\x1b[10;6H")    # cursor on the last screen row

  test "a resize repaint replaces the screen and keeps the scrollback":
    var m = newModel(80, 10, 1000)
    for i in 1 .. 12:
      m.feed("LINE" & $i & "\r\n")
    m.resize(80, 6)
    # ConPTY's repaint after ResizePseudoConsole: cursor hidden, home, one
    # ESC[K-terminated row per screen row, then the cursor placement.
    var repaint = "\x1b[?25l\x1b[H"
    for i in 1 .. 6:
      repaint.add "R" & $i & "\x1b[K\r\n"
    repaint.setLen(repaint.len - 2)  # the last row has no CRLF
    repaint.add "\x1b[6;3H\x1b[?25h"
    m.feed(repaint)
    let g = m.term.grid
    check g.rows.len == 6
    check g.rowText(0) == "R1"
    check g.rowText(5) == "R6"
    check g.row == 5
    check g.col == 2
    check "LINE1" in m.history

  test "escape sequences split across chunks are held, not printed":
    var m = newModel(80, 4, 100)
    m.feed("one\r\ntw")
    m.feed("o\x1b[2")   # a cursor-position sequence cut in half
    m.feed(";3HXY")
    check m.term.grid.rowText(1) == "twXY"

  test "alt-screen rows never become history":
    var m = newModel(80, 4, 100)
    m.feed("shell\r\n")
    m.feed("\x1b[?1049h")
    for i in 1 .. 10:
      m.feed("ALT" & $i & "\r\n")
    m.feed("\x1b[?1049l")
    check m.history.len == 0
    check m.term.grid.rowText(0) == "shell"

## Where mpx keeps its sockets and locks.
##
## XDG_RUNTIME_DIR when set (systemd convention), else TMPDIR, else the
## platform default: /tmp everywhere except Termux/Android, where /tmp
## exists but is not writable by apps and the Termux prefix tmp is the
## right place.
##
## On Windows: %TEMP%, else %LOCALAPPDATA%\Temp.
##
## Termux detection is runtime, not compile-time: Termux's own Nim
## identifies as plain linux, and the termux-docker CI container exports
## $PREFIX but not $TERMUX_VERSION. A $PREFIX ending in
## com.termux/files/usr is true in both.

import std/os
when not defined(windows):
  import std/[posix, strutils]

proc isTermux*(): bool =
  when defined(android):
    result = true
  elif defined(windows) or defined(macosx):
    result = false
  else:
    let prefix = getEnv("PREFIX")
    result = prefix.len > 0 and prefix.endsWith("com.termux/files/usr")

proc runtimeDir*(): string =
  when defined(windows):
    result = getEnv("TEMP")
    if result.len == 0:
      let appdata = getEnv("LOCALAPPDATA")
      if appdata.len > 0:
        result = appdata / "Temp"
    if result.len == 0:
      result = "."
  else:
    result = getEnv("XDG_RUNTIME_DIR")
    if result.len == 0:
      result = getEnv("TMPDIR")
    if result.len == 0:
      if isTermux():
        result = getEnv("PREFIX", "/data/data/com.termux/files/usr") / "tmp"
      else:
        result = "/tmp"

proc makeWritable(dir: string): bool =
  try:
    createDir(dir)
  except CatchableError:
    return false
  when defined(windows):
    try:
      let probe = dir / (".probe-" & $getCurrentProcessId())
      writeFile(probe, "")
      removeFile(probe)
      true
    except CatchableError:
      false
  else:
    access(dir.cstring, W_OK) == 0

proc mpxDir*(): string =
  ## Prefer the conventional runtime dir, but fall back to a writable temp
  ## dir: sandboxed terminals and containers often export XDG_RUNTIME_DIR
  ## that the process cannot actually write, which used to crash every
  ## command with an unhandled Permission denied before it did any I/O.
  var candidates = @[runtimeDir()]
  when defined(windows):
    candidates.add getTempDir()
  else:
    let tmp = getEnv("TMPDIR")
    if tmp.len > 0:
      candidates.add tmp
    candidates.add getTempDir()
    candidates.add "/tmp"
  for base in candidates:
    if base.len == 0:
      continue
    let dir = base / "mpx"
    if makeWritable(dir):
      return dir
  result = runtimeDir() / "mpx"
  createDir(result)
## Logging for mpx.
##
## Off by default. Enable with `log = true` in the config file: appends to
## `%LOCALAPPDATA%\mpx\mpx-YYYY.log` on Windows and
## `$XDG_DATA_HOME/mpx/mpx-YYYY.log` (or `~/.local/share/mpx/...`) elsewhere.

import std/[os, times]

type
  Logger* = ref object
    file: File    # nil when disabled
    path*: string

proc logFilePath*(): string =
  var base: string
  when defined(windows):
    base = getEnv("LOCALAPPDATA")
    if base.len == 0:
      base = getEnv("APPDATA")
    if base.len == 0:
      base = getHomeDir() / "AppData" / "Local"
  else:
    base = getEnv("XDG_DATA_HOME", getHomeDir() / ".local" / "share")
  base / "mpx" / "mpx-" & now().format("yyyy") & ".log"

proc initLogger*(enabled = false): Logger =
  result = Logger()
  if not enabled:
    return
  let path = logFilePath()
  try:
    createDir(path.parentDir)
    result.file = open(path, fmAppend)
    result.path = path
  except CatchableError:
    result.file = nil

proc close*(l: Logger) =
  if l == nil or l.file == nil: return
  try: l.file.close()
  except CatchableError: discard
  l.file = nil

proc info*(l: Logger, msg: string) =
  if l == nil or l.file == nil: return
  try:
    l.file.writeLine now().format("yyyy-MM-dd'T'HH:mm:ss") & " " & msg
    l.file.flushFile()
  except CatchableError:
    discard

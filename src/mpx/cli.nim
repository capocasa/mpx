## Command line parsing for mpx.
##
## Flags may appear anywhere before the first non-command positional
## (`mpx -l 10.0.0.4:4534 daemon work` and `mpx daemon work -l 10.0.0.4:4534`
## mean the same). A word that matches no command means mpx was handed a
## bare command: the rest of argv is that command's own args, dashes and
## all (`mpx 3code -r` runs `3code -r`). From there on, anything
## dash-prefixed must be a known flag: unknown flags are an error, never a
## guess. Values live in the next argument or after `=`, so a value that
## itself starts with '-' must use the `=` form.

import std/strutils
import mpx/config

const
  UsageHint* = "usage: mpx --help"

  ListenFlags* = ["l", "listen"]
  PortFlags* = ["p", "port"]
  LogFlags* = ["log"]
  VersionFlags* = ["v", "version"]
  HelpFlags* = ["h", "help"]

  # Command words, matched by unambiguous prefix in main
  Modes* = ["daemon", "attach", "new", "ls", "kill"]

  # Where --log writes: a Windows data dir on Windows, XDG on POSIX.
  LogPathDocs = when defined(windows):
      "%LOCALAPPDATA%\\mpx\\mpx-YYYY.log"
    else:
      "$XDG_DATA_HOME/mpx/mpx-YYYY.log (or ~/.local/share/mpx/...)"

  # On Windows the daemon is on loopback TCP already, so -l moves the
  # listener rather than turning TCP on.
  ListenDocs = when defined(windows):
      "listen on TCP (default 127.0.0.1:4534); base port: each session takes the next free one"
    else:
      "also listen on TCP; base port: each session takes the next free one"

  FlagDocs* = [
    ("  -l, --listen <host:port>", ListenDocs),
    ("  -p, --port <port>", "TCP base port, overrides the port in --listen"),
    ("      --log", "append to " & LogPathDocs),
    ("  -v, --version", "show version"),
    ("  -h, --help", "show this help"),
  ]

proc matchModes*(arg: string): seq[string] =
  ## Every command arg is a prefix of. One match means arg selects that
  ## command; none means arg is not a command at all (main treats it as a
  ## `new` argument); more than one is ambiguous.
  for m in Modes:
    if m.startsWith(arg):
      result.add(m)

type
  Opts* = object
    listen*: string        # "host:port", "" for unix socket only
    port*: int             # explicit TCP base port, 0 when not given
    log*: bool
    version*: bool
    help*: bool
    sessions*: seq[string] # positionals: mode, session name, command

proc fail(msg: string): ref ValueError =
  newException(ValueError, msg)

proc parseBool(flag, value: string): bool =
  case value.toLowerAscii
  of "1", "true", "yes", "on": result = true
  of "0", "false", "no", "off": result = false
  else: raise fail(flag & " expects true/false, got: " & value)

proc parsePort(flag, value: string): int =
  try:
    result = parseInt(value)
  except ValueError:
    raise fail(flag & " expects a port number, got: " & value)
  if result < 1 or result > 65535:
    raise fail(flag & " out of range (1..65535): " & value)

proc parseCliArgs*(args: seq[string]): Opts =
  ## Parse argv (without argv[0]). Raises ValueError on anything wrong.
  ## A bare `--` ends option parsing: the rest are positionals, so a
  ## command's own flags (`mpx daemon work -- sh -c '...`) survive.
  var i = 0
  var noMoreOpts = false
  while i < args.len:
    let arg = args[i]
    var
      name = ""
      inlineValue = ""
      hasInline = false
    if noMoreOpts:
      result.sessions.add arg
      inc i
      continue
    if arg == "--":
      # Kept in sessions on purpose: main splits the session name from
      # the command on it (an auto name can BE an existing command, so
      # the name-vs-command guess must not run past it).
      noMoreOpts = true
      result.sessions.add arg
      inc i
      continue
    if arg.startsWith("--") and arg.len > 2:
      let body = arg[2 ..^ 1]
      let eq = body.find('=')
      if eq >= 0:
        name = body[0 ..< eq]
        inlineValue = body[eq + 1 ..^ 1]
        hasInline = true
      else:
        name = body
    elif arg.startsWith('-') and arg.len > 1:
      let body = arg[1 ..^ 1]
      let eq = body.find('=')
      if eq >= 0:
        name = body[0 ..< eq]
        inlineValue = body[eq + 1 ..^ 1]
        hasInline = true
      else:
        name = body
    else:
      # First positional and not a command word: argv from here on is a
      # bare command and its own flags, not mpx's.
      if result.sessions.len == 0 and matchModes(arg).len == 0:
        for j in i ..< args.len:
          result.sessions.add args[j]
        break
      result.sessions.add arg
      inc i
      continue

    if name.len == 0:
      raise fail("invalid option: " & arg)
    let dashed = if arg.startsWith("--"): "--" & name else: "-" & name

    if name in ListenFlags:
      var v = ""
      if hasInline:
        v = inlineValue
      elif i + 1 < args.len and not args[i + 1].startsWith('-'):
        inc i
        v = args[i]
      else:
        raise fail(dashed & " expects a value (use " & dashed & "=<value> if the value starts with '-')")
      try:
        discard parseListen(v)
      except ValueError:
        raise fail("invalid " & dashed & " value: " & getCurrentExceptionMsg())
      result.listen = v
    elif name in PortFlags:
      var v = ""
      if hasInline:
        v = inlineValue
      elif i + 1 < args.len and not args[i + 1].startsWith('-'):
        inc i
        v = args[i]
      else:
        raise fail(dashed & " expects a value (use " & dashed & "=<value> if the value starts with '-')")
      result.port = parsePort(dashed, v)
    elif name in LogFlags:
      if hasInline:
        result.log = parseBool(dashed, inlineValue)
      else:
        result.log = true
    elif name in VersionFlags:
      if hasInline:
        raise fail(dashed & " does not take a value")
      result.version = true
    elif name in HelpFlags:
      if hasInline:
        raise fail(dashed & " does not take a value")
      result.help = true
    else:
      raise fail("unknown option: " & arg & ". " & UsageHint)
    inc i

proc toConfig*(o: Opts): Config =
  ## Merge --listen and --port into what daemon and client consume.
  result.log = o.log
  if o.listen.len == 0 and o.port != 0:
    result.listen = "0.0.0.0:" & $o.port
  elif o.listen.len > 0 and o.port != 0:
    result.listen = o.listen.rsplit(':', 1)[0] & ":" & $o.port
  else:
    result.listen = o.listen

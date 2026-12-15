import std/[os, strutils, sequtils]
import mpx/[daemon, client, protocol, session, cli, runtime, pty]

when defined(windows):
  import mpx/win
else:
  import std/posix

const
  Version = staticRead("../mpx.nimble").splitLines.filterIt(it.startsWith("version"))[0].split('=')[1].strip().strip(chars={' ', '"'})

  UsageText = """
Usage:
  mpx [options] [session] [cmd]        # default action: session in background + attach
  mpx [options] daemon [session] [cmd]  # start daemon in foreground (name defaults to dir basename, ~ in homedir)
  mpx [options] attach [session]       # attach to a session (default: oldest)
  mpx ls                               # list sessions
  mpx kill <session>                   # kill the daemon and remove its session files

Any unambiguous command prefix works: mpx d, mpx at, mpx ne, mpx l, mpx ki.
Ctrl-G detaches. `--` ends option parsing; the rest belongs to the command.

Options:
"""

proc help() =
  echo(UsageText)
  for (flag, text) in FlagDocs:
    echo flag
    if text.len > 0:
      echo "      " & text
  quit(0)

proc die*(msg: string) =
  stderr.writeLine "mpx: " & msg
  quit(1)

proc errPath(sessionName: string): string =
  ## Where a daemon that failed to start leaves the reason: its stderr is
  ## detached (or /dev/null on posix), so `new` has nowhere else to read it.
  socketPath(sessionName).changeFileExt(".err")

proc takeStartError(sessionName: string): string =
  ## Consume the daemon's startup error file, if this start left one.
  let p = errPath(sessionName)
  if not fileExists(p):
    return ""
  try:
    result = readFile(p).strip()
  except CatchableError:
    result = ""
  try:
    removeFile(p)
  except OSError:
    discard

proc cleanStale(sessionName: string) =
  var stale = false
  for ext in [EndpointExt, ".lock", ".pid", ".err"]:
    if pathPresent(socketPath(sessionName).changeFileExt(ext)):
      stale = true
      break
  cleanSessionFiles(sessionName)
  die((if stale: "cleaned stale socket, no daemon for session: " else: "no such session: ") & sessionName)

proc main() =
  when defined(windows):
    initWinsock()
  var opts: Opts
  try:
    opts = parseCliArgs(commandLineParams())
  except ValueError:
    die(getCurrentExceptionMsg())

  if opts.help:
    help()
  if opts.version:
    echo "mpx " & Version
    quit(0)

  # Commands resolve by unambiguous prefix. A word that matches no
  # command at all starts a `new` with the word as its first argument,
  # so `mpx htop` runs htop in a session and bare `mpx` starts a shell.
  var mode = "new"
  var rest: seq[string]
  var hadMode = false  # a mode word led argv: `--` may split name from command
  if opts.sessions.len > 0:
    let matches = matchModes(opts.sessions[0])
    if matches.len == 1:
      mode = matches[0]
      rest = opts.sessions[1 ..^ 1]
      hadMode = true
    elif matches.len > 1:
      die("ambiguous command: " & opts.sessions[0] & " (" & matches.join(", ") & "). " & UsageHint)
    else:
      rest = opts.sessions

  var sessionName = if rest.len > 0: rest[0] else: ""
  var cmd = if rest.len > 1: rest[1] else: defaultShell()
  var cmdArgs: seq[string]
  var directCmd = false  # argv named a program: no shell in the session,
                         # so the client owns Ctrl-Z for the launching shell

  case mode
  of "daemon", "new":
    # A `--` after the mode word names the session explicitly: everything
    # past it is the command and its own args. The daemon re-exec always
    # uses this form, because the auto name can BE an existing command
    # (a session named `mpx` started inside the mpx repo, `3code` in
    # 3code's) and the name-vs-command guess below must not re-run inside
    # the daemon: it would run mpx itself in the pty, bind a counter
    # name, and leave the waiting client to time out on a session that
    # never appeared.
    let dd = rest.find("--")
    if hadMode and dd >= 0 and dd <= 1:
      sessionName = if dd == 1: rest[0] else: ""
      if dd + 1 < rest.len:
        cmd = rest[dd + 1]
        cmdArgs = rest[(dd + 2) ..^ 1]
        directCmd = true
      else:
        cmd = defaultShell()
        cmdArgs = @[]
        directCmd = false
    else:
      # Disambiguate: one argument that is an existing command is the
      # command, not a session name. `mpx new htop` runs htop in an
      # auto-numbered session. Everything after the command rides along
      # as its arguments: `mpx new sleep 30` execs `sleep 30`, not a bare
      # `sleep` that dies at once.
      var tail = rest
      if dd >= 2:
        tail.delete(dd)  # the separator is syntax, not part of the command
      if sessionName.len > 0 and findExe(sessionName).len > 0:
        cmd = sessionName
        cmdArgs = if tail.len > 1: tail[1 ..^ 1] else: @[]
        sessionName = ""
        directCmd = true
      else:
        cmdArgs = if tail.len > 2: tail[2 ..^ 1] else: @[]
        directCmd = rest.len > 1  # `daemon name cmd args...` names a command
    try:
      sessionName = resolveSession(sessionName)
    except ValueError:
      die(getCurrentExceptionMsg())
  of "attach", "kill":
    if sessionName.len == 0:
      if mode == "attach":
        sessionName = oldestSession()
        if sessionName.len == 0:
          die("attach: no active sessions")
      else:
        die("kill: session name required")
    # Validation runs before any endpoint lookup or sweep: a bad name
    # must never build a path outside mpxDir.
    try:
      sessionName = requireSession(sessionName)
    except ValueError:
      die(getCurrentExceptionMsg())
  of "ls":
    discard
  else:
    die("unknown command: " & mode & ". " & UsageHint)

  let cfg = toConfig(opts)

  case mode
  of "daemon":
    try:
      # Endpoint before pty: the socket is the daemon's only interface,
      # and a client that connects while openPty is still spawning the
      # program waits in the listen backlog instead of behind the spawn.
      let endpoint = bindEndpoint(sessionName, cfg)
      runDaemon(sessionName, cmd & (if cmdArgs.len > 0: " " & cmdArgs.join(" ") else: ""),
                cfg, endpoint, newSession(sessionName, cmd, cmdArgs, directCmd))
    except CatchableError:
      let msg = getCurrentExceptionMsg()
      # Whatever runDaemon managed to claim (lock, port, pid) is
      # garbage now; a name must not stay burned because a daemon died
      # before its cleanup path ran.
      cleanSessionFiles(sessionName)
      # Then leave the reason for the `new` that spawned us, which has
      # no other channel: its daemon's stderr goes nowhere. Written
      # after the sweep because the sweep covers .err too.
      try:
        writeFile(errPath(sessionName), msg & "\n")
      except CatchableError:
        discard
      die(msg)
  of "attach":
    try:
      runClient(sessionName, cfg)
    except CatchableError:
      # A SIGKILLed or crashed daemon leaves socket/pid/lock behind;
      # connecting then fails with ECONNREFUSED. Clean the leftovers so
      # the error names the session, not the socket path.
      if not isActive(sessionName):
        cleanStale(sessionName)  # dies: cleaned stale socket / no such session
      die(getCurrentExceptionMsg())
  of "new":
    if isActive(sessionName):
      stderr.writeLine "mpx: reusing active session " & sessionName
    else:
      # Re-exec as daemon: preserves argv[0] for kill-by-matching and
      # avoids forked-thread issues in the client
      let exe = getAppFilename()
      # `--` pins the name: the auto name can BE an existing command,
      # and the daemon re-guessing name-vs-command runs mpx in the pty.
      # Flags ride before it: after `--` everything is a positional.
      # A shell session ends at `--` with nothing after it: a materialized
      # default shell would read back as a command session, and Ctrl-Z
      # would stop mpx itself instead of the shell's job.
      var args = @[exe, "daemon", sessionName]
      if cfg.listen.len > 0:
        args.add(["-l", cfg.listen])
      if opts.port != 0:
        args.add(["-p", $opts.port])
      if opts.log:
        args.add("--log")
      args.add("--")
      if directCmd:
        args.add(cmd)
        args.add(cmdArgs)
      # A leftover from an earlier failed start would be read back as
      # this daemon's reason; the readiness wait below assumes any .err
      # it finds belongs to the daemon it just spawned.
      let staleErr = errPath(sessionName)
      if fileExists(staleErr):
        try:
          removeFile(staleErr)
        except OSError:
          discard
      when defined(windows):
        # Same detachment the posix fork path earns with setsid: no
        # console at all, free of any job the spawning terminal put us
        # in, its own group so a Ctrl-C in the client cannot reach it.
        var si = STARTUPINFO()
        si.cb = int32(sizeof(STARTUPINFO))
        var pi = PROCESS_INFORMATION()
        let cmdline = newWideCString(args.mapIt(quoteArg(it)).join(" "))
        var flags = DETACHED_PROCESS or CREATE_BREAKAWAY_FROM_JOB or
                    CREATE_NEW_PROCESS_GROUP
        if createProcessW(newWideCString(exe), cmdline,
                          nil, nil, 0, flags, nil, nil, si, pi) == 0:
          # A job that denies breakaway (CI runners put steps in one)
          # fails the combined call; without the flag the daemon is
          # still console-free and in its own group, just not out of
          # the job.
          flags = flags and not CREATE_BREAKAWAY_FROM_JOB
          if createProcessW(newWideCString(exe), cmdline,
                            nil, nil, 0, flags, nil, nil, si, pi) == 0:
            # Neither spawn worked: release the lock resolveSession claimed
            # so the name is not burned against every future auto-name.
            let err = getLastError()
            cleanSessionFiles(sessionName)
            die("CreateProcessW failed for daemon: " & $err)
        discard closeHandle(pi.hThread)
        # The daemon runs in the foreground forever; wait for its port
        # file, not for the process. A signaled handle catches an early
        # exit (bad cmd, bind failure) so it surfaces instead of hanging
        # until the timeout.
        # Readiness backoff: a healthy daemon binds in a few ms, so poll
        # finely at first (a fixed 50ms tick parked every cold start on a
        # full tick), then back off so a wedged start cannot spin the CPU
        # for the whole 5s window.
        var ready = false
        var waitMs = 2
        var waitedMs = 0
        while waitedMs < 5000:
          if isActive(sessionName):
            ready = true
            break
          if waitForSingleObject(pi.hProcess, 0) == WAIT_OBJECT_0:
            break
          sleep(waitMs)
          inc waitedMs, waitMs
          waitMs = min(waitMs * 2, 50)
        discard closeHandle(pi.hProcess)
        if not ready:
          # The daemon died on its way up (bad command, bind failure,
          # ConPTY failure) and its stderr is detached: the message is
          # in <endpoint>.err, written by its own error path.
          let detail = takeStartError(sessionName)
          # The claimed name would otherwise be skipped by every future
          # auto-naming pass: resolveSession honors the lock file.
          cleanSessionFiles(sessionName)
          die("daemon failed to start: " & sessionName &
              (if detail.len > 0: ": " & detail else: ""))
      else:
        let pid = fork()
        if pid == 0:
          # Detach from the client's session: the daemon must survive the
          # terminal closing (SIGHUP to the foreground process group)
          discard setsid()
          # And from its fds: a daemon holding the spawning terminal or a
          # script's pipes open keeps ssh logouts and pipe readers waiting.
          # The socket is the daemon's only interface.
          let nfd = posix.open("/dev/null", O_RDWR)
          if nfd >= 0:
            discard dup2(nfd, 0)
            discard dup2(nfd, 1)
            discard dup2(nfd, 2)
            if nfd > 2:
              discard posix.close(nfd)
          for i in 3 .. 1023:
            discard posix.close(cint(i))
          discard execv(exe.cstring, allocCStringArray(args))
          die("exec failed: " & exe)
        # The daemon runs in the foreground forever; wait for its socket,
        # not for the process. WNOHANG catches an early exit (bad cmd, bind
        # failure) so it surfaces instead of hanging until the timeout.
        # Readiness backoff: a healthy daemon binds in a few ms, so poll
        # finely at first (a fixed 50ms tick parked every cold start on a
        # full tick), then back off so a wedged start cannot spin the CPU
        # for the whole 5s window.
        var ready = false
        var status: cint = 0
        var waitMs = 2
        var waitedMs = 0
        while waitedMs < 5000:
          if isActive(sessionName):
            ready = true
            break
          if posix.waitpid(pid, status, WNOHANG) == pid:
            break
          sleep(waitMs)
          inc waitedMs, waitMs
          waitMs = min(waitMs * 2, 50)
        if not ready:
          cleanSessionFiles(sessionName)
          die("daemon failed to start: " & sessionName)
    try:
      runClient(sessionName, cfg)
    except CatchableError:
      die(getCurrentExceptionMsg())
  of "ls":
    # walkDir, not walkFiles: sockets are not regular files
    let dir = mpxDir()
    if dirExists(dir):
      for (_, f) in walkDir(dir):
        if f.endsWith(EndpointExt):
          let name = f.extractFilename.changeFileExt("")
          # A killed daemon can leave a socket behind: list only sessions
          # that still answer
          if isActive(name):
            echo name
  of "kill":
    if not isActive(sessionName):
      # Daemon is gone; leftover files are stale garbage, clean them
      cleanStale(sessionName)
    let pid = daemonPid(sessionName)
    when defined(windows):
      # TerminateProcess is blunt, but a detached daemon has no console
      # to post a graceful close to; the sweep below is the cleanup a
      # graceful exit would have done. SYNCHRONIZE buys the wait: the
      # daemon's job handle closes as its process tears down, which is
      # what takes the pty child tree down, and the wait makes sure that
      # has happened before the endpoint files disappear.
      var killed = false
      var gone = false
      if pid != 0:
        let h = openProcess(PROCESS_TERMINATE or SYNCHRONIZE, 0, pid.DWORD)
        if h == 0:
          gone = true
        else:
          killed = terminateProcess(h, 1) != 0
          if killed:
            # Bounded: a wedged termination must not hang kill forever.
            discard waitForSingleObject(h, 5000)
          discard closeHandle(h)
      else:
        gone = true
      if killed:
        echo "killed ", pid
        cleanSessionFiles(sessionName)
      else:
        # The daemon answered a moment ago and is gone now: whatever the
        # endpoint files still say, nothing is serving them.
        cleanSessionFiles(sessionName)
        if gone:
          die("daemon process is gone: " & sessionName)
        else:
          die("could not terminate daemon: " & sessionName)
    else:
      if pid != 0 and posix.kill(pid.Pid, SIGTERM) == 0:
        echo "killed ", pid
        # Daemon cleanup runs on graceful exit; sweep whatever remains so
        # a crashed daemon leaves nothing behind
        sleep(100)
        cleanSessionFiles(sessionName)
      else:
        die("no daemon found for session: " & sessionName)
  else:
    die("unknown command: " & mode & ". " & UsageHint)

when isMainModule:
  main()

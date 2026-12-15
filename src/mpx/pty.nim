import std/os

when defined(windows):
  import mpx/win
else:
  import std/posix

proc defaultShell*(): string =
  ## The program to run when the user names no command. POSIX has
  ## $SHELL; Windows has no such convention, so probe the usual suspects
  ## and fall back to the shell COMSPEC names when it exists.
  when defined(windows):
    for exe in ["pwsh.exe", "powershell.exe"]:
      let found = findExe(exe)
      if found.len > 0:
        return found
    let comspec = getEnv("COMSPEC")
    if comspec.len > 0:
      let found = findExe(comspec)
      if found.len > 0:
        return found
    result = "cmd.exe"
  else:
    result = getEnv("SHELL", "/bin/sh")

when not defined(windows):
  # Manual declarations for openpty and winsize (not in Nim's posix module)

  type
    Winsize* {.importc: "struct winsize", header: "<sys/ioctl.h>", final, pure.} = object
      ws_row*: uint16
      ws_col*: uint16
      ws_xpixel: uint16
      ws_ypixel: uint16

  when defined(macosx) or defined(freebsd) or defined(netbsd) or defined(openbsd) or defined(dragonfly):
    # BSD lineage: openpty lives in <util.h> (and needs -lutil on some)
    proc openpty(amaster, aslave: ptr cint, name: cstring, termp: pointer, winp: ptr Winsize): cint
      {.importc, header: "<util.h>".}
  else:
    proc openpty(amaster, aslave: ptr cint, name: cstring, termp: pointer, winp: ptr Winsize): cint
      {.importc, header: "<pty.h>".}

  proc ioctl(fd: cint, request: culong, arg: pointer): cint
    {.importc, header: "<sys/ioctl.h>".}

  when defined(macosx) or defined(macos) or defined(freebsd) or defined(netbsd) or defined(openbsd) or defined(dragonfly):
    const TIOCSCTTY = 0x20007461'u32  # BSD/macOS
    const TIOCSPGRP = 0x80047476'u32  # _IOW('t', 118, int)
    const TIOCSWINSZ = 0x80087467'u32 # _IOW('t', 103, struct winsize);
                                      # the Linux value 0x5414 is another
                                      # ioctl here, so resizes never landed
    const TIOCGWINSZ = 0x40087468'u32 # _IOR('t', 104, struct winsize)
  else:
    const TIOCSCTTY = 0x540E'u32   # Linux
    const TIOCSPGRP = 0x5410'u32   # Linux
    const TIOCSWINSZ = 0x5414'u32
    const TIOCGWINSZ = 0x5413'u32

  type
    Pty* = object
      masterFd*: cint
      childPid*: Pid
      progPid*: Pid   # the program's pid; its pgroup id too, so suspend
                      # and resume can signal the whole job

  proc openPty*(cmd: string, args: openArray[string] = [], width: uint16 = 80, height: uint16 = 24): Pty =
    let exe = if cmd.len == 0: defaultShell() else: cmd
    var master, slave: cint
    var win: Winsize
    win.ws_col = width
    win.ws_row = height
    win.ws_xpixel = 0
    win.ws_ypixel = 0

    if openpty(addr master, addr slave, nil, nil, addr win) != 0:
      raise newException(OSError, "openpty failed")

    # The keeper reports the program's pid to the parent through this
    # pipe: the parent (the daemon) must be able to signal the program's
    # group for suspend/resume, and the only process that knows the pid
    # is the one that forked it.
    var pidPipe: array[2, cint]
    if pipe(pidPipe) != 0:
      discard close(master)
      discard close(slave)
      raise newException(OSError, "pipe failed")

    let pid = fork()
    if pid == 0:
      # Child: session leader on the slave, then fork the program into a
      # process group of its own. A process group whose every member's
      # parent sits outside its session is orphaned, and the kernel
      # silently discards SIGTSTP for orphans: a directly exec'd program
      # (the old code) hangs forever inside the sigwait after its suspend
      # instead of stopping. The keeper is what a shell's presence does
      # for a job: it makes the stop legal, and reports it.
      discard setsid()
      discard ioctl(slave, TIOCSCTTY, nil)
      discard close(master)
      discard close(pidPipe[0])
      let prog = fork()
      if prog == 0:
        discard close(pidPipe[1])
        discard setpgid(0, 0)
        discard dup2(slave, 0)
        discard dup2(slave, 1)
        discard dup2(slave, 2)
        if slave > 2:
          discard close(slave)

        let argv = allocCStringArray(@[exe] & @args)
        discard execvp(exe.cstring, argv)
        deallocCStringArray(argv)
        quit(1)
      discard setpgid(prog, prog)  # both sides race to set it; either wins
      var pgrp: cint = prog
      discard ioctl(slave, TIOCSPGRP, addr pgrp)
      # Hand the program's pid up before waiting: a fork failure writes
      # -1, so the parent never blocks on a keeper that died early.
      discard posix.write(pidPipe[1], addr prog, sizeof(prog))
      discard close(pidPipe[1])
      while true:
        var status: cint
        if waitpid(prog, status, WUNTRACED) != prog:
          break
        if WIFEXITED(status) or WIFSIGNALED(status):
          break
        if WIFSTOPPED(status):
          # Say so on the slave: it rides the master stream to clients,
          # no new plumbing. The stopped client (or a dead one) leaves a
          # frozen screen otherwise, with no hint why.
          let note = "\r\n\x1b[?25h[mpx] program stopped (Ctrl-Z); " &
            "fg or re-attach to resume\r\n"
          discard posix.write(slave, note.cstring, cint(note.len))
      discard close(slave)
      quit(0)
    elif pid < 0:
      discard close(master)
      discard close(slave)
      discard close(pidPipe[0])
      discard close(pidPipe[1])
      raise newException(OSError, "fork failed")

    discard close(pidPipe[1])
    discard close(slave)
    if posix.read(pidPipe[0], addr result.progPid,
                  sizeof(result.progPid)) != sizeof(result.progPid):
      result.progPid = 0.Pid
    discard close(pidPipe[0])
    result.masterFd = master
    result.childPid = pid

  proc suspend*(pty: Pty) =
    ## SIGTSTP to the program's group: the signal a tty sends for Ctrl-Z
    ## when ISIG is on. A raw-mode program has ISIG off and never sees the
    ## byte as a signal, so mpx sends it itself. Catchable on purpose: a
    ## program that tidies its screen before stopping still gets the
    ## chance, exactly as under a plain terminal.
    if pty.progPid > 0:
      discard kill(-pty.progPid, SIGTSTP)

  proc resume*(pty: Pty) =
    if pty.progPid > 0:
      discard kill(-pty.progPid, SIGCONT)

  proc setSize*(pty: Pty, width, height: uint16) =
    var win: Winsize
    win.ws_col = width
    win.ws_row = height
    win.ws_xpixel = 0
    win.ws_ypixel = 0
    discard ioctl(pty.masterFd, TIOCSWINSZ, addr win)

  proc read*(pty: Pty, buf: pointer, len: int): int =
    result = posix.read(pty.masterFd, buf, len)

  proc write*(pty: Pty, buf: pointer, len: int): int =
    result = posix.write(pty.masterFd, buf, len)

  proc close*(pty: Pty) =
    discard posix.close(pty.masterFd)
    # A program stopped by Ctrl-Z must not linger as a wedged orphan:
    # CONT wakes it to see the closed master and exit.
    if pty.progPid > 0:
      discard kill(-pty.progPid, SIGCONT)
    var status: cint
    discard waitpid(pty.childPid, status, WNOHANG)

else:
  type
    Pty* = object
      hpc*: HPCON       # the pseudoconsole
      inWrite*: Handle  # our end of the pipe feeding the child input
      outRead*: Handle  # our end of the pipe draining the child output
      hProcess*: Handle # signaled when the child exits; the daemon can
                        # WaitForSingleObject on it instead of fishing
                        # the exit out of the read side
      hJob*: Handle     # job holding the child tree with kill-on-close: the
                        # kernel reaps it when the daemon dies hard

  proc quoteArg*(s: string): string =
    ## Inverse of CommandLineToArgvW/MSVCRT parsing, so an argv element
    ## survives the single command-line string CreateProcessW takes:
    ## empty args become "", args with spaces, tabs or quotes are
    ## wrapped, each backslash run before a quote is doubled (so the
    ## quote itself arrives as \"), and trailing backslashes are doubled
    ## so they cannot escape the closing quote. Plain args stay
    ## unquoted. Win32 argv parsing only: cmd.exe parses its command
    ## lines by its own rules (caret escapes, metacharacter quoting),
    ## so a shell snippet is not guaranteed to round-trip through here.
    if s.len == 0:
      return "\"\""
    var needQuote = false
    for c in s:
      if c == ' ' or c == '\t' or c == '"':
        needQuote = true
        break
    if not needQuote:
      return s
    result = "\""
    var backslashes = 0
    for c in s:
      if c == '\\':
        inc backslashes
      elif c == '"':
        for _ in 0 ..< backslashes * 2 + 1:
          result.add '\\'
        result.add '"'
        backslashes = 0
      else:
        for _ in 0 ..< backslashes:
          result.add '\\'
        result.add c
        backslashes = 0
    for _ in 0 ..< backslashes * 2:
      result.add '\\'
    result.add '"'

  proc openPty*(cmd: string, args: openArray[string] = [], width: uint16 = 80, height: uint16 = 24): Pty =
    let exe = if cmd.len == 0: defaultShell() else: cmd
    var size: COORD
    size.x = width.SHORT
    size.y = height.SHORT

    # The ConPTY floor is checked before anything is spawned so a host
    # below Windows 10 1809 gets the requirement instead of a missing
    # symbol failure.
    let build = windowsBuild()
    if (build > 0 and build < ConPtyMinBuild) or not conPtyAvailable():
      var msg = "mpx requires Windows 10 version 1809 (build 17763) or " &
        "later for ConPTY"
      if build > 0:
        msg.add("; this system is build " & $build)
      if not conPtyAvailable():
        msg.add(" (CreatePseudoConsole is not available)")
      raise newException(OSError, msg)

    # Job object with kill-on-close, made before anything else so the
    # child can be born into it. A daemon that dies hard
    # (TerminateProcess, taskkill, a crash) still takes the program and
    # everything it started down with it: the kernel closes the handle
    # and the job dies.
    let hJob = CreateJobObjectW(nil, nil)
    if hJob == Handle(0):
      raise newException(OSError, "CreateJobObjectW failed: " & $getLastError())
    var ji: JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    ji.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if SetInformationJobObject(hJob, JobObjectExtendedLimitInformationClass,
                               addr ji, int32(sizeof(ji))) == 0:
      let err = getLastError()
      discard closeHandle(hJob)
      raise newException(OSError, "SetInformationJobObject failed: " & $err)

    # Two anonymous pipes. inWrite is where we push bytes for the child,
    # outRead is where its output lands; the other two ends belong to the
    # pseudoconsole after CreatePseudoConsole takes them.
    var inRead, inWrite, outRead, outWrite: Handle
    # Inheritable, like portable-pty: conhost needs to take over these
    # ends when CreatePseudoConsole hands them across. Our own copies of
    # the consumed ends are closed right after, and the ends we keep are
    # never passed to any other child, so inheritance is harmless here.
    var sa = SECURITY_ATTRIBUTES(nLength: int32(sizeof(SECURITY_ATTRIBUTES)),
                                 bInheritHandle: 1)
    if createPipe(inRead, inWrite, sa, 0) == 0 or
        createPipe(outRead, outWrite, sa, 0) == 0:
      discard closeHandle(hJob)
      raise newException(OSError, "CreatePipe failed: " & $getLastError())

    # Windows 11 22000+ accepts PSEUDOCONSOLE_PASSTHROUGH_MODE, asking
    # conhost to forward the child's VT stream without re-rendering it.
    # Older builds predate the flag, so they keep flags 0.
    let ptyFlags = block:
      if build >= PassthroughMinBuild: PSEUDOCONSOLE_PASSTHROUGH_MODE
      else: 0'i32
    var hpc: HPCON
    var hr = CreatePseudoConsole(size, inRead, outWrite, ptyFlags, addr hpc)
    if hr != 0 and ptyFlags != 0:
      # conhost refused the flag: a default pseudoconsole still beats no
      # session. A failed CreatePseudoConsole leaves the handles the
      # caller passed in open (the closes below run on both outcomes),
      # so the retry reuses the same pipes.
      hr = CreatePseudoConsole(size, inRead, outWrite, 0, addr hpc)
    discard closeHandle(inRead)
    discard closeHandle(outWrite)
    if hr != 0:
      discard closeHandle(inWrite)
      discard closeHandle(outRead)
      discard closeHandle(hJob)
      raise newException(OSError, "CreatePseudoConsole failed: " & $hr)

    # Attribute list carrying the pseudoconsole: this is how the child
    # gets hooked to it instead of stdio handles. si lives on the heap on
    # purpose: as a stack local, CreateProcessW fails with
    # ERROR_INVALID_PARAMETER in this mingw build on Win11 26100, while
    # the same struct heap- or statically-allocated works there and a
    # plain C build with a stack struct works too.
    let si = cast[ptr STARTUPINFOEXW](alloc(sizeof(STARTUPINFOEXW)))
    zeroMem(si, sizeof(STARTUPINFOEXW))
    si[].StartupInfo.cb = int32(sizeof(STARTUPINFOEXW))
    # STARTF_USESTDHANDLES with invalid handles, exactly like the
    # pseudoconsole attach in microsoft/terminal's ConptyConnection:
    # without it, a child spawned by a parent whose own stdio is
    # redirected (pipes, not a console) inherits those redirected
    # handles and never talks to the pseudoconsole at all. The
    # pseudoconsole attribute replaces the invalid handles with the pty.
    si[].StartupInfo.dwFlags = STARTF_USESTDHANDLES
    si[].StartupInfo.hStdInput = INVALID_HANDLE_VALUE
    si[].StartupInfo.hStdOutput = INVALID_HANDLE_VALUE
    si[].StartupInfo.hStdError = INVALID_HANDLE_VALUE
    var attrSize: uint = 0
    discard InitializeProcThreadAttributeList(nil, 1, 0, addr attrSize)
    var attrBuf = newSeq[byte](attrSize.int)
    si[].lpAttributeList = cast[LPPROC_THREAD_ATTRIBUTE_LIST](addr attrBuf[0])
    if InitializeProcThreadAttributeList(si[].lpAttributeList, 1, 0, addr attrSize) == 0 or
        UpdateProcThreadAttribute(si[].lpAttributeList, 0,
                                  PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                  cast[pointer](hpc), sizeof(HPCON).uint,
                                  nil, nil) == 0:
      DeleteProcThreadAttributeList(si[].lpAttributeList)
      discard closeHandle(inWrite)
      discard closeHandle(outRead)
      ClosePseudoConsole(hpc)
      discard closeHandle(hJob)
      raise newException(OSError, "proc thread attribute list failed: " &
        $getLastError())

    var cmdline = quoteArg(exe)
    for a in args:
      cmdline.add ' '
      cmdline.add quoteArg(a)
    var pi = PROCESS_INFORMATION()
    # nil application name: CreateProcessW PATH-searches the first token of
    # the command line, the same deal execvp gives a bare "cmd" on posix. A
    # non-null lpApplicationName must be a real path; a bare name fails
    # with ERROR_FILE_NOT_FOUND.
    #
    # CREATE_SUSPENDED: the child must not run a single instruction before
    # it is in the job, or it could spawn something that escapes it.
    if createProcessW(nil, newWideCString(cmdline), nil, nil, 0,
                      EXTENDED_STARTUPINFO_PRESENT or CREATE_SUSPENDED,
                      nil, nil, si[].StartupInfo, pi) == 0:
      DeleteProcThreadAttributeList(si[].lpAttributeList)
      dealloc(si)
      discard closeHandle(inWrite)
      discard closeHandle(outRead)
      ClosePseudoConsole(hpc)
      discard closeHandle(hJob)
      raise newException(OSError, "CreateProcessW failed for " & exe & ": " &
        $getLastError())
    DeleteProcThreadAttributeList(si[].lpAttributeList)
    dealloc(si)

    if AssignProcessToJobObject(hJob, pi.hProcess) == 0 or
        resumeThread(pi.hThread) < 0:
      # No job, no session: a program the daemon cannot reap on its own
      # death is worse than a failed start. Kill the still-suspended
      # child and release everything instead of leaking it.
      let err = getLastError()
      discard terminateProcess(pi.hProcess, 1)
      discard closeHandle(pi.hThread)
      discard closeHandle(pi.hProcess)
      discard closeHandle(hJob)
      discard closeHandle(inWrite)
      discard closeHandle(outRead)
      ClosePseudoConsole(hpc)
      raise newException(OSError, "child job setup failed: " & $err)

    result.hpc = hpc
    result.inWrite = inWrite
    result.outRead = outRead
    result.hProcess = pi.hProcess
    result.hJob = hJob
    discard closeHandle(pi.hThread)

  proc setSize*(pty: Pty, width, height: uint16) =
    var size: COORD
    size.x = width.SHORT
    size.y = height.SHORT
    discard ResizePseudoConsole(pty.hpc, size)

  proc read*(pty: Pty, buf: pointer, len: int): int =
    # Blocking: the Windows daemon reads from a dedicated thread.
    var n: int32
    if readFile(pty.outRead, buf, len.int32, addr n, nil) != 0:
      return n.int
    let err = getLastError()
    if err == ERROR_BROKEN_PIPE or err == ERROR_NO_DATA:
      return 0  # the console side is gone; a posix master reports EOF too
    result = -1

  proc write*(pty: Pty, buf: pointer, len: int): int =
    var n: int32
    if writeFile(pty.inWrite, buf, len.int32, addr n, nil) != 0:
      return n.int
    result = -1

  proc close*(pty: Pty) =
    # Close our input end first: ClosePseudoConsole waits for the attached
    # child to acknowledge shutdown, and that wait ends promptly once the
    # console sees it will never get more input.
    discard closeHandle(pty.inWrite)
    ClosePseudoConsole(pty.hpc)
    discard closeHandle(pty.outRead)
    discard closeHandle(pty.hProcess)
    # Kill-on-close: whatever of the tree outlived the console goes now.
    discard closeHandle(pty.hJob)

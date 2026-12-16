import mpx/[protocol, config]
when defined(windows):
  import std/[os, atomics, monotimes, sequtils]  # sequtils: seq delete(slice)
  from std/net import parseIpAddress, IpAddress
  import mpx/win
  import mpx/session
else:
  import std/[posix, termios, selectors]
  import mpx/pty  # Winsize

const CtrlG = 0x07.byte  # detach key: BEL, layout-independent, unbound
                          # in practice (readline abort, dvtm mod)
const CtrlZ = 0x1a.byte  # suspend key: the tty's SUSP byte, handled here in
                          # command sessions where no inner shell can take it

when not defined(windows):

  # Not exported by Nim's posix: Linux, macOS, and the BSDs all use 28.
  const SIGWINCH = cint(28)

  # Self-pipe for SIGWINCH: the handler only pokes a byte (write to a pipe
  # is async-signal-safe); the resize frame itself is sent from the main
  # loop. Writing the socket from the handler interleaved a frame between
  # another frame's length prefix and payload, desyncing the daemon's
  # stream parse and freezing the session.
  var winchPipe: array[2, cint] = [cint(-1), cint(-1)]

  proc onWinch(sig: cint) {.noconv.} =
    var b: byte = 1
    discard posix.write(winchPipe[1], addr b, 1)

  proc sendResize(fd: SocketHandle) =
    var ws: Winsize
    discard ioctl(1, TIOCGWINSZ, addr ws)
    if ws.ws_col > 0 and ws.ws_row > 0:
      discard sendMsg(fd, mkResize,
        [byte(ws.ws_col shr 8), byte(ws.ws_col and 0xff),
         byte(ws.ws_row shr 8), byte(ws.ws_row and 0xff)])

  proc readStdin(fd: cint, buf: pointer, n: int): int =
    ## A signal (SIGWINCH from a resize) can interrupt read: retry instead
    ## of mistaking EINTR for stdin EOF and detaching on the spot.
    while true:
      result = posix.read(fd, buf, n)
      if result == -1 and errno == EINTR:
        continue
      break

  proc writeAll(fd: cint, p: pointer, n: int): bool =
    var off = 0
    while off < n:
      let w = posix.write(fd, cast[pointer](cast[int](p) + off), n - off)
      if w > 0:
        inc off, w
      elif w == -1 and errno == EINTR:
        continue
      else:
        return false
    true

  proc runClient*(sessionName: string, cfg: Config) =
    discard signal(SIGPIPE, SIG_IGN)  # a closed peer is an error, not death
    var directSession = false  # the session runs a bare command: Ctrl-Z is
                               # ours, not the program's
    let fd =
      try:
        let ufd = connectUnix(socketPath(sessionName))
        # Unix clients are trusted on arrival, but they still introduce
        # themselves: the reply's payload says whether the session runs a
        # bare command, which decides who owns Ctrl-Z. A daemon from
        # before suspend support never answers mkAttach; the timeout
        # falls back to plain byte forwarding, the only thing it knows.
        discard sendMsg(ufd, mkAttach,
          sessionName.toOpenArrayByte(0, sessionName.len-1))
        setRecvTimeoutMs(ufd, 1000)
        var refused = false
        try:
          let (kind, payload) = recvMsg(ufd)
          if kind == mkAttached:
            directSession = payload.len > 0 and payload[0] == 1
          else:
            refused = true
        except IOError:
          discard  # legacy daemon: no handshake, no suspend support
        setRecvTimeoutMs(ufd, 0)
        if refused:
          discard posix.close(ufd)
          raise newException(IOError, "attach refused: " & sessionName)
        ufd
      except OSError:
        # No local socket. If TCP is configured, scan for the session there
        # (wireguard, port forward, or same host over 127.0.0.1).
        if cfg.listen.len == 0:
          raise
        var found = SocketHandle(-1)
        let (ip, basePort) = parseListen(cfg.listen)
        for p in basePort ..< basePort + 64:
          try:
            let candidate = connectTcp(ip, p)
            discard sendMsg(candidate, mkAttach, sessionName.toOpenArrayByte(0, sessionName.len-1))
            setRecvTimeoutMs(candidate, 1000)
            let (kind, payload) = recvMsg(candidate)
            if kind == mkAttached:
              found = candidate
              directSession = payload.len > 0 and payload[0] == 1
              break
            # Wrong session or error: keep scanning
            discard posix.close(candidate)
          except OSError, IOError, ValueError:
            continue  # nothing on this port, keep scanning
        if found == SocketHandle(-1):
          raise newException(OSError, "connect failed: session not found on socket or tcp")
        found

    # Save terminal state and set raw mode
    var oldTermios, rawTermios: Termios
    discard tcgetattr(0, addr oldTermios)
    rawTermios = oldTermios
    rawTermios.c_iflag = rawTermios.c_iflag and not (ICRNL or IXON)
    rawTermios.c_lflag = rawTermios.c_lflag and not (ECHO or ICANON or IEXTEN or ISIG)
    rawTermios.c_oflag = rawTermios.c_oflag and not OPOST
    rawTermios.c_cc[VMIN] = 1.char
    rawTermios.c_cc[VTIME] = 0.char

    # Winch pipe and handler before raw mode: nothing between the raw
    # tcsetattr and the try below may raise (pipe failure, resize send)
    # or that raise escapes without the restore the finally owns, and the
    # tty stays raw. Registered this early, both are torn down by the
    # finally on every exit path.
    if pipe(winchPipe) != 0:
      raise newException(OSError, "pipe failed")
    # Both ends non-blocking: the handler must never block on a full pipe,
    # and the drain loop must not block on an emptied one.
    for i in {0, 1}:
      let pfl = fcntl(winchPipe[i], F_GETFL)
      discard fcntl(winchPipe[i], F_SETFL, pfl or O_NONBLOCK)
    let oldWinch = signal(SIGWINCH, onWinch)

    var sel = newSelector[SocketHandle]()
    sel.registerHandle(fd, {Event.Read}, fd)
    sel.registerHandle(winchPipe[0].SocketHandle, {Event.Read}, winchPipe[0].SocketHandle)

    # Try to register stdin; may fail if stdin is not selectable (e.g. /dev/null)
    var stdinRegistered = false
    try:
      sel.registerHandle(SocketHandle(0), {Event.Read}, SocketHandle(0))
      stdinRegistered = true
    except IOSelectorsException:
      discard

    # A scripted client (stdin a pipe) never self-suspends: stopping mid-
    # script hangs the script. Its Ctrl-Z bytes ride to the program.
    let ttyIn = isatty(0.cint) == 1

    discard tcsetattr(0, TCSADRAIN, addr rawTermios)
    try:
      # Our terminal size is the session's size: claim it, and follow the
      # local window with SIGWINCH for the life of the attach (the desk
      # window resizing re-sizes the shared pty; a smaller co-attached
      # viewer -- the phone -- deliberately does not).
      var win: Winsize
      discard ioctl(1, TIOCGWINSZ, addr win)
      var w = win.ws_col
      var h = win.ws_row
      if w == 0 or h == 0:
        w = 80
        h = 24
      discard sendMsg(fd, mkResize, [byte(w shr 8), byte(w and 0xff), byte(h shr 8), byte(h and 0xff)])

      var running = true
      var detached = false   # Ctrl-G: the one exit that is not news
      var stdinEof = false   # scripted attach: input done, not an error
      while running:
        let events = sel.select(if stdinRegistered: -1 else: 100)
        for ev in events:
          if ev.fd == 0:
            # stdin -> daemon, through the detach keys
            var buf: array[4096, byte]
            let n = readStdin(0, addr buf[0], buf.len)
            if n > 0:
              # Ctrl-G (BEL) detaches; everything else reaches the program,
              # including Ctrl-D so shells and REPLs see EOF. Both act only
              # on a lone keypress: the same byte inside pasted text must
              # ride through, not kick the client out of the session or stop
              # it. One key, no prefix state, present on every keyboard
              # layout; readline binds Ctrl-G to an abort nobody presses on
              # purpose (dvtm uses it as its mod key).
              if n == 1 and buf[0] == CtrlG:
                discard sendMsg(fd, mkDetach)
                detached = true
                running = false
              elif n == 1 and buf[0] == CtrlZ and directSession and ttyIn:
                # Ctrl-Z in a command session: no shell inside the session
                # can take the stop, so this client does what the terminal
                # driver does for a foreground job -- stop the program, stop
                # itself. The shell that launched mpx wakes on our stop with
                # its prompt back, as in any terminal, and its fg resumes
                # both: back to raw mode here, SIGCONT for the program.
                discard sendMsg(fd, mkSuspend)
                discard tcsetattr(0, TCSADRAIN, addr oldTermios)
                let oldTstp = signal(SIGTSTP, SIG_DFL)
                discard kill(getpid(), SIGTSTP)
                discard signal(SIGTSTP, oldTstp)
                discard tcsetattr(0, TCSADRAIN, addr rawTermios)
                discard sendMsg(fd, mkResume)
              else:
                discard sendMsg(fd, mkInput, buf[0..<n])
            else:
              stdinEof = true
              running = false
          elif ev.fd == winchPipe[0]:
            # SIGWINCH arrived: drain the poke and send the resize from here
            var poke: array[64, byte]
            while posix.read(winchPipe[0], addr poke[0], poke.len) > 0:
              discard
            sendResize(fd)
          elif ev.fd == fd.cint:
            # daemon -> stdout
            try:
              let (kind, payload) = recvMsg(fd)
              case kind
              of mkOutput:
                if payload.len > 0 and
                    not writeAll(1, unsafeAddr payload[0], payload.len):
                  running = false
              of mkResize:
                # Another client resized; we just ignore
                discard
              else:
                discard
            except IOError:
              running = false
        # If stdin not registered, poll it manually with non-blocking read
        if not stdinRegistered:
          var buf: array[4096, byte]
          let fl = fcntl(0, F_GETFL)
          discard fcntl(0, F_SETFL, fl or O_NONBLOCK)
          let n = readStdin(0, addr buf[0], buf.len)
          discard fcntl(0, F_SETFL, fl)
          if n > 0:
            discard sendMsg(fd, mkInput, buf[0..<n])
          elif n == 0:
            # EOF: unselectable stdin still ends the session when it closes.
            # An empty nonblocking read reports -1 EAGAIN, never 0.
            stdinEof = true
            running = false

      # A session that vanished under us (daemon exit, mpx kill) is an
      # error, not a silent success: the user asked for a session, and it
      # is gone. Detach and stdin EOF are the only quiet exits.
      if not detached and not stdinEof:
        raise newException(OSError, "session ended: " & sessionName)
    finally:
      # Every exit path -- detach, stdin EOF, and the raise above alike --
      # hands the tty back cooked. The raise used to skip this block,
      # leaving the terminal in raw mode (no echo) until `reset`.
      discard signal(SIGWINCH, oldWinch)
      if winchPipe[0] != -1:
        discard posix.close(winchPipe[0])
        discard posix.close(winchPipe[1])
        winchPipe = [cint(-1), cint(-1)]
      discard tcsetattr(0, TCSADRAIN, addr oldTermios)
      discard posix.close(fd)

else:

  const StdinBufCap = 4096

  type
    ResizeWatch = object
      # Shared with the poller thread: the size stash is the last sample
      # the loop has not consumed yet, the event says a new one landed.
      hOut: Handle
      ev: Handle
      w, h: Atomic[int]
      stop: Atomic[bool]

    Spin = object
      held: Atomic[bool]

    StdinWatch = object
      # stdin arrives on a thread of its own: a pipe or console input
      # handle cannot share WaitForMultipleObjects with events (a pipe
      # makes the wait return immediately forever), so the reader thread
      # blocks in readFile and pokes an event instead. Raw CreateThread,
      # so no allocation on that thread: fixed buffers swapped under the
      # spinlock, same discipline as the daemon's pty reader.
      hIn: Handle
      ev: Handle
      bufs: array[2, array[StdinBufCap, byte]]
      lens: array[2, int]   # 0 free, -1 reserved by the reader, > 0 a chunk
                            # waiting for the loop to send it
      head: int             # oldest slot: the loop drains from here and the
                            # reader fills only the next free slot after it,
                            # so chunks leave in the order they arrived
      eof: Atomic[bool]
      spin: Spin

  proc acquire(s: var Spin) =
    while s.held.exchange(true, moAcquire):
      discard

  proc release(s: var Spin) =
    s.held.store(false, moRelease)

  proc stdinProc(param: pointer): DWORD {.stdcall, gcsafe.} =
    let w = cast[ptr StdinWatch](param)
    var mode: DWORD
    # Only a console read can succeed with zero bytes and still have a
    # live input; every other handle at zero bytes is at its end.
    let isConsole = getConsoleMode(w.hIn, addr mode) != 0
    while not w.eof.load(moRelaxed):
      var slot = -1
      while slot < 0:
        w.spin.acquire()
        # Fill only in FIFO order: the head slot when it is free, otherwise
        # the one behind it. Filling them in any other order hands the loop
        # (which drains the head first) two chunks swapped, which is how a
        # 1 MiB paste arrived with two 4 KiB blocks out of order.
        let head = w.head
        if w.lens[head] == 0:
          slot = head
        elif w.lens[1 - head] == 0:
          slot = 1 - head
        if slot >= 0:
          w.lens[slot] = -1  # reserved: skipped until it holds a chunk
        w.spin.release()
        if slot < 0:
          sleep(1)  # both slots full: the loop drains them
      var n: int32
      if readFile(w.hIn, addr w.bufs[slot][0], StdinBufCap.int32,
                  addr n, nil) == 0:
        # The input is gone: a closed pipe (ERROR_BROKEN_PIPE, or the
        # pipe being closed), a file at its end (ERROR_HANDLE_EOF). Any
        # failure means nothing more can arrive.
        w.eof.store(true, moRelaxed)
        discard setEvent(w.ev)
        return 0
      if n <= 0:
        if isConsole:
          # A console reports a non-character input event (focus, a
          # selection, a key with no character) as a successful read of
          # zero bytes. The console is alive: pause briefly and read
          # again rather than mistaking it for EOF and detaching.
          w.spin.acquire()
          w.lens[slot] = 0  # release the reservation
          w.spin.release()
          sleep(10)
          continue
        w.eof.store(true, moRelaxed)
        discard setEvent(w.ev)
        return 0
      w.spin.acquire()
      w.lens[slot] = n.int
      w.spin.release()
      discard setEvent(w.ev)
    0

  proc consoleSize(hOut: Handle): tuple[w, h: int] =
    var info: CONSOLE_SCREEN_BUFFER_INFO
    if GetConsoleScreenBufferInfo(hOut, addr info) != 0:
      result.w = info.srWindow.Right.int - info.srWindow.Left.int + 1
      result.h = info.srWindow.Bottom.int - info.srWindow.Top.int + 1

  proc resetWin32Input(hOut: Handle) =
    ## The ConPTY child's startup output asks its terminal for Win32 input
    ## mode (DECSET 9001), and the console this client writes to is that
    ## terminal. This client forwards the plain VT input a posix terminal
    ## sends, where a lone BEL is a lone detach key and keys arrive as
    ## escape sequences, so turn the mode back off. Harmless on a console
    ## that never turned it on.
    let seq = "\x1b[?9001l"
    var written: int32
    discard writeFile(hOut, unsafeAddr seq[0], seq.len.int32, addr written, nil)

  proc consoleWrite(hOut: Handle, payload: openArray[byte],
                    consoleOut: bool): bool =
    ## A console write can take a prefix of the buffer, so push the whole
    ## frame, advancing by what the console really took: a truncated
    ## write would drop bytes out of an ordered stream. Zero or an error
    ## means the console is gone, which ends the session like a closed
    ## socket.
    var off = 0
    while off < payload.len:
      var written: int32
      if writeFile(hOut, unsafeAddr payload[off],
                   int32(payload.len - off), addr written, nil) == 0 or
          written <= 0:
        return false
      off += written.int
    if consoleOut:
      # the frame may have carried ConPTY's startup 9001h
      resetWin32Input(hOut)
    true

  proc resizeProc(param: pointer): DWORD {.stdcall, gcsafe.} =
    # Windows has no SIGWINCH: poll the screen buffer size and poke the
    # event when it moves. 250ms is well under what a person notices in
    # a resize.
    let watch = cast[ptr ResizeWatch](param)
    var lastW = watch.w.load(moRelaxed)
    var lastH = watch.h.load(moRelaxed)
    while not watch.stop.load(moRelaxed):
      let (w, h) = consoleSize(watch.hOut)
      if w > 0 and h > 0 and (w != lastW or h != lastH):
        lastW = w
        lastH = h
        watch.w.store(w, moRelease)
        watch.h.store(h, moRelease)
        discard setEvent(watch.ev)
      sleep(250)
    0

  type
    AttachTry = enum
      atAttached     # this is our session; the socket stays open
      atRefused      # a daemon answered, and it is not our session
      atUnreachable  # nothing listening there

  proc attachHandshake(fd: SocketHandle, sessionName: string,
                       direct: var bool): AttachTry =
    ## Every client arrives over TCP and must name the session, exactly
    ## like the posix -l path. The reply is read under a receive timeout
    ## so a listener that takes the connection and never answers (a stale
    ## .port pointing at some unrelated TCP service) fails quickly
    ## instead of hanging the attach. The mkAttached payload says whether
    ## the session runs a bare command (the posix client uses that byte to
    ## decide who owns Ctrl-Z), decoded here the same way.
    if not sendMsg(fd, mkAttach,
                   sessionName.toOpenArrayByte(0, sessionName.len-1)):
      return atRefused  # the peer took the connection, then hung up
    setRecvTimeoutMs(fd, 1000)
    try:
      let (kind, payload) = recvMsg(fd)
      if kind == mkAttached:
        direct = payload.len > 0 and payload[0] == 1
        result = atAttached
      else:
        result = atRefused
    except IOError:
      result = atUnreachable  # silent, or gone without an answer

  proc tryEndpoint(ip: IpAddress, port: int, sessionName: string):
      tuple[res: AttachTry, fd: SocketHandle, direct: bool] =
    ## One candidate endpoint: connect, then the attach exchange. Only an
    ## accepted attach keeps the socket; every other path closes it.
    var fd: SocketHandle
    try:
      fd = connectTcp(ip, port)
    except OSError:
      return (atUnreachable, SocketHandle(-1), false)
    result.res = attachHandshake(fd, sessionName, result.direct)
    if result.res == atAttached:
      result.fd = fd
    else:
      discard closeSocket(fd)
      result.fd = SocketHandle(-1)
      result.direct = false

  const
    ScanWindow = 64    # the same range the posix client scans
    ScanWaitMs = 1000  # patience for the in-flight connects

  proc scanBasePort(ip: IpAddress, basePort: int, sessionName: string):
      tuple[res: AttachTry, fd: SocketHandle, direct: bool] =
    ## Probe the whole base-port window at once. Winsock reports a
    ## refused connect only after two seconds of SYN retries, so the
    ## one-port-at-a-time scan the posix client does would take minutes
    ## here. Every candidate starts connecting nonblocking, whichever
    ## ones connect within the wait get the attach exchange (a live
    ## daemon answers at once on loopback and within a round trip over a
    ## tunnel), and wrong or silent ones are closed. Candidates still
    ## connecting when the wait runs out never answered and are dropped.
    var pending: seq[SocketHandle]
    for p in basePort ..< basePort + ScanWindow:
      try:
        pending.add startConnectTcp(ip, p)
      except OSError:
        discard
    result = (atUnreachable, SocketHandle(-1), false)
    var refused = false
    # mono ticks are nanoseconds on every platform
    let deadline = (getMonoTime().ticks div 1_000_000) + ScanWaitMs.int64
    while pending.len > 0:
      var wr: TFdSet
      FD_ZERO(wr)
      for fd in pending:
        FD_SET(fd, wr)
      let waitMs = deadline - getMonoTime().ticks div 1_000_000
      if waitMs <= 0:
        break
      var tv = Timeval(tv_sec: int32(waitMs div 1000),
                       tv_usec: int32((waitMs mod 1000) * 1000))
      if select(0, nil, addr wr, nil, addr tv) <= 0:
        break  # nothing connected in the time left
      var still: seq[SocketHandle]
      var found = SocketHandle(-1)
      var foundDirect = false
      for fd in pending:
        if found != SocketHandle(-1) or FD_ISSET(fd, wr) == 0:
          still.add fd
          continue
        var err: cint
        var errLen: SockLen = sizeof(err).SockLen
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, addr err, addr errLen) == 0 and
            err == 0:
          setBlocking(fd)  # the connect left it nonblocking
          var direct = false
          let res = attachHandshake(fd, sessionName, direct)
          if res == atAttached:
            found = fd
            foundDirect = direct
            continue
          if res == atRefused:
            refused = true
        discard closeSocket(fd)
      if found != SocketHandle(-1):
        for fd in still:
          discard closeSocket(fd)
        return (atAttached, found, foundDirect)
      pending = still
    for fd in pending:
      discard closeSocket(fd)
    if refused:
      result = (atRefused, SocketHandle(-1), false)

  proc runClient*(sessionName: string, cfg: Config) =
    # The .port file is the endpoint: there is no unix socket to try
    # first. A daemon started with -l off loopback recorded the address
    # it bound; loopback stays the fallback when that address does not
    # answer. A remote client has no local .port at all, so -l names
    # where to look instead: scan the base-port range the posix client
    # scans (wireguard, a port forward, or a client whose TEMP differs
    # from the daemon's), and accept only the daemon that answers the
    # attach with mkAttached.
    var fd = SocketHandle(-1)
    var refused = false  # a daemon answered, and it was not ours
    var directSession = false  # the session runs a bare command: no shell
    let (host, port) = daemonEndpoint(sessionName)
    if port > 0:
      var endpoints = @[localHost(host)]
      if endpoints[0] != "127.0.0.1":
        endpoints.add "127.0.0.1"
      for endpoint in endpoints:
        # daemonEndpoint already parsed the host, so this cannot raise
        let (res, cfd, direct) =
          tryEndpoint(parseIpAddress(endpoint), port, sessionName)
        if res == atAttached:
          fd = cfd
          directSession = direct
          break
        if res == atRefused:
          refused = true
    if fd == SocketHandle(-1) and cfg.listen.len > 0:
      let (ip, basePort) = parseListen(cfg.listen)
      let (res, cfd, direct) = scanBasePort(ip, basePort, sessionName)
      if res == atAttached:
        fd = cfd
        directSession = direct
      elif res == atRefused:
        refused = true
    if fd == SocketHandle(-1):
      if refused:
        raise newException(OSError, "attach refused: " & sessionName)
      raise newException(OSError, "session not found: " & sessionName)
    # WSAEventSelect below makes the socket nonblocking and edge-driven;
    # the handshake timeout has done its job.
    setRecvTimeoutMs(fd, 0)

    let hIn = getStdHandle(STD_INPUT_HANDLE)
    let hOut = getStdHandle(STD_OUTPUT_HANDLE)
    # Everything set up from here on -- events, threads, the raw console
    # mode, the socket -- is released by the finally below on every exit
    # path: a vanished daemon, a detach, stdin EOF, and a setup that dies
    # half way (an event that will not be created, a second CreateThread
    # that fails) alike. Every handle starts out invalid, so a partial
    # setup closes only what it really created.
    var sockEv = Handle(0)
    var watch = ResizeWatch(hOut: hOut)
    var stdinWatch = StdinWatch(hIn: hIn)
    var resizeThread = Handle(0)
    var stdinThread = Handle(0)
    var oldIn, oldOut: DWORD
    var modesSavedIn = false   # only a real console mode is ours to undo
    var modesSavedOut = false
    var oldInCp, oldOutCp: uint32
    var cpSavedIn = false      # likewise for the console code pages
    var cpSavedOut = false

    try:
      sockEv = wsaCreateEvent()
      watch.ev = createEvent(nil, 0, 0, nil)  # auto-reset: one resize per wake
      stdinWatch.ev = createEvent(nil, 0, 0, nil)  # auto-reset: one drain per wake
      if sockEv == Handle(0) or sockEv == Handle(-1) or
          watch.ev == Handle(0) or watch.ev == Handle(-1) or
          stdinWatch.ev == Handle(0) or stdinWatch.ev == Handle(-1):
        raise newException(OSError, "event creation failed: " & $getLastError())
      # WSAEventSelect turns the socket nonblocking, which is why it comes
      # after the attach exchange above: that read must block for its frame.
      # FD_WRITE is edge-set when the socket unblocks after a would-block
      # send: that wake is what resumes the outbound queue below.
      discard wsaEventSelect(fd, sockEv, FD_READ or FD_WRITE or FD_CLOSE)

      var running = true
      var detached = false   # Ctrl-G: the one exit that is not news
      var stdinEof = false   # scripted attach: input done, not an error
      var inbuf: seq[byte]   # partial frame(s) read off the nonblocking socket

      # Outbound queue: on a nonblocking socket a send can take only a
      # prefix, and a dropped or half-written frame desyncs the daemon's
      # stream parse (a big paste fills the socket buffer at once). Frames
      # go into the queue whole via frameBytes; only the bytes send really
      # accepted leave it, so the remainder resumes as the same frame in
      # the same order, and a hard error ends the loop.
      var outq: seq[byte]    # framed bytes the socket has not taken yet
      var sendFailed = false # a hard send error: the connection is gone

      proc flushOut() =
        while outq.len > 0:
          let w = send(fd, addr outq[0], cint(outq.len), 0)
          if w > 0:
            outq.delete(0 ..< w.int)
          elif w == -1 and wsaGetLastError() == WSAEWOULDBLOCK:
            break  # socket full: FD_WRITE wakes us when it drains
          else:
            sendFailed = true
            running = false
            break

      proc queueFrame(kind: MsgKind, payload: openArray[byte] = []) =
        outq.add frameBytes(kind, payload)
        flushOut()

      proc drainOut() =
        ## Best effort before the socket closes: the daemon treats EOF as a
        ## detach too, but input pasted right before Ctrl-G and the detach
        ## frame must reach it first. Nonblocking, so wait for writability a
        ## bounded while instead of spinning.
        let deadline = (getMonoTime().ticks div 1_000_000) + 1000'i64
        while outq.len > 0 and not sendFailed:
          flushOut()
          if outq.len == 0 or sendFailed:
            break
          let waitMs = deadline - getMonoTime().ticks div 1_000_000
          if waitMs <= 0:
            break
          var wr: TFdSet
          FD_ZERO(wr)
          FD_SET(fd, wr)
          var tv = Timeval(tv_sec: int32(waitMs div 1000),
                           tv_usec: int32((waitMs mod 1000) * 1000))
          if select(0, nil, addr wr, nil, addr tv) <= 0:
            break

      # Save console state, then raw VT input: line editing, echo, signal
      # processing, QuickEdit selection, mouse and window events off, VT
      # sequences on, so keys arrive as the same escape sequences a posix
      # terminal sends and a selection cannot freeze output. The
      # extended-flags bit is what lets a program change QuickEdit at all.
      # Output keeps processed and wrap-at-eol and adds VT rendering, best
      # effort: a console without VT just renders the stream ugly. A
      # handle that is not a console (a pipe, a file) has no mode to set or
      # restore, so it is left alone.
      var mode: DWORD
      if getConsoleMode(hIn, addr mode) != 0:
        oldIn = mode
        modesSavedIn = true
        var rawIn = mode and not (ENABLE_LINE_INPUT or ENABLE_ECHO_INPUT or
                                  ENABLE_PROCESSED_INPUT or
                                  ENABLE_QUICK_EDIT_MODE or
                                  ENABLE_MOUSE_INPUT or ENABLE_WINDOW_INPUT or
                                  ENABLE_INSERT_MODE)
        rawIn = rawIn or ENABLE_EXTENDED_FLAGS or ENABLE_VIRTUAL_TERMINAL_INPUT
        discard setConsoleMode(hIn, rawIn)
      if getConsoleMode(hOut, addr mode) != 0:
        oldOut = mode
        modesSavedOut = true
        let rawOut = (mode and (ENABLE_PROCESSED_OUTPUT or
                                ENABLE_WRAP_AT_EOL_OUTPUT)) or
                     ENABLE_VIRTUAL_TERMINAL_PROCESSING
        discard setConsoleMode(hOut, rawOut)
        resetWin32Input(hOut)

      # The byte stream is UTF-8: ConPTY emits it and the session's program
      # reads and writes it. A console defaults to an OEM or ANSI code page
      # (437, 850, 1252, ...), which renders UTF-8 output as mojibake and
      # encodes typed non-ASCII as the wrong bytes, so point the console's
      # input and output code pages at UTF-8 for the attach and put them
      # back in the finally. Only a handle that answered getConsoleMode
      # has a real console behind it; the stream itself is untouched.
      if modesSavedIn:
        let cp = GetConsoleCP()
        if cp != 0:
          oldInCp = cp
          cpSavedIn = true
          discard SetConsoleCP(CP_UTF8)
      if modesSavedOut:
        let cp = GetConsoleOutputCP()
        if cp != 0:
          oldOutCp = cp
          cpSavedOut = true
          discard SetConsoleOutputCP(CP_UTF8)

      # Our terminal size is the session's size: claim it, and follow the
      # local window with the poller for the life of the attach (the desk
      # window resizing re-sizes the shared pty; a smaller co-attached
      # viewer -- the phone -- deliberately does not).
      var w = 80
      var h = 24
      let (w0, h0) = consoleSize(hOut)
      if w0 > 0 and h0 > 0:
        w = w0
        h = h0
      queueFrame(mkResize,
        [byte(w shr 8), byte(w and 0xff), byte(h shr 8), byte(h and 0xff)])
      watch.w.store(w, moRelaxed)
      watch.h.store(h, moRelaxed)
      resizeThread = CreateThread(nil, 0, resizeProc,
                                  cast[pointer](addr watch), 0, nil)
      stdinThread = CreateThread(nil, 0, stdinProc,
                                 cast[pointer](addr stdinWatch), 0, nil)
      if resizeThread == Handle(0) or stdinThread == Handle(0):
        raise newException(OSError, "CreateThread failed: " & $getLastError())

      proc handleSocket(fd: SocketHandle, hOut: Handle) =
        ## FD_READ is edge-set once per arrival: whatever landed before the
        ## event select was armed (or between wakes) must be pulled by
        ## hand, then every complete frame in it is rendered. A frame can
        ## straddle reads on a nonblocking socket, so bytes accumulate
        ## until complete.
        var buf: array[4096, byte]
        while running:
          let n = recv(fd, addr buf[0], buf.len.cint, 0)
          if n > 0:
            inbuf.add buf[0..<n]
          elif n == 0:
            running = false  # orderly close
          elif wsaGetLastError() == WSAEWOULDBLOCK:
            break
          else:
            running = false
        try:
          var kind: MsgKind
          var payload: seq[byte]
          while running and takeFrame(inbuf, kind, payload):
            case kind
            of mkOutput:
              if payload.len > 0 and
                  not consoleWrite(hOut, payload, modesSavedOut):
                running = false  # console gone: session ended
            else:
              discard  # another client resized; we just follow the pty
        except IOError:
          running = false

      handleSocket(fd, hOut)

      while running:
        var handles: array[3, Handle]
        handles[0] = stdinWatch.ev
        handles[1] = watch.ev
        handles[2] = sockEv
        let r = waitForMultipleObjects(3, cast[PWOHandleArray](addr handles[0]),
                                       0, INFINITE)
        if r == WAIT_FAILED:
          break
        let idx = r.int - WAIT_OBJECT_0.int
        if idx == 0:
          # stdin -> daemon, through the detach key. The reader thread
          # parked one or two chunks in the fixed slots; take them without
          # holding the spinlock across the network write. Always from the
          # head slot: that is the oldest chunk, and the reader fills in the
          # same order, so the stream stays in order.
          while true:
            stdinWatch.spin.acquire()
            let slot = stdinWatch.head
            let n = stdinWatch.lens[slot]
            stdinWatch.spin.release()
            if n <= 0:
              break  # nothing to take (free, or reserved mid-read)
            if not running:
              break  # send failed: the loop is already over
            # Ctrl-G (BEL) detaches; everything else reaches the program.
            # Detach only on a lone keypress: a BEL inside pasted text must
            # not kick the client out of the session. The detach frame
            # queues behind any input already pending, so nothing pasted
            # before it is lost.
            # Ctrl-Z is deliberately not intercepted here (unlike the posix
            # client, which sends mkSuspend for a directSession): Windows
            # has no SIGTSTP/fg parent-shell job control, so the 0x1a byte
            # goes to the program as ordinary input, like a native console.
            if n == 1 and stdinWatch.bufs[slot][0] == CtrlG:
              queueFrame(mkDetach)
              detached = true
              running = false
            else:
              queueFrame(mkInput,
                toOpenArray(stdinWatch.bufs[slot], 0, n - 1))
            stdinWatch.spin.acquire()
            stdinWatch.lens[slot] = 0
            stdinWatch.head = 1 - slot
            stdinWatch.spin.release()
          if stdinWatch.eof.load(moRelaxed):
            if not sendFailed:
              stdinEof = true
            running = false
        elif idx == 1:
          # The poller saw the console move: claim the new size for the
          # session.
          let w = watch.w.load(moAcquire)
          let h = watch.h.load(moAcquire)
          queueFrame(mkResize,
            [byte(w shr 8), byte(w and 0xff), byte(h shr 8), byte(h and 0xff)])
        elif idx == 2:
          # daemon -> console. WSAEnumNetworkEvents is the reset.
          var ne: WSANETWORKEVENTS
          discard WSAEnumNetworkEvents(fd, sockEv, addr ne)
          if (ne.lNetworkEvents and FD_WRITE) != 0 and running:
            flushOut()  # the socket drained: push what was left over
          if (ne.lNetworkEvents and (FD_READ or FD_CLOSE)) != 0 and running:
            handleSocket(fd, hOut)

      # Whatever ended the loop, push what is left (queued input and the
      # detach frame) before the socket closes.
      drainOut()

      # A session that vanished under us (daemon exit, mpx kill) is an
      # error, not a silent success. Detach and stdin EOF are the only
      # quiet exits. The finally restores the console and releases every
      # handle whether this escapes or not, so the raise is the last
      # thing the caller sees, not the state the terminal is left in.
      if not detached and not stdinEof:
        raise newException(OSError, "session ended: " & sessionName)
    finally:
      # Stop the poller before restoring, so no resize lands after the
      # console went back to cooked mode. The stdin reader may sit in
      # readFile until the next byte forever; the process exit reaps it.
      watch.stop.store(true, moRelease)
      if resizeThread != Handle(0):
        discard waitForSingleObject(resizeThread, 1000)
      if modesSavedIn:
        discard setConsoleMode(hIn, oldIn)
      if modesSavedOut:
        discard setConsoleMode(hOut, oldOut)
      if cpSavedIn:
        discard SetConsoleCP(oldInCp)
      if cpSavedOut:
        discard SetConsoleOutputCP(oldOutCp)
      if resizeThread != Handle(0):
        discard closeHandle(resizeThread)
      if stdinThread != Handle(0):
        discard closeHandle(stdinThread)
      if watch.ev != Handle(0) and watch.ev != Handle(-1):
        discard closeHandle(watch.ev)
      if stdinWatch.ev != Handle(0) and stdinWatch.ev != Handle(-1):
        discard closeHandle(stdinWatch.ev)
      if sockEv != Handle(0) and sockEv != Handle(-1):
        discard closeHandle(sockEv)
      discard closeSocket(fd)

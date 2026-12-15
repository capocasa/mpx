# mpx

Transparent terminal multiplexer. Your terminal emulator (Ghostty, etc.) talks
directly to the shell. mpx just owns the PTY and forwards bytes. No re-rendering,
no escape sequence mangling, no scrollback theft.

> **Status: early alpha.** Expect breakage between versions: commands, flags
> and behavior change without notice. Actively developed.

## Install

One-liner (Linux amd64/arm64, macOS universal):

```sh
curl -fsSL https://mpx.capocasa.dev/install | sh
```

Or from source:

```sh
nimble install
```

Both install the `mpx` binary. Windows: supported on 10 1809+
(see [Windows](#windows)); the curl one-liner is a posix shell, so there
grab the release zip or `nimble install` from source.

## Local usage

```sh
# Start a session named "main" running your shell. `new` is the
# default action, so `mpx main` does the same
mpx new main

# Session names are optional. No name = current directory's name
# ("~" when you're in your homedir), with a counter on collision:
mpx new            # in ~/p/mpx: session "mpx"
mpx new            # again: session "mpx0"
mpx new htop       # htop is a command, so: htop in session "mpx1"

# Re-running `mpx new <name>` on an active session just attaches to it
mpx new main

# A session name that also names a command needs `--`, or mpx reads it
# as the program (auto names come from the cwd: a session started in
# ~/p/3code is named 3code)
mpx new 3code -- 3code

# Or start daemon separately, then attach (no name: oldest session)
mpx daemon main
mpx attach main
mpx attach

# List sessions
mpx ls

# Detach: Ctrl-G
#
# One key, no prefix, on the same key on every layout (a German keyboard
# needs Ctrl-AltGr-\ for the old key, which is not a key, it's a finger
# exercise). Ctrl-G collides with almost nothing: readline binds it to
# an abort nobody presses on purpose, and dvtm uses it as its mod key.
# Ctrl-D is NOT a detach key: it is EOF, and it reaches the program so
# shells, REPLs and pagers behave normally.
#
# Ctrl-Z works like any terminal on POSIX. In a shell session the byte
# reaches the program: the job suspends and that shell's prompt
# returns. A session running a command directly (`mpx 3code`) has no
# shell to drop to, so mpx stands in for the terminal driver: the
# program gets SIGTSTP, mpx stops with it, and the shell that launched
# mpx has its prompt back. fg resumes both, and a fresh attach resumes a
# session left stopped behind a dead client.
#
# This is POSIX job control and nothing else: Windows has no SIGTSTP
# and no fg, so there mpx does not intercept Ctrl-Z. The byte passes
# through to the session program like a native console.

# Kill a session
mpx kill main

# Any unambiguous command prefix works
mpx n main   # new
mpx a main   # attach
mpx l        # ls
mpx k main   # kill
```

When the program inside a session exits, the session ends and disappears
from `mpx ls`.

## Windows

Same commands, same Ctrl-G detach, on Windows 10 1809+ (the ConPTY floor).

Ctrl-Z stop/fg job control is POSIX-only. Windows has no SIGTSTP and no
parent-shell job control to hand it to, so the client does not intercept
Ctrl-Z: the 0x1a byte goes to the program as ordinary input, exactly as
it would in a native console window. Detach with Ctrl-G, or kill the
session from another terminal.

Under the hood the transport differs: no unix sockets, so each daemon
listens on TCP and records the address it bound as `host:port` in
`%TEMP%\mpx\<name>.port` (`127.0.0.1:<port>` by default, the `-l` address
when given).
Session names gate the port the same way `-l` gates remote access:
convenience, not a boundary.

One honest asterisk: on Windows the byte stream passes through ConPTY. On
Windows 11 build 22000 and later mpx requests passthrough mode
(`PSEUDOCONSOLE_PASSTHROUGH_MODE`), asking conhost to forward the
program's VT stream without re-rendering it. Conhost only acts on the
request on some builds: Windows 11 25H2 (build 26200) accepts the flag
and still re-renders. Older builds never get the flag, and a build that
rejects it gets a second try with flags 0, so the default ConPTY path is
always the fallback. mpx still never parses or rewrites anything itself,
but the "your emulator talks directly to the shell" promise is a POSIX
promise.

Logging follows the platform data dir: `--log` appends to
`%LOCALAPPDATA%\mpx\mpx-YYYY.log`, falling back to
`%APPDATA%\mpx\mpx-YYYY.log` and then `~/AppData/Local/mpx/mpx-YYYY.log`
when those variables are unset. POSIX keeps
`$XDG_DATA_HOME/mpx/mpx-YYYY.log` (or `~/.local/share/mpx/mpx-YYYY.log`).

Console code pages: the client switches the console to UTF-8 (65001) for
the lifetime of an attach and puts the previous input and output code
pages back on detach, so non-ASCII output renders and non-ASCII typed
input reaches the session program as UTF-8. The byte stream itself is
unchanged.

## Options

There is no config file. Everything is a command line flag, on any
subcommand, before or after the other arguments:

```sh
mpx -l 10.0.0.4:4534 daemon work   # same as: mpx daemon work -l 10.0.0.4:4534
```

- `-l, --listen host:port` also exposes the session over TCP. The port is a
  base port: each session daemon takes the first free port at or above it
  (first session 4534, second 4535, ...). Clients scan up from the base
  port and pick their session by name.
- `-p, --port port` TCP base port, overrides the port in `--listen`
- `--log` appends to `$XDG_DATA_HOME/mpx/mpx-YYYY.log` on POSIX and
  `%LOCALAPPDATA%\mpx\mpx-YYYY.log` on Windows (falling back to
  `%APPDATA%\mpx\mpx-YYYY.log`, then `~/AppData/Local/mpx/mpx-YYYY.log`)
- `-v, --version`, `-h, --help`
- `--` ends option parsing; everything after it belongs to the session's
  command: `mpx new work -- sh -c 'tmux new'` passes the `-c` to sh, not mpx

Unknown flags, missing values, and malformed `host:port` are errors, not
guesses. Without `-l`, mpx runs on a unix socket only and logs nothing.

## Remote usage

Run the daemon on the host where the work happens, attach from anywhere
that can reach the TCP port. No SSH involvement, no SSH dependency.

Over wireguard (recommended, the traffic is otherwise unencrypted):

```sh
# On 10.0.0.4
mpx daemon -l 10.0.0.4:4534 work

# On your laptop
mpx attach -l 10.0.0.4:4534 work
```

Or over the LAN, same shape:

```sh
# On 192.168.178.130
mpx daemon -l 192.168.178.130:4534 work

# On the other machine
mpx attach -l 192.168.178.130:4534 work
```

Or forward a port manually through SSH if you must:

```sh
ssh -N -L 4534:127.0.0.1:4534 remotehost &
mpx attach -l 127.0.0.1:4534 work
```

Session names gate TCP access: a client must name the session correctly
to attach, but treat this as convenience, not a security boundary. Keep
the listener on a private interface (wireguard, tailnet, localhost) and
put real authentication in front if you need it.

## How it works

- **Daemon** owns the PTY master, forwards bytes verbatim in both directions.
- **Clients** are dumb terminals. They send input, receive output.
- **ttty** runs in parallel as a side cache. Only consulted on attach to render
  the current screen. Never in the data path.
- **Concurrent clients** all see the same output, and every client can type
  (primaryless: input fans in from whoever is attached; interleaving is the
  humans' problem to coordinate).
- **Resize** from any client propagates to the PTY and to ttty; last one
  wins. Clients follow their local window with SIGWINCH while attached.
- **Attach serves the full model**: the ttty side cache's scrollback (as
  plain text) plus the live screen (with attributes), so a late joiner
  starts with the session history in their own local scrollback.

No terminal emulator is reimplemented. Ghostty keeps its scrollback, mouse,
clipboard, font rendering. mpx is invisible.

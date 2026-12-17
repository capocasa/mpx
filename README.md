# mpx

Transparent terminal multiplexer. Your terminal emulator (Ghostty, etc.) talks
directly to the shell. mpx just owns the PTY and forwards bytes. No re-rendering,
no escape sequence mangling, no scrollback theft. Windows goes through
ConPTY, so read [Windows](#windows) for what that changes.

> **Status: early alpha.** Expect breakage between versions: commands, flags
> and behavior change without notice. Actively developed.

https://github.com/user-attachments/assets/0c8ca212-a734-4635-b5c4-ac830a2eac2b

## Install

One-liner (Linux amd64/arm64, macOS universal):

```sh
curl -fsSL https://mpx.capocasa.dev/install | sh
```

Windows (PowerShell), installs `mpx.exe` to `%LOCALAPPDATA%\mpx\bin` and
puts it on your user `PATH`:

```powershell
irm https://mpx.capocasa.dev/install.ps1 | iex
```

`MPX_INSTALL_DIR` overrides the target directory on both scripts. Or from
source:

```sh
nimble install
```

All three install the `mpx` binary. The Windows installer takes
`mpx-windows-amd64.zip` (built by the `Windows amd64` GitHub Actions
workflow and published on mpx.capocasa.dev, falling back to the newest
GitHub release), which holds `mpx.exe`, `VERSION` and this README. Grab
that zip by hand if you prefer: unzip it anywhere and add the directory to
`PATH`. Building from source on Windows works too: `nimble install` with
Nim 2.2.10 or later and mingw. See [Windows](#windows) for requirements.

## Local usage

```sh
# Start a session named "main" running your shell. `new` is the
# default action, so `mpx main` does the same. No command means the
# default shell: $SHELL on POSIX, and on Windows the first of
# pwsh.exe, powershell.exe, an existing %COMSPEC%, then cmd.exe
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
from `mpx ls`. On Windows that is not true yet: the daemon holds the
pseudoconsole and ConPTY keeps its output pipe open, so an exited program
leaves the session up. Detach with Ctrl-G and `mpx kill <name>` from
another terminal when you are done.

## Windows

Same commands, same Ctrl-G detach. Windows 10 version 1809 (build
17763) or later is required: that is the ConPTY floor, and older builds
fail with a clear message instead of a missing symbol error. Verified on
Windows 11 25H2 (build 26200) with PowerShell 5.1, where the full test
suite, the example and the two-terminal sync all pass.

Ctrl-Z stop/fg job control is POSIX-only. Windows has no SIGTSTP and no
parent-shell job control to hand it to, so the client does not intercept
Ctrl-Z: the 0x1a byte goes to the program as ordinary input, exactly as
it would in a native console window. A session whose program exits ends
by itself: the daemon watches the program's process handle, drains what
is left in ConPTY's output pipe and ends the session, so `exit` in a
session shell hands back the shell you started from and the endpoint
files go away. Detach with Ctrl-G, or kill the session from another
terminal.

Under the hood the transport differs: no unix sockets, so each daemon
listens on TCP and records the address it bound as `host:port` in
`%TEMP%\mpx\<name>.port` (`127.0.0.1:<port>` by default, the `-l` address
when given). A local client reads that file and needs no `-l`: `mpx
attach <name>` connects to the recorded host, and a client whose `TEMP`
differs (or that attaches from another machine) passes the same base
port with `-l` and scans for the session name. Session names gate the
port the same way `-l` gates remote access: convenience, not a boundary.

Default shell on Windows: `mpx new` with no command probes `pwsh.exe`,
then `powershell.exe`, then `%COMSPEC%` when it names an existing
executable, and falls back to `cmd.exe`. Name a program to skip the
shell entirely, or `--` before a command with flags
(`mpx new work -- cmd /k cd /d C:\Windows`).

Endpoint files live in `%TEMP%\mpx` (`TEMP`, falling back to
`%LOCALAPPDATA%\Temp`): `<name>.port` holds `host:port`, `<name>.pid`
the daemon pid, `<name>.lock` an auto-name claim, and `<name>.err` a
failed start's reason (removed by the waiting `mpx new`). On POSIX the
same files sit in `$XDG_RUNTIME_DIR/mpx` (falling back to `$TMPDIR/mpx`,
then `/tmp/mpx`, and `$PREFIX/tmp/mpx` on Termux) with `<name>.sock`
instead of `.port`. `mpx kill` removes them.

One honest asterisk: on Windows the byte stream passes through ConPTY. On
Windows 11 build 22000 and later mpx requests passthrough mode as a best
effort (`PSEUDOCONSOLE_PASSTHROUGH_MODE`), asking conhost to forward the
program's VT stream without re-rendering it. Conhost only acts on the
request on some builds: Windows 11 25H2 (build 26200) accepts the flag
and still re-renders. Older builds never get the flag, and a build that
rejects it gets a second try with flags 0, so the default ConPTY path is
always the fallback. mpx still never parses or rewrites anything itself,
but the "your emulator talks directly to the shell" promise is a POSIX
promise.

Console modes: for the lifetime of an attach the client turns off
QuickEdit, mouse, window and insert input and the line, echo and
processed input flags, sets `ENABLE_EXTENDED_FLAGS` and VT input, and
enables VT output processing. QuickEdit selection can freeze output in
a native console; while mpx is attached it is off, and the previous
modes come back exactly on detach (a killed daemon included). Handles
that are not a real console (pipes, redirected files) are left alone.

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
  port, 64 ports at most, and pick their session by name. On Windows the
  daemon listens on loopback TCP regardless (`127.0.0.1:4534` with no
  `-l`), and `-l` moves the listener to the address you name.
- `-p, --port port` TCP base port, overrides the port in `--listen`. With
  no `--listen` it binds `0.0.0.0`, which exposes the session on every
  interface on both platforms; add `--listen 127.0.0.1:<port>` when you
  want loopback only
- `--log` appends to `$XDG_DATA_HOME/mpx/mpx-YYYY.log` on POSIX and
  `%LOCALAPPDATA%\mpx\mpx-YYYY.log` on Windows (falling back to
  `%APPDATA%\mpx\mpx-YYYY.log`, then `~/AppData/Local/mpx/mpx-YYYY.log`)
- `-v, --version`, `-h, --help`
- `--` ends option parsing; everything after it belongs to the session's
  command: `mpx new work -- sh -c 'tmux new'` passes the `-c` to sh, not mpx

Unknown flags, missing values, and malformed `host:port` are errors, not
guesses. Without `-l`, POSIX sessions run on a unix socket only and
accept no TCP clients; Windows sessions always listen on loopback TCP.
Logging is off unless `--log` is given.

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

On Windows the client finds a local session through its `.port` file with
no `-l` at all, but a remote client (or one whose `TEMP` differs) needs
the same base port: `mpx attach -l 10.0.0.4:4534 work`. A client that
names no `-l` never scans TCP, and a scan never leaves the 64-port
window above the base port, so pick a base with room above it.

Firewall: every session takes the next free port at or above the base,
so open the whole window (with base 4534 that is TCP 4534-4597). On
Windows, Defender Firewall either prompts on the first bind or needs a
rule:

```powershell
New-NetFirewallRule -DisplayName mpx -Direction Inbound `
  -Protocol TCP -LocalPort 4534-4597 -Action Allow
```

On Linux open the same range with ufw, firewalld or nftables, and on
macOS allow the binary in the firewall settings. None of this traffic is
encrypted or authenticated.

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
- **Attach serves the full model**: the rows that scrolled off the screen
  (as plain text) plus the live screen (with attributes), so a late joiner
  starts with the session history in their own local scrollback.

No terminal emulator is reimplemented. Ghostty keeps its scrollback, mouse,
clipboard, font rendering. mpx is invisible.

## Development

Build and test on POSIX (Linux, macOS, Termux):

```sh
nim c --hints:off --path:src -o:build/mpx src/mpx.nim
nimble test        # tests/test_unit.nim, then tests/test1.nim
nimble example     # interactive end-to-end run, allow up to 8 minutes
```

`tests/test_unit.nim` is the platform-neutral suite (protocol framing,
CLI parsing, config, session names, endpoint paths, logging, ttty grid)
and runs on both platforms. `tests/test1.nim` is POSIX-only (socket path
folding, pty roundtrip, SIGTSTP suspend/resume). `tests/test_windows.nim`
is the Windows runtime smoke test and expects `mpx.exe` in the working
directory.

Windows check and cross-compile from Linux (mingw at
`x86_64-w64-mingw32-gcc`; the 2.4.2 toolchain is the verified one):

```sh
nim check --os:windows --cpu:amd64 --hints:off --path:src src/mpx.nim

CC="--os:windows --cpu:amd64 --cc:gcc \
  --gcc.exe:x86_64-w64-mingw32-gcc \
  --gcc.linkerexe:x86_64-w64-mingw32-gcc --hints:off --path:src"
nim c $CC -o:/tmp/mpx.exe src/mpx.nim
nim c $CC -o:/tmp/test_windows.exe tests/test_windows.nim
nim c $CC -o:/tmp/example_windows.exe example/example_windows.nim
```

On a Windows machine, `nimble test` builds `mpx.exe`, `win_echo.exe`,
`win_argv.exe` and `win_cat.exe`, then runs `tests/test_unit.nim` and
`tests/test_windows.nim`. `nimble example` builds `mpx.exe` and
`build\example_windows.exe` and runs the end-to-end flows against the
real binary. CI does the same on a `windows-latest` runner with Nim
2.2.12 in `.github/workflows/windows.yml` (build, `nimble test`,
`nimble example`, package `mpx-windows-amd64.zip`).

Manual acceptance on Windows, two terminals on the same machine:

```powershell
# Terminal A
.\mpx.exe new synccmd cmd

# Terminal B
.\mpx.exe attach synccmd
```

Type `echo fromA` in A and `echo fromB` in B: both terminals must show
both lines. Ctrl-G detaches each client, and `.\mpx.exe kill synccmd`
cleans up. The same check is automated in `tests/test_windows.nim`'s
two-client block.

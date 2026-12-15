# Package

version       = "0.1.5"
author        = "Carlo Capocasa"
description   = "Transparent terminal multiplexer"
license       = "MIT"
srcDir        = "src"
bin           = @["mpx"]

# Dependencies

requires "nim >= 2.2.10"
requires "ttty >= 0.5.2"

task example, "Run example end-to-end":
  # nimble c, not raw nim: the committed nimble.lock disables nim's pkgs2
  # scan, so only nimble resolves the dependency paths.
  when defined(windows):
    # The Windows end-to-end example drives mpx.exe from the working
    # directory, so build it alongside the example executable.
    exec "nimble c --hints:off -o:mpx.exe src/mpx.nim"
    exec "nimble c --hints:off -o:build/example_windows.exe example/example_windows.nim"
    exec "build\\example_windows.exe"
  else:
    exec "nimble c --hints:off -o:build/example example/example.nim"
    exec "./build/example"

task test, "Run tests":
  when defined(windows):
    # Platform-neutral unit tests first; they need no mpx.exe.
    exec "nimble c -r --hints:off tests/test_unit.nim"
    # tests/test_windows.nim drives mpx.exe from the working directory,
    # so build it here instead of relying on a prebuilt copy.
    exec "nimble c --hints:off -o:mpx.exe src/mpx.nim"
    exec "nimble c --hints:off -o:win_echo.exe tests/win_echo.nim"
    exec "nimble c --hints:off -o:win_argv.exe tests/win_argv.nim"
    exec "nimble c --hints:off -o:win_cat.exe tests/win_cat.nim"
    exec "nimble c -r --hints:off tests/test_windows.nim"
  else:
    exec "nimble c -r --hints:off tests/test_unit.nim"
    exec "nimble c -r --hints:off tests/test1.nim"
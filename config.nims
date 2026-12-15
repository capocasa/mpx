import std/os

# mpx sets the console code page to UTF-8 itself, and only for the lifetime
# of an attach (src/mpx/client.nim). Nim's default would flip the console of
# every mpx invocation to UTF-8 at startup, `ls` and `kill` included.
switch("define", "nimDontSetUtf8CodePage")

# A committed nimble.lock disables nim's pkgs2 package scan, so raw
# `nim c` invocations (CI build steps) need explicit dependency paths.
# CI writes nimble.paths right after `nimble install --depsOnly`;
# locally the file never exists and nimble-driven builds are unaffected.
when withDir(thisDir(), fileExists("nimble.paths")):
  include "nimble.paths"
# begin Nimble config (version 2)
--noNimblePath
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config

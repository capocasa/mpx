## The attach snapshot model: the ttty terminal the daemon feeds pty output
## to, plus the plain-text history of the rows that scrolled off it.
##
## ttty keeps the visible screen at the tail of its row array but addresses
## rows from index 0, while a terminal program — and ConPTY's repaint, which
## starts with ESC[H after every resize — addresses rows from the top of the
## visible screen. With rows left above `height`, every such address lands
## in the scrollback: the modelled screen keeps stale rows and the cursor
## ends up in the wrong cell, so an attach got a scrolled, garbled snapshot.
## This model trims the grid to exactly the visible screen before each
## escape sequence, which makes the grid's row space the screen's, and keeps
## the rows that scrolled off as plain text for the snapshot to replay.

import std/sequtils
import ttty/[terminal, grid]

const
  # Rows of plain-text history kept for snapshots (the ttty terminal is
  # built with the same scrollback budget).
  HistoryCap* = 10000

type
  Model* = object
    term*: Terminal
    history*: seq[string]  # rows that scrolled off, oldest first
    held: string           # escape sequence cut off at the end of a chunk
    inAlt: bool            # alternate screen: its rows are not history

proc newModel*(width, height, scrollback: int): Model =
  result.term = newTerminal(width, height, scrollback)

proc escapeEnd(s: string, i: int): int =
  ## Index just past the escape sequence starting at s[i], which is 0x1b.
  ## Callers only pass bytes from splitHeldEscape, so the sequence is whole.
  if i + 1 >= s.len:
    return s.len
  case s[i + 1]
  of '[':
    var j = i + 2
    while j < s.len and (s[j] in {'0'..'9', ';', '?'} or s[j] in {' '..'/'}):
      inc j
    if j < s.len:
      inc j  # the final byte
    j
  of ']':
    var j = i + 2
    while j < s.len:
      if s[j] == '\x07':
        return j + 1
      if s[j] == '\x1b' and j + 1 < s.len and s[j + 1] == '\\':
        return j + 2
      inc j
    s.len
  else:
    i + 2

proc trim(m: var Model) =
  ## Trim the grid to the visible screen, parking the rows that scrolled off
  ## the top in `history`.
  let g = m.term.grid
  if g.height <= 0:
    return
  while g.rows.len > g.height:
    if not m.inAlt:
      m.history.add g.rowText(0)
      if m.history.len > HistoryCap:
        m.history.delete(0 ..< m.history.len - HistoryCap)
    g.rows.delete(0)
    if g.row > 0:
      dec g.row
    if g.hasSaved:
      if g.savedRow > 0:
        dec g.savedRow
      else:
        g.hasSaved = false

proc feed*(m: var Model, chunk: string) =
  ## Feed pty output, trimming to the visible screen before each escape
  ## sequence so that the sequence's row addresses mean what they mean to
  ## the program that wrote them.
  let (complete, held) = splitHeldEscape(m.held & chunk)
  m.held = held
  var i = 0
  var runStart = 0
  while i < complete.len:
    if complete[i] != '\x1b':
      inc i
      continue
    if i > runStart:
      m.term.write(complete[runStart ..< i])
    m.trim()
    let stop = escapeEnd(complete, i)
    let esc = complete[i ..< stop]
    case esc
    of "\x1b[?1049h", "\x1b[?1047h":
      m.inAlt = true
    of "\x1b[?1049l", "\x1b[?1047l":
      m.inAlt = false
    else:
      discard
    m.term.write(esc)
    i = stop
    runStart = i
  if runStart < complete.len:
    m.term.write(complete[runStart .. ^1])
  m.trim()

proc resize*(m: var Model, width, height: int) =
  m.term.grid.resize(width, height)
  m.trim()

proc renderSnapshot*(m: Model): string =
  ## Full-model render: history as plain text, then the live screen with
  ## attributes, ending by moving the cursor to the cell the session's
  ## program thinks it occupies — programs keep drawing with relative cursor
  ## moves after the attach, and a cursor left at the bottom row would smear
  ## that output across the screen.
  let g = m.term.grid
  for line in m.history:
    if line.len > 0:
      result.add line
    result.add "\r\n"
  result.add g.renderAnsi(g.width, g.height)
  result.add "\x1b[" & $(max(0, g.row) + 1) & ";" & $(g.col + 1) & "H"

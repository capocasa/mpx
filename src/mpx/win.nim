# The one raw Win32 import layer for mpx. No other module declares Win32
# procs: they import this one and get std/winlean's basics re-exported
# (including its camelCase console/event/winsock pieces) alongside the
# ConPTY, startup-attribute, screen-buffer, thread and ioctlsocket pieces
# winlean lacks. Dynlib procs bind lazily, so a binary still starts on
# Windows 10 pre-1809 and fails only where ConPTY is actually used.

import std/winlean
export winlean

const
  kernel32 = "kernel32"
  ws2_32 = "ws2_32"

type
  HPCON* = Handle

  LPPROC_THREAD_ATTRIBUTE_LIST* = pointer

  STARTUPINFOEXW* = object
    StartupInfo*: STARTUPINFO
    lpAttributeList*: LPPROC_THREAD_ATTRIBUTE_LIST

  SMALL_RECT* = object
    Left*: SHORT
    Top*: SHORT
    Right*: SHORT
    Bottom*: SHORT

  CONSOLE_SCREEN_BUFFER_INFO* = object
    dwSize*: COORD
    dwCursorPosition*: COORD
    wAttributes*: uint16
    srWindow*: SMALL_RECT
    dwMaximumWindowSize*: COORD

  ThreadProc* = proc(lpParameter: pointer): DWORD {.stdcall, gcsafe.}

  PHANDLER_ROUTINE* = proc(dwCtrlType: DWORD): WINBOOL {.stdcall, gcsafe.}

  # Job object limits (winnt.h). Only the kill-on-close flag is used, so
  # the structs are spelled out here rather than pulled from a header.
  JOBOBJECT_BASIC_LIMIT_INFORMATION* = object
    PerProcessUserTimeLimit*: int64
    PerJobUserTimeLimit*: int64
    LimitFlags*: DWORD
    MinimumWorkingSetSize*: uint
    MaximumWorkingSetSize*: uint
    ActiveProcessLimit*: DWORD
    Affinity*: uint
    PriorityClass*: DWORD
    SchedulingClass*: DWORD

  IO_COUNTERS* = object
    ReadOperationCount*: uint64
    WriteOperationCount*: uint64
    OtherOperationCount*: uint64
    ReadTransferCount*: uint64
    WriteTransferCount*: uint64
    OtherTransferCount*: uint64

  JOBOBJECT_EXTENDED_LIMIT_INFORMATION* = object
    BasicLimitInformation*: JOBOBJECT_BASIC_LIMIT_INFORMATION
    IoInfo*: IO_COUNTERS
    ProcessMemoryLimit*: uint
    JobMemoryLimit*: uint
    PeakProcessMemoryUsed*: uint
    PeakJobMemoryUsed*: uint

# ConPTY (kernel32, Windows 10 1809+)

proc CreatePseudoConsole*(size: COORD, hInput, hOutput: Handle,
                          dwFlags: DWORD, phPC: ptr HPCON): int32 {.
                          stdcall, dynlib: kernel32,
                          importc: "CreatePseudoConsole".}

proc ResizePseudoConsole*(hPC: HPCON, size: COORD): int32 {.
                          stdcall, dynlib: kernel32,
                          importc: "ResizePseudoConsole".}

proc ClosePseudoConsole*(hPC: HPCON) {.
                          stdcall, dynlib: kernel32,
                          importc: "ClosePseudoConsole".}

# Process spawn (kernel32)

proc InitializeProcThreadAttributeList*(
    lpAttributeList: LPPROC_THREAD_ATTRIBUTE_LIST, dwAttributeCount: DWORD,
    dwFlags: DWORD, lpSize: ptr uint): WINBOOL {.
    stdcall, dynlib: kernel32, importc: "InitializeProcThreadAttributeList".}

proc UpdateProcThreadAttribute*(lpAttributeList: LPPROC_THREAD_ATTRIBUTE_LIST,
                                dwFlags: DWORD, attribute: uint,
                                lpValue: pointer, cbSize: uint,
                                lpPreviousValue: pointer,
                                lpReturnSize: ptr uint): WINBOOL {.
                                stdcall, dynlib: kernel32,
                                importc: "UpdateProcThreadAttribute".}

proc DeleteProcThreadAttributeList*(lpAttributeList: LPPROC_THREAD_ATTRIBUTE_LIST) {.
                          stdcall, dynlib: kernel32,
                          importc: "DeleteProcThreadAttributeList".}

# Job objects (kernel32). One job per pty child with kill-on-close: the
# kernel takes the whole tree down when the owning daemon dies, however
# it dies.

proc CreateJobObjectW*(lpJobAttributes: ptr SECURITY_ATTRIBUTES,
                       lpName: WideCString): Handle {.
                       stdcall, dynlib: kernel32,
                       importc: "CreateJobObjectW".}

proc SetInformationJobObject*(hJob: Handle,
                              JobObjectInformationClass: DWORD,
                              lpJobObjectInformation: pointer,
                              cbJobObjectInformationLength: DWORD): WINBOOL {.
                              stdcall, dynlib: kernel32,
                              importc: "SetInformationJobObject".}

proc AssignProcessToJobObject*(hJob, hProcess: Handle): WINBOOL {.
                              stdcall, dynlib: kernel32,
                              importc: "AssignProcessToJobObject".}

# Console (kernel32). GetConsoleMode/SetConsoleMode/readConsoleInput and
# the ENABLE_ flags come from winlean; the screen-buffer query does not.

proc GetConsoleScreenBufferInfo*(
    hConsoleOutput: Handle,
    lpConsoleScreenBufferInfo: ptr CONSOLE_SCREEN_BUFFER_INFO): WINBOOL {.
    stdcall, dynlib: kernel32, importc: "GetConsoleScreenBufferInfo".}

# Console control events (kernel32). The handler runs on a system thread,
# so it must stick to handles and allocation-free work.

proc SetConsoleCtrlHandler*(handler: PHANDLER_ROUTINE,
                            add: WINBOOL): WINBOOL {.
                            stdcall, dynlib: kernel32,
                            importc: "SetConsoleCtrlHandler".}

# Console code pages (kernel32). These act on the console the process is
# attached to, not on a handle: they return 0 / fail when there is none.

proc GetConsoleCP*(): uint32 {.
    stdcall, dynlib: kernel32, importc: "GetConsoleCP".}

proc SetConsoleCP*(wCodePageID: uint32): WINBOOL {.
    stdcall, dynlib: kernel32, importc: "SetConsoleCP".}

proc GetConsoleOutputCP*(): uint32 {.
    stdcall, dynlib: kernel32, importc: "GetConsoleOutputCP".}

proc SetConsoleOutputCP*(wCodePageID: uint32): WINBOOL {.
    stdcall, dynlib: kernel32, importc: "SetConsoleOutputCP".}

# Events and threads (kernel32)

proc CreateThread*(lpThreadAttributes: ptr SECURITY_ATTRIBUTES,
                   dwStackSize: uint, lpStartAddress: ThreadProc,
                   lpParameter: pointer, dwCreationFlags: DWORD,
                   lpThreadId: ptr DWORD): Handle {.
                   stdcall, dynlib: kernel32, importc: "CreateThread".}

proc GetCurrentProcessId*(): DWORD {.
  stdcall, dynlib: kernel32, importc: "GetCurrentProcessId".}

# Winsock (ws2_32): the event-select pair is in winlean, the nonblocking
# ioctl and the enum-reset that goes with event select are not.

proc ioctlsocket*(s: SocketHandle, cmd: clong, argp: ptr culong): cint {.
                   stdcall, dynlib: ws2_32, importc: "ioctlsocket".}

type
  WSANETWORKEVENTS* = object
    lNetworkEvents*: clong
    iErrorCode*: array[10, cint]

proc WSAEnumNetworkEvents*(s: SocketHandle, hEventObject: Handle,
                           lpNetworkEvents: ptr WSANETWORKEVENTS): cint {.
                           stdcall, dynlib: ws2_32,
                           importc: "WSAEnumNetworkEvents".}

proc htons*(a1: uint16): uint16 {.
               stdcall, dynlib: ws2_32, importc: "htons".}

const
  # Process creation. EXTENDED_STARTUPINFO_PRESENT must accompany any
  # STARTUPINFOEXW or the attribute list is ignored.
  EXTENDED_STARTUPINFO_PRESENT* = 0x00080000'i32
  CREATE_BREAKAWAY_FROM_JOB* = 0x01000000'i32
  CREATE_NEW_PROCESS_GROUP* = 0x00000200'i32
  CREATE_SUSPENDED* = 0x00000004'i32
  PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE* = 0x00020016'u

  # Job object limit flags and information class (winnt.h). Nim folds
  # case and underscores in identifiers, so winnt.h's spelling of the
  # class enum would collide with the JOBOBJECT_EXTENDED_LIMIT_INFORMATION
  # struct; it gains a Class suffix instead.
  JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE* = 0x00002000'i32
  JobObjectExtendedLimitInformationClass* = 9'i32

  # Console control event types (wincon.h)
  CTRL_C_EVENT* = 0'i32
  CTRL_BREAK_EVENT* = 1'i32
  CTRL_CLOSE_EVENT* = 2'i32
  CTRL_LOGOFF_EVENT* = 5'i32
  CTRL_SHUTDOWN_EVENT* = 6'i32

  # Pipe read errors meaning the far end is gone (EOF for our purposes)
  ERROR_BROKEN_PIPE* = 109'i32
  ERROR_NO_DATA* = 232'i32

  # Console input mode bit winlean lacks: required for a program to turn
  # ENABLE_QUICK_EDIT_MODE/ENABLE_INSERT_MODE off (or on).
  ENABLE_EXTENDED_FLAGS* = 0x0080

  # Code page for UTF-8 (as opposed to the console's OEM/ANSI default).
  CP_UTF8* = 65001'u32

  # Winsock nonblocking ioctl command. _IOW('f',126,u_long) as winsock2.h
  # spells it: a truncated literal here fails with WSAEOPNOTSUPP and the
  # socket stays blocking.
  FIONBIO* = clong(cast[int32](0x8004667E'u32))

  # Winsock socket types (winlean has AF_* but not SOCK_*)
  SOCK_STREAM* = 1'i32

  # Receive timeout. Winsock takes a DWORD millisecond count here, not
  # posix's timeval.
  SO_RCVTIMEO* = 0x1006'i32

proc initWinsock*() =
  ## WSAStartup is refcounted per process; one call at startup covers every
  ## socket mpx makes. 2.2 is the only version that has ever mattered.
  var data: WSAData
  if wsaStartup(0x0202'i16, addr data) != 0:
    raise newException(OSError, "WSAStartup failed: " & $getLastError())

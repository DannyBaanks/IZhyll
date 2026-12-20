# Wave 6 (M2) Task: `src/term/pty.zig` — Linux PTY Host, `TIOCSWINSZ`/`SIGWINCH` & `epoll` Multiplexer

## Objective
Implement `src/term/pty.zig` in Zig 0.16.0: a pure-Linux (`std.os.linux`, NO `@cImport`, NO `-lc`) PTY spawner + `epoll` multiplexer for IZhyll Console.
Read `src/term/contracts.zig` and `src/jobs.zig` first to match exact Zig 0.16.0 `std.os.linux` idioms.

## Scope & Strict Ownership
- Create ONLY `src/term/pty.zig`. Do NOT modify any other file.
- Import ONLY `"std"` and `"contracts.zig"` (no `../` imports!).
- Must compile and pass standalone with `zig test src/term/pty.zig -j1`.

## Required Public API

```zig
pub const Error = error{
    OpenPtmxFailed,
    UnlockPtsFailed,
    GetPtsIndexFailed,
    OpenSlaveFailed,
    SetWinsizeFailed,
    ForkFailed,
    EpollFailed,
    WriteFailed,
    ReadFailed,
    InvalidArgv,
    OutOfMemory,
};

pub const SpawnOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    cols: u16 = contracts.default_cols,
    rows: u16 = contracts.default_rows,
    extra_env: []const []const u8 = &.{}, // "KEY=VAL" entries
};

pub const ExitStatus = struct {
    exited: bool,
    code: u8,
};

pub const PtySession = struct {
    master_fd: i32,
    child_pid: i32,
    cols: u16,
    rows: u16,
    closed: bool = false,

    pub fn spawn(allocator: std.mem.Allocator, opts: SpawnOptions) Error!PtySession
    /// Non-blocking read from PTY master. Returns `0` on EAGAIN/EWOULDBLOCK,
    /// `null` on EOF/EIO (slave closed), or `n > 0` bytes read.
    pub fn readNonBlocking(self: *PtySession, buf: []u8) Error!?usize
    /// Write bytes to PTY master (retrying EINTR/EAGAIN cleanly).
    pub fn writeAll(self: *PtySession, bytes: []const u8) Error!void
    /// Update PTY window size via TIOCSWINSZ and signal SIGWINCH to child process group.
    pub fn resize(self: *PtySession, cols: u16, rows: u16) Error!void
    /// Non-blocking check whether child process has exited (`waitpid(WNOHANG)`).
    pub fn pollExit(self: *PtySession) ?ExitStatus
    /// Close master fd, send SIGHUP to `-child_pid` if still alive, and reap cleanly.
    pub fn close(self: *PtySession) void
};

pub const EpollEvent = struct {
    pane_id: u32,
    readable: bool,
    hangup: bool,
};

pub const EpollMux = struct {
    epfd: i32,

    pub fn init() Error!EpollMux
    pub fn deinit(self: *EpollMux) void
    pub fn add(self: *EpollMux, fd: i32, pane_id: u32) Error!void
    pub fn remove(self: *EpollMux, fd: i32) void
    /// Wait up to `timeout_ms` (-1 = infinite, 0 = poll) for ready PTYs.
    pub fn wait(self: *EpollMux, out: []EpollEvent, timeout_ms: i32) Error!usize
};
```

### Linux PTY Implementation Notes
- Open `/dev/ptmx` with `.{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true, .NONBLOCK = true }`.
- Unlock slave with `ioctl(master_fd, TIOCSPTLCK, &zero)` (`TIOCSPTLCK = 0x40045431`).
- Query slave number with `ioctl(master_fd, TIOCGPTN, &pts_num)` (`TIOCGPTN = 0x80045430`) -> format `"/dev/pts/{d}"`.
- Set initial `Winsize = extern struct { ws_row: u16, ws_col: u16, ws_xpixel: u16, ws_ypixel: u16 }` on `master_fd` via `TIOCSWINSZ` (`0x5414`) BEFORE fork so child starts with exact geometry!
- In child after `fork()`:
  - `setsid()`
  - Open slave `/dev/pts/<N>` (`O_RDWR`, NO `O_NOCTTY` so it becomes controlling TTY!) + `ioctl(slave_fd, TIOCSCTTY, 0)` (`0x540E`).
  - `dup2(slave_fd, 0/1/2)`, close `slave_fd` if `> 2`.
  - If `cwd != null`, `chdir(cwd)`.
  - Load parent env from `/proc/self/environ` (before fork, like `src/agent.zig`), override/set `TERM=xterm-256color`, `COLORTERM=truecolor`, `IZHYLL_CONSOLE=1`, plus `opts.extra_env`, resolve executable via `PATH` if no `/`, and call `linux.execve`. On failure `linux.exit(127)`.
- On Linux, reading a PTY master after the slave closes returns `EIO` (not just `0`); treat BOTH `0` and `EIO` as `null` (clean EOF)!

## Required Standalone Tests (`zig test src/term/pty.zig -j1`)
1. Spawn `/bin/sh -c 'stty size; echo hello-pty'` with `cols = 90, rows = 30`, read via `EpollMux` + `readNonBlocking`, verify output contains `"30 90"` and `"hello-pty"`, and `pollExit()` returns `code == 0`.
2. Interactive `writeAll` + `readNonBlocking`: spawn `/bin/cat`, write `"ISyCo Git\n"`, verify echo/output arrives, close cleanly with zero zombie processes.
3. `resize(111, 44)` sends `SIGWINCH` and updates `stty size` inside a live child process.
4. `EpollMux` monitors 2 simultaneous `PtySession`s and receives events for both `pane_id`s cleanly.

## Verification & Commit
Run:
```sh
zig fmt src/term/pty.zig
zig test src/term/pty.zig -j1
git add src/term/pty.zig
git commit -m "Add Linux PTY host and epoll multiplexer (src/term/pty.zig)" -- src/term/pty.zig
```
Report commit SHA and test results, then stop.

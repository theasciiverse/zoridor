// Raw character display, per character

const std = @import("std");
const io = std.io;
const builtin = @import("builtin");

const mibu = @import("mibu");
const events = mibu.events;
const term = mibu.term;
const utils = mibu.utils;
const color = mibu.color;
const cursor = mibu.cursor;
const style = mibu.style;

// Asciiverse: the Windows console. mibu (at the pinned commit) has no timed
// read on Windows, its raw mode leaves keys as console events rather than
// the escape sequences it parses, and it asks the input handle for the
// window size; these fill those gaps there, and only there.
const is_windows = builtin.os.tag == .windows;
const win = std.os.windows;

const KEY_EVENT_RECORD = extern struct {
    bKeyDown: win.BOOL,
    wRepeatCount: u16,
    wVirtualKeyCode: u16,
    wVirtualScanCode: u16,
    uChar: u16,
    dwControlKeyState: u32,
};
const INPUT_RECORD = extern struct {
    EventType: u16,
    Event: extern union { Key: KEY_EVENT_RECORD, raw: [16]u8 },
};
const KEY_EVENT: u16 = 0x0001;
extern "kernel32" fn PeekConsoleInputW(h: win.HANDLE, buf: *INPUT_RECORD, len: u32, n: *u32) callconv(win.WINAPI) win.BOOL;
extern "kernel32" fn ReadConsoleInputW(h: win.HANDLE, buf: *INPUT_RECORD, len: u32, n: *u32) callconv(win.WINAPI) win.BOOL;

var win_out_mode: ?win.DWORD = null;

fn winConsoleSetup() void {
    const k = win.kernel32;
    // keys as VT sequences, no line editing or echo; output understands VT
    _ = k.SetConsoleMode(io.getStdIn().handle, 0x0200 | 0x0008);
    var m: win.DWORD = 0;
    if (k.GetConsoleMode(io.getStdOut().handle, &m) != 0) {
        win_out_mode = m;
        _ = k.SetConsoleMode(io.getStdOut().handle, m | 0x0001 | 0x0004 | 0x0008);
    }
}

fn winConsoleRestore() void {
    if (win_out_mode) |m| _ = win.kernel32.SetConsoleMode(io.getStdOut().handle, m);
}

// Waits up to timeout_ms (negative: forever) for a key's characters to be
// readable, dropping other console events (key releases, focus, mouse) on
// the way, so the read that follows does not block on them.
fn winWaitKey(timeout_ms: i32) bool {
    const h = io.getStdIn().handle;
    const start = std.time.milliTimestamp();
    while (true) {
        var left: win.DWORD = win.INFINITE;
        if (timeout_ms >= 0) {
            const spent = std.time.milliTimestamp() - start;
            left = if (spent >= timeout_ms) 0 else @intCast(timeout_ms - spent);
        }
        win.WaitForSingleObject(h, left) catch return false;
        var r: INPUT_RECORD = undefined;
        var n: u32 = 0;
        if (PeekConsoleInputW(h, &r, 1, &n) == 0 or n == 0) return false;
        if (r.EventType == KEY_EVENT and r.Event.Key.bKeyDown != 0 and r.Event.Key.uChar != 0)
            return true;
        _ = ReadConsoleInputW(h, &r, 1, &n);
    }
}

const DISPLAYW = 80;
const DISPLAYH = 29;

pub const Display = struct {
    pub const DisplayPixel = struct {
        fg: color.Color,
        bg: color.Color,
        bold: bool,
        c: u8,
    };

    const Self = @This();
    const CLSPixel: DisplayPixel = .{ .fg = .white, .bg = .blue, .c = ' ', .bold = false };
    raw_term: term.RawTerm,
    bufs: [2][DISPLAYW * DISPLAYH]DisplayPixel, // double buffer
    liveBufIndex: u1,
    offsBufIndex: u1,
    forceUpdate: bool,
    active: bool,

    pub fn init() !Self {
        const stdin = io.getStdIn();
        const rt = try term.enableRawMode(stdin.handle);
        if (is_windows) winConsoleSetup();
        const writer = io.getStdOut().writer();

        // draw on the alternate screen, so quitting gives the terminal back as it was
        try writer.print("{s}", .{utils.comptimeCsi("?1049h", .{})});
        try cursor.hide(writer);

        return Self{
            .raw_term = rt,
            .bufs = undefined,
            .liveBufIndex = 0,
            .offsBufIndex = 1,
            .forceUpdate = true,
            .active = true,
        };
    }

    pub fn getSize() !term.TermSize {
        // Asciiverse: Windows knows the window size from the output handle
        const h = if (is_windows) io.getStdOut().handle else io.getStdIn().handle;
        return term.getSize(h);
    }

    pub fn destroy(self: *Self) void {
        // allow multiple calls to destroy
        if (self.active) {
            self.active = false;
            const writer = io.getStdOut().writer();
            writer.print("{s}", .{utils.comptimeCsi("0m", .{})}) catch {};
            cursor.show(writer) catch {};
            writer.print("{s}", .{utils.comptimeCsi("?1049l", .{})}) catch {};
            self.raw_term.disableRawMode() catch {};
            if (is_windows) winConsoleRestore();
        }
    }

    pub fn getEvent(self: *Self, timeout: i32) !events.Event {
        _ = self;
        const stdin = io.getStdIn();
        if (is_windows) {
            if (!winWaitKey(timeout)) return .none;
            return events.next(stdin);
        }
        const next = try events.nextWithTimeout(stdin, timeout);
        return next;
    }

    pub fn setPixel(self: *Self, x: usize, y: usize, p: DisplayPixel) !void {
        self.bufs[self.liveBufIndex][y * DISPLAYW + x] = p;
    }

    pub fn cls(self: *Self) void {
        for (0..DISPLAYH) |y| {
            for (0..DISPLAYW) |x| {
                self.bufs[self.liveBufIndex][y * DISPLAYW + x] = CLSPixel;
            }
        }
    }

    pub fn paint(self: *Self) !void {
        // just draw changes to avoid sending excess data to terminal
        const writer = io.getStdOut().writer();

        try writer.print("{s}", .{utils.comptimeCsi("?2026h", .{})});

        for (0..DISPLAYH) |y| {
            for (0..DISPLAYW) |x| {
                const p = self.bufs[self.liveBufIndex][y * DISPLAYW + x];
                const oldp = self.bufs[self.offsBufIndex][y * DISPLAYW + x];
                if (self.forceUpdate or !std.meta.eql(p, oldp)) {
                    try cursor.goTo(writer, x, y);
                    try color.bg256(writer, p.bg);
                    try color.fg256(writer, p.fg);
                    if (p.bold) {
                        try style.bold(writer);
                    } else {
                        try style.noBold(writer);
                    }
                    try writer.print("{c}", .{p.c});
                    self.bufs[self.offsBufIndex][y * DISPLAYW + x] = p;
                }
            }
        }

        try writer.print("{s}", .{utils.comptimeCsi("?2026l", .{})});

        self.forceUpdate = false;

        // flip
        if (self.liveBufIndex == 0) {
            self.liveBufIndex = 1;
            self.offsBufIndex = 0;
        } else {
            self.liveBufIndex = 0;
            self.offsBufIndex = 1;
        }
    }
};

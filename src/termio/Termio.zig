//! Primary terminal IO ("termio") state. This maintains the terminal state,
//! pty, subprocess, etc. This is flexible enough to be used in environments
//! that don't have a pty and simply provides the input/output using raw
//! bytes.
pub const Termio = @This();

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;
const termio = @import("../termio.zig");
const StreamHandler = @import("stream_handler.zig").StreamHandler;
const terminalpkg = @import("../terminal/main.zig");
const global = @import("../global.zig");
const xev = global.xev;
const renderer = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const internal_os = @import("../os/main.zig");
const windows = internal_os.windows;
const configpkg = @import("../config.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_file = @import("../lib/compat/file.zig");

const log = std.log.scoped(.io_exec);

pub const DataCallback = *const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void;

const DataCallbackState = struct {
    callback: ?DataCallback,
    userdata: ?*anyopaque,
};

/// Mutex state argument for queueMessage.
pub const MutexState = enum { locked, unlocked };

/// Allocator
alloc: Allocator,

/// This is the implementation responsible for io.
backend: termio.Backend,

/// The derived configuration for this termio implementation.
config: DerivedConfig,

/// The terminal emulator internal state. This is the abstract "terminal"
/// that manages input, grid updating, etc. and is renderer-agnostic. It
/// just stores internal state about a grid.
terminal: terminalpkg.Terminal,

/// The shared render state
renderer_state: *renderer.State,

/// A handle to wake up the renderer. This hints to the renderer that
/// a repaint should happen. Null for a headless session, which has no renderer
/// thread: every renderer notification below then becomes a structural no-op
/// rather than a send that nothing can ever drain.
renderer_wakeup: ?xev.Async,

/// The mailbox for notifying the renderer of things. Null for a headless
/// session. Set and cleared together with `renderer_wakeup`.
renderer_mailbox: ?*renderer.Thread.Mailbox,

/// Whether this session was created without a renderer thread. Immutable after
/// init — a headless session can never gain a renderer (rebind refuses it) — so
/// hot paths may read this without holding `renderer_endpoint_mutex`, unlike
/// `renderer_mailbox`, which endpoint rebinding mutates under that mutex.
headless: bool,

/// Serializes renderer endpoint reads with renderer thread replacement.
renderer_endpoint_mutex: std.Io.Mutex = .init,

/// The mailbox for communicating with the surface.
surface_mailbox: apprt.surface.Mailbox,

/// Optional callback notified with raw PTY output before terminal parsing.
data_callback_mutex: std.Io.Mutex = .init,
data_callback: ?DataCallback = null,
data_callback_userdata: ?*anyopaque = null,

/// The cached size info
size: renderer.Size,

/// The mailbox implementation to use.
mailbox: termio.Mailbox,

/// The stream parser. This parses the stream of escape codes and so on
/// from the child process and calls callbacks in the stream handler.
terminal_stream: StreamHandler.Stream,

/// Last time the cursor was reset. This is used to prevent message
/// flooding with cursor resets.
last_cursor_reset: ?std.Io.Timestamp = null,

/// Bytes handed to the stream parser so far, counted once the chunk has
/// been parsed. Every route PTY output takes funnels through
/// `processOutputLocked`, and this is only read or written under the
/// renderer state mutex, so a snapshot exported under that mutex pairs
/// its grid with exactly the byte count that produced it.
///
/// One gap: a handler that must wait on a full mailbox drops the mutex
/// mid-chunk, so a snapshot taken then holds a grid ahead of this count
/// by the rest of that chunk.
bytes_processed: u64 = 0,

/// State we have for thread enter. This may be null if we don't need
/// to keep track of any state or if its already been freed.
thread_enter_state: ?*ThreadEnterState = null,

/// The state we need to keep around only until we enter the IO
/// thread. Then we can throw it all away.
const ThreadEnterState = struct {
    arena: ArenaAllocator,

    /// Initial input to send to the subprocess after starting. This
    /// memory is freed once the subprocess start is attempted, even
    /// if it fails, because Exec only starts once.
    input: configpkg.io.RepeatableReadableIO,

    pub fn create(
        alloc: Allocator,
        config: *const configpkg.Config,
    ) !?*ThreadEnterState {
        // If we have no input then we have no thread enter state
        if (config.input.list.items.len == 0) return null;

        // Create our arena allocator
        var arena = ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        // Allocate our ThreadEnterState
        const ptr = try arena_alloc.create(ThreadEnterState);

        // Copy the input from the config
        const input = try config.input.cloneParsed(arena_alloc);

        // Return the initialized state
        ptr.* = .{
            .arena = arena,
            .input = input,
        };
        return ptr;
    }

    pub fn destroy(self: *ThreadEnterState) void {
        self.arena.deinit();
    }

    /// Prepare the inputs for use. Allocations happen on the arena.
    pub fn prepareInput(
        self: *ThreadEnterState,
    ) (Allocator.Error || error{InputNotFound})![]const Input {
        const alloc = self.arena.allocator();

        var inputs: std.ArrayList(Input) = try .initCapacity(
            alloc,
            self.input.list.items.len,
        );
        errdefer for (inputs.items) |item| item.deinit();

        for (self.input.list.items) |item| {
            inputs.appendAssumeCapacity(switch (item) {
                .raw => |v| .{ .string = v },
                .path => |path| file: {
                    const f = std.Io.Dir.cwd().openFile(
                        global.io(),
                        path,
                        .{},
                    ) catch |err| {
                        log.warn("failed to open input file={s} err={}", .{
                            path,
                            err,
                        });
                        return error.InputNotFound;
                    };

                    break :file .{ .file = f };
                },
            });
        }

        return inputs.items;
    }

    const Input = union(enum) {
        string: []const u8,
        file: std.Io.File,

        fn deinit(self: Input) void {
            switch (self) {
                .string => {},
                .file => |f| f.close(global.io()),
            }
        }
    };
};

/// The configuration for this IO that is derived from the main
/// configuration. This must be exported so that we don't need to
/// pass around Config pointers which makes memory management a pain.
/// Convert the vt-xt-checksum-extension config, whose values are named for
/// what they turn on, to the XTCHECKSUM bits, which turn things off.
fn xtChecksumFlags(
    ext: configpkg.Config.XtChecksumExtension,
) terminalpkg.xt_checksum.Flags {
    return .{
        .positive = !ext.negate,
        .no_attributes = !ext.attributes,
        .no_trim = !ext.trim,
        .undrawn = ext.undrawn,
        .full = ext.full,
    };
}

pub const DerivedConfig = struct {
    arena: ArenaAllocator,

    palette: terminalpkg.color.Palette,
    image_storage_limit: usize,
    cursor_style: terminalpkg.CursorStyle,
    cursor_blink: ?bool,
    cursor_color: ?configpkg.Config.TerminalColor,
    foreground: configpkg.Config.Color,
    background: configpkg.Config.Color,
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,
    clipboard_write: configpkg.ClipboardAccess,
    clipboard_write_limit: usize,
    enquiry_response: []const u8,
    xt_checksum_report: bool,
    xt_checksum_extension: terminalpkg.xt_checksum.Flags,
    conditional_state: configpkg.ConditionalState,
    scrollback_compression: bool,

    pub fn init(
        alloc_gpa: Allocator,
        config: *const configpkg.Config,
    ) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const palette: terminalpkg.color.Palette = palette: {
            if (config.@"palette-generate") generate: {
                if (config.palette.mask.findFirstSet() == null) {
                    // If the user didn't set any values manually, then
                    // we're using the default palette and we don't need
                    // to apply the generation code to it.
                    break :generate;
                }

                break :palette terminalpkg.color.generate256Color(config.palette.value, config.palette.mask, config.background.toTerminalRGB(), config.foreground.toTerminalRGB(), config.@"palette-harmonious");
            }

            break :palette config.palette.value;
        };

        return .{
            .palette = palette,
            .image_storage_limit = config.@"image-storage-limit",
            .cursor_style = config.@"cursor-style",
            .cursor_blink = config.@"cursor-style-blink",
            .cursor_color = config.@"cursor-color",
            .foreground = config.foreground,
            .background = config.background,
            .osc_color_report_format = config.@"osc-color-report-format",
            .clipboard_write = config.@"clipboard-write",
            .clipboard_write_limit = config.@"clipboard-write-limit-bytes".value,
            .enquiry_response = try alloc.dupe(u8, config.@"enquiry-response"),
            .xt_checksum_report = config.@"vt-xt-checksum-report",
            .xt_checksum_extension = xtChecksumFlags(config.@"vt-xt-checksum-extension"),
            .conditional_state = config._conditional_state,
            .scrollback_compression = config.@"scrollback-compression",

            // This has to be last so that we copy AFTER the arena allocations
            // above happen (Zig assigns in order).
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        self.arena.deinit();
    }
};

/// Initialize the termio state.
///
/// This will also start the child process if the termio is configured
/// to run a child process.
pub fn init(self: *Termio, alloc: Allocator, opts: termio.Options) !void {
    // The default terminal modes based on our config.
    const default_modes: terminalpkg.ModePacked = modes: {
        var modes: terminalpkg.ModePacked = .{};

        // Setup our initial grapheme cluster support if enabled. We use a
        // switch to ensure we get a compiler error if more cases are added.
        switch (opts.full_config.@"grapheme-width-method") {
            .unicode => modes.grapheme_cluster = true,
            .legacy => {},
        }

        // Set default cursor blink settings
        modes.cursor_blinking = opts.config.cursor_blink orelse true;

        break :modes modes;
    };

    // Create our terminal
    var term = try terminalpkg.Terminal.init(global.io(), alloc, opts: {
        const grid_size = opts.size.grid();
        break :opts .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .max_scrollback_bytes = opts.full_config.@"scrollback-limit-bytes".optional(),
            .max_scrollback_lines = opts.full_config.@"scrollback-limit-lines".optional(),
            .default_modes = default_modes,
            .default_cursor_style = opts.config.cursor_style,
            .default_cursor_blink = opts.config.cursor_blink,
            .default_xt_checksum = opts.config.xt_checksum_extension,
            .colors = .{
                .background = .init(opts.config.background.toTerminalRGB()),
                .foreground = .init(opts.config.foreground.toTerminalRGB()),
                .cursor = cursor: {
                    const color = opts.config.cursor_color orelse break :cursor .unset;
                    const rgb = color.toTerminalRGB() orelse break :cursor .unset;
                    break :cursor .init(rgb);
                },
                .palette = .default,
            },
            .kitty_image_storage_limit = opts.config.image_storage_limit,
            .kitty_image_loading_limits = .allWithTempDir(global.tmpDirPath()),
        };
    });
    errdefer term.deinit(alloc);

    // The default palette may be an allocator-owned copy, so it is set
    // once the terminal owns its memory and can release it on deinit.
    try term.colors.palette.changeDefault(alloc, opts.config.palette);

    // Setup our terminal size in pixels for certain requests.
    term.width_px = term.cols * opts.size.cell.width;
    term.height_px = term.rows * opts.size.cell.height;

    // Setup our backend.
    var backend = opts.backend;
    backend.initTerminal(&term);

    // Create our stream handler. This points to memory in self so it
    // isn't safe to use until self.* is set.
    const handler: StreamHandler = .{
        .alloc = alloc,
        .termio_mailbox = &self.mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .renderer_endpoint_mutex = &self.renderer_endpoint_mutex,
        .size = &self.size,
        .terminal = &self.terminal,
        .osc_color_report_format = opts.config.osc_color_report_format,
        .clipboard_write = opts.config.clipboard_write,
        .clipboard_write_limit = opts.config.clipboard_write_limit,
        .enquiry_response = opts.config.enquiry_response,
        .xt_checksum_report = opts.config.xt_checksum_report,
    };

    const thread_enter_state = try ThreadEnterState.create(
        alloc,
        opts.full_config,
    );

    self.* = .{
        .alloc = alloc,
        .terminal = term,
        .config = opts.config,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .headless = opts.renderer_mailbox == null,
        .renderer_endpoint_mutex = .init,
        .surface_mailbox = opts.surface_mailbox,
        .size = opts.size,
        .backend = backend,
        .mailbox = opts.mailbox,
        .terminal_stream = .init(.{
            .allocator = alloc,
            .handler = handler,
        }),
        .thread_enter_state = thread_enter_state,
    };
}

pub fn deinit(self: *Termio) void {
    self.backend.deinit();
    self.terminal.deinit(self.alloc);
    self.config.deinit();
    self.mailbox.deinit(self.alloc);

    // Clear any StreamHandler state
    self.terminal_stream.deinit();

    // Clear any initial state if we have it
    if (self.thread_enter_state) |v| v.destroy();
}

pub fn threadEnter(
    self: *Termio,
    thread: *termio.Thread,
    data: *ThreadData,
) !void {
    // Always free our thread enter state when we're done.
    defer if (self.thread_enter_state) |v| {
        v.destroy();
        self.thread_enter_state = null;
    };

    // If we have thread enter state then we're going to validate
    // and set that all up now so that we can error before we actually
    // start the command and pty.
    const inputs: ?[]const ThreadEnterState.Input = if (self.thread_enter_state) |v|
        try v.prepareInput()
    else
        null;
    defer if (inputs) |items| {
        for (items) |input| input.deinit();
    };

    data.* = .{
        .alloc = self.alloc,
        .loop = &thread.loop,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .mailbox = &self.mailbox,
        .backend = undefined, // Backend must replace this on threadEnter
    };

    // Setup our backend
    try self.backend.threadEnter(self.alloc, self, data);
    errdefer self.backend.threadExit(data);

    // If we have inputs, then queue them all up.
    for (inputs orelse &.{}) |input| switch (input) {
        .string => |v| self.queueWrite(data, v, false) catch |err| {
            log.warn("failed to queue input string err={}", .{err});
            return error.InputFailed;
        },
        .file => |f| {
            const contents = compat_file.readToEndAlloc(
                f,
                self.alloc,
                10 * 1024 * 1024, // 10 MiB max
            ) catch |err| {
                log.warn("failed to read input file err={}", .{err});
                return error.InputFailed;
            };
            defer self.alloc.free(contents);

            self.queueWrite(data, contents, false) catch |err| {
                log.warn("failed to queue input file err={}", .{err});
                return error.InputFailed;
            };
        },
    };
}

pub fn threadExit(self: *Termio, data: *ThreadData) void {
    self.backend.threadExit(data);
}

/// Send a message to the mailbox. Depending on the mailbox type in use
/// this may process now or it may just enqueue and process later.
///
/// This will also notify the mailbox thread to process the message. If
/// you're sending a lot of messages, it may be more efficient to use
/// the mailbox directly and then call notify separately.
pub fn queueMessage(
    self: *Termio,
    msg: termio.Message,
    mutex: MutexState,
) void {
    self.mailbox.send(msg, switch (mutex) {
        .locked => self.renderer_state.mutex,
        .unlocked => null,
    });
    self.mailbox.notify();
}

/// Process PTY output supplied by a host-managed embedder. Processing this via
/// the IO mailbox preserves ordering with earlier resize/focus messages while
/// still returning only after the bytes have been parsed.
pub fn processOutputBlocking(
    self: *Termio,
    data: []const u8,
    notify_screen_change: bool,
) !void {
    if (data.len == 0) return;

    if (try termio.Thread.processOutputOnCurrentThread(
        self,
        data,
        notify_screen_change,
    )) return;

    var output: termio.Message.BlockingOutput = .{
        .data = data,
        .notify_screen_change = notify_screen_change,
    };
    if (!self.mailbox.sendAndNotifyBlocking(.{
        .pty_output_blocking = &output,
    })) return error.TermioMailboxUnavailable;
    try output.wait();
}

/// Wait until this terminal's IO thread has processed every message queued before this call.
///
/// The message carries nothing and its handler does nothing: it neither parses bytes nor touches the
/// terminal, so it is safe to issue at any moment, including while the stream parser sits mid-sequence.
/// That is the point of it — a host-managed embedder that has queued input needs to know when that
/// input has been handed to its receive-buffer callback, and injecting synthetic bytes to find out
/// would feed the parser (a DCS passthrough state forwards them, a partial UTF-8 codepoint is
/// invalidated by them).
///
/// Refuses to run on the IO thread itself, where waiting for that thread cannot complete.
pub fn syncBlocking(self: *Termio) !void {
    if (termio.Thread.isCurrentThread(self)) return error.TermioSyncOnIoThread;

    var sync: termio.Message.BlockingSync = .{};
    if (!self.mailbox.sendAndNotifyBlocking(.{
        .sync_blocking = &sync,
    })) return error.TermioMailboxUnavailable;
    try sync.wait();
}

/// Queue a host-managed process exit. This must go through the IO mailbox so
/// prior host output is parsed before the app observes process termination.
pub fn queueProcessExit(self: *Termio, exit_code: u32, runtime_ms: u64) void {
    if (termio.Thread.queueProcessExitOnCurrentThread(
        self,
        exit_code,
        runtime_ms,
    ) catch |err| {
        log.err("error processing host-managed process exit err={}", .{err});
        return;
    }) return;

    self.queueMessage(.{
        .process_exit = .{
            .exit_code = exit_code,
            .runtime_ms = runtime_ms,
        },
    }, .unlocked);
}

/// Set the callback notified with raw PTY output before terminal parsing.
pub fn setDataCallback(
    self: *Termio,
    callback: ?DataCallback,
    userdata: ?*anyopaque,
) void {
    self.data_callback_mutex.lockUncancelable(global.io());
    defer self.data_callback_mutex.unlock(global.io());

    self.data_callback = callback;
    self.data_callback_userdata = userdata;
}

fn dataCallback(self: *Termio) DataCallbackState {
    self.data_callback_mutex.lockUncancelable(global.io());
    defer self.data_callback_mutex.unlock(global.io());

    return .{
        .callback = self.data_callback,
        .userdata = self.data_callback_userdata,
    };
}

/// Queue a write directly to the pty.
///
/// If you're using termio.Thread, this must ONLY be called from the
/// mailbox thread. If you're not on the thread, use queueMessage with
/// mailbox messages instead.
///
/// If you're not using termio.Thread, this is not threadsafe.
pub inline fn queueWrite(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    try self.backend.queueWrite(self.alloc, td, data, linefeed);
}

/// Retarget renderer notifications to a replacement renderer thread.
pub fn setRendererEndpoint(
    self: *Termio,
    renderer_wakeup: xev.Async,
    renderer_mailbox: *renderer.Thread.Mailbox,
) void {
    self.renderer_endpoint_mutex.lockUncancelable(global.io());
    defer self.renderer_endpoint_mutex.unlock(global.io());

    self.renderer_wakeup = renderer_wakeup;
    self.renderer_mailbox = renderer_mailbox;
    self.terminal_stream.handler.renderer_wakeup = renderer_wakeup;
    self.terminal_stream.handler.renderer_mailbox = renderer_mailbox;
}

/// Retarget renderer notifications and move messages still queued on the
/// previous renderer thread into the replacement mailbox.
pub fn setRendererEndpointAndDrain(
    self: *Termio,
    renderer_wakeup: xev.Async,
    renderer_mailbox: *renderer.Thread.Mailbox,
    old_renderer_thread: *renderer.Thread,
) void {
    self.renderer_endpoint_mutex.lockUncancelable(global.io());
    defer self.renderer_endpoint_mutex.unlock(global.io());

    self.renderer_wakeup = renderer_wakeup;
    self.renderer_mailbox = renderer_mailbox;
    self.terminal_stream.handler.renderer_wakeup = renderer_wakeup;
    self.terminal_stream.handler.renderer_mailbox = renderer_mailbox;
    old_renderer_thread.drainMailboxTo(renderer_mailbox);
}

/// Wake this session's scrollback compression scheduler.
///
/// A rendered session schedules compression on its renderer thread, which wakes
/// on every terminal mutation, so it has no scheduler here and this is a flag
/// check. A headless session has no renderer thread at all, so its IO thread
/// owns the scheduler and this shared parse path is what signals it. The flag
/// is immutable, so this hot path stays lock-free while renderer endpoint
/// rebinding mutates `renderer_mailbox` under the endpoint mutex.
fn wakeCompression(self: *Termio) void {
    if (!self.headless) return;
    termio.Thread.wakeCompressionForTermio(self);
}

/// Notify the current renderer endpoint.
pub fn notifyRenderer(self: *Termio) !void {
    self.renderer_endpoint_mutex.lockUncancelable(global.io());
    defer self.renderer_endpoint_mutex.unlock(global.io());

    const wakeup = self.renderer_wakeup orelse return;
    try wakeup.notify();
}

/// Send a renderer message without blocking endpoint replacement.
fn sendRendererMessage(self: *Termio, msg: renderer.Message) void {
    while (true) {
        self.renderer_endpoint_mutex.lockUncancelable(global.io());
        // A headless session has no renderer to drain this mailbox, so the
        // retry below would spin forever and hang the IO thread (and, through
        // processOutputBlocking, the host's PTY reader with it).
        const mailbox = self.renderer_mailbox orelse {
            self.renderer_endpoint_mutex.unlock(global.io());
            return;
        };
        if (mailbox.push(global.io(), msg, .{ .instant = {} }) > 0) {
            self.renderer_wakeup.?.notify() catch {};
            self.renderer_endpoint_mutex.unlock(global.io());
            return;
        }

        self.renderer_wakeup.?.notify() catch |err| {
            log.warn("failed to notify renderer err={}", .{err});
        };
        self.renderer_endpoint_mutex.unlock(global.io());
        std.Io.sleep(global.io(), .fromMilliseconds(1), .awake) catch {};
    }
}

/// Update the configuration.
pub fn changeConfig(self: *Termio, td: *ThreadData, config: *DerivedConfig) !void {
    // The remainder of this function is modifying terminal state or
    // the read thread data, all of which requires holding the renderer
    // state lock.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // Deinit our old config. We do this in the lock because the
    // stream handler may be referencing the old config (i.e. enquiry resp)
    self.config.deinit();
    self.config = config.*;

    // Update our stream handler. The stream handler uses the same
    // renderer mutex so this is safe to do despite being executed
    // from another thread.
    self.terminal_stream.handler.changeConfig(&self.config);
    td.backend.changeConfig(&self.config);

    // Update the configuration that we know about.
    //
    // Specific things we don't update:
    //   - command, working-directory: we never restart the underlying
    //   process so we don't care or need to know about these.

    // Update the default palette. A config change must not fail here, so
    // if we can't allocate the copy of the configured palette we fall back
    // to the built-in default, which never allocates.
    self.terminal.colors.palette.changeDefault(
        self.alloc,
        config.palette,
    ) catch |err| {
        log.warn("error changing default palette, using built-in default err={}", .{err});
        self.terminal.colors.palette.resetDefault(self.alloc);
    };
    self.terminal.flags.dirty.palette = true;

    // Update all our other colors
    self.terminal.colors.background.default = config.background.toTerminalRGB();
    self.terminal.colors.foreground.default = config.foreground.toTerminalRGB();
    self.terminal.colors.cursor.default = cursor: {
        const color = config.cursor_color orelse break :cursor null;
        break :cursor color.toTerminalRGB() orelse break :cursor null;
    };

    // Set the image limits
    self.terminal.setKittyGraphicsSizeLimit(self.alloc, config.image_storage_limit);
    self.terminal.setKittyGraphicsLoadingLimits(.allWithTempDir(global.tmpDirPath()));

    // The config could have changed any of our colors so update mode 2031.
    // This is written directly rather than queued as a color_scheme_report
    // message because we're on the io thread, the only reader of our
    // mailbox: if the mailbox were full, queueing would wait forever.
    self.colorSchemeReportLocked(td, false) catch |err| {
        log.warn("error sending color scheme report err={}", .{err});
    };
}

/// Resize the terminal.
pub fn resize(
    self: *Termio,
    td: *ThreadData,
    size: renderer.Size,
) !void {
    self.size = size;
    const grid_size = size.grid();

    var report_size = false;

    // Enter the critical area that we want to keep small
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // Resizing the pty can immediately wake the shell with SIGWINCH.
        // Hold the same lock used by processOutput before notifying it, so
        // its redraw cannot be parsed against the old terminal dimensions.
        // Host-managed resize callbacks run after this critical area (see
        // resizeAfterTerminal below) because hosts may synchronously feed
        // output back into Ghostty, which takes this lock.
        try self.backend.resizeBeforeTerminal(grid_size, size.terminal());

        // Update the size of our terminal state
        try self.terminal.resize(
            self.alloc,
            .{
                .cols = grid_size.columns,
                .rows = grid_size.rows,
                .cell_size_px = .{
                    .width = self.size.cell.width,
                    .height = self.size.cell.height,
                },
            },
        );

        // Capture the mode that was active for this resize. The report write is
        // delayed until host-managed resize callbacks have run.
        report_size = self.terminal.modes.get(.in_band_size_reports);
    }

    // Mail the renderer so that it can update the GPU and re-render
    self.sendRendererMessage(.{ .resize = size });

    // Notify host-managed backends after the terminal grid and renderer resize
    // message are updated so synchronous host output parses against the new
    // dimensions.
    try self.backend.resizeAfterTerminal(grid_size, size.terminal());

    // In-band size reports must be emitted after host-managed resize callbacks
    // so the host-owned PTY has its winsize updated before receiving the report.
    if (report_size and self.backend.isHostManaged()) {
        report_size = report_size: {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());

            break :report_size self.terminal.modes.get(.in_band_size_reports);
        };
    }
    if (report_size) {
        try self.sizeReport(td, .mode_2048);
    }
}

/// Make a size report.
pub fn sizeReport(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    try self.sizeReportLocked(td, style);
}

fn sizeReportLocked(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    const grid_size = self.size.grid();
    const report_size: terminalpkg.size_report.Size = .{
        .rows = grid_size.rows,
        .columns = grid_size.columns,
        .cell_width = self.size.cell.width,
        .cell_height = self.size.cell.height,
    };

    // 1024 bytes should be enough for size report since report
    // in columns and pixels.
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.size_report.encode(
        &writer,
        style,
        report_size,
    );

    try self.queueWrite(td, writer.buffered(), false);
}

/// Reset the synchronized output mode. This is usually called by timer
/// expiration from the termio thread.
pub fn resetSynchronizedOutput(self: *Termio) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.modes.set(.synchronized_output, false);

    self.renderer_endpoint_mutex.lockUncancelable(global.io());
    defer self.renderer_endpoint_mutex.unlock(global.io());

    if (self.renderer_wakeup) |wakeup| wakeup.notify() catch {};
}

/// Clear the screen.
pub fn clearScreen(self: *Termio, td: *ThreadData, history: bool) !void {
    if (history and self.backend.isHostManaged()) return self.clearScreenAsOutput(td);

    var send_form_feed = false;

    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // If we're on the alternate screen, we do not clear. Since this is an
        // emulator-level screen clear, this messes up the running programs
        // knowledge of where the cursor is and causes rendering issues. So,
        // for alt screen, we do nothing.
        if (self.terminal.screens.active_key == .alternate) return;

        // Clear our selection
        self.terminal.screens.active.clearSelection();

        // Away from a prompt this physically erases the rows above the
        // cursor, shifting the rows that remain, and `history` erases the
        // scrollback: a renumbering even when the scrollback is kept.
        self.terminal.bumpHistoryEpoch();

        // If we're not at a prompt, we just delete above the cursor.
        if (!self.terminal.cursorIsAtPrompt()) {
            // Clear our scrollback
            if (history) self.terminal.eraseDisplay(.scrollback, false);

            if (self.terminal.screens.active.cursor.y > 0) {
                self.terminal.screens.active.eraseActive(
                    self.terminal.screens.active.cursor.y - 1,
                );
            }

            // Clear all Kitty graphics state for this screen. This copies
            // Kitty's behavior when Cmd+K deletes all Kitty graphics. I
            // didn't spend time researching whether it only deletes Kitty
            // graphics that are placed above the cursor or if it deletes
            // all of them. We delete all of them for now but if this behavior
            // isn't fully correct we should fix this later.
            self.terminal.screens.active.kitty_images.delete(
                self.terminal.io(),
                self.terminal.screens.active.alloc,
                &self.terminal,
                .{ .all = true },
            );
        } else {
            // At a prompt, we want to first fully clear the screen, and then after
            // send a FF (0x0C) to the shell so that it can repaint the screen.
            //
            // Here a complete erase scrolls the screen into the scrollback
            // rather than erasing it (see Terminal.eraseDisplay), so the
            // scrollback must be erased after the screen. Erasing it first
            // would leave the screen behind in the scrollback.
            self.terminal.eraseDisplay(.complete, false);
            if (history) self.terminal.eraseDisplay(.scrollback, false);
            send_form_feed = true;
        }
    }

    self.notifyScreenChange();

    if (send_form_feed) {
        // If we reached here it means we're at a prompt, so we send a form-feed.
        try self.queueWrite(td, &[_]u8{0x0C}, false);
    }
}

/// Fork-owned. `clearScreen` for a host-managed terminal: the same clear,
/// performed as escape bytes fed through the host output path (see
/// `terminal/clear_screen.zig`). The bytes reach the host's data callback, the
/// parser and `bytes_processed` together, in order with PTY output, so a
/// transcript the host keeps of consumed bytes replays to this screen.
fn clearScreenAsOutput(self: *Termio, td: *ThreadData) !void {
    var buf: [terminalpkg.clear_screen.max_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const outcome = outcome: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // The terminal changes only on this thread, so the bytes built here
        // still describe the screen when they are processed below.
        const written = try terminalpkg.clear_screen.write(&self.terminal, &writer);
        if (written == .skipped) return;
        self.terminal.screens.active.clearSelection();
        break :outcome written;
    };

    // The bytes enter the parser wherever it stands. When the last PTY chunk
    // split an escape sequence or a UTF-8 character (only while a program is
    // writing), the clear's leading ESC ends it, the clear still applies, and
    // the rest of the program's sequence prints as text until it repaints.
    // Accepted: waiting for a parser boundary would need a pending-clear state
    // here and on every host that replays the bytes, for a one-time glitch in a
    // race this narrow.
    self.processOutput(writer.buffered());

    // The shell repaints its prompt in answer to a form feed.
    if (outcome == .cleared_at_prompt) try self.queueWrite(td, &[_]u8{0x0C}, false);
}

/// Scroll the viewport
pub fn scrollViewport(
    self: *Termio,
    scroll: terminalpkg.Terminal.ScrollViewport,
) void {
    const screen_changed = changed: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        const before = self.terminal.screens.active.pages.getTopLeft(.viewport);
        self.terminal.scrollViewport(scroll);
        const after = self.terminal.screens.active.pages.getTopLeft(.viewport);
        break :changed !before.eql(after);
    };

    if (screen_changed) self.notifyScreenChange();
}

/// Jump the viewport to the prompt.
pub fn jumpToPrompt(self: *Termio, delta: isize) !void {
    const screen_changed = changed: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        const before = self.terminal.screens.active.pages.getTopLeft(.viewport);
        self.terminal.screens.active.scroll(.{ .delta_prompt = delta });
        const after = self.terminal.screens.active.pages.getTopLeft(.viewport);
        break :changed !before.eql(after);
    };

    if (screen_changed) self.notifyScreenChange();

    self.renderer_endpoint_mutex.lockUncancelable(global.io());
    defer self.renderer_endpoint_mutex.unlock(global.io());

    if (self.renderer_wakeup) |wakeup| try wakeup.notify();
}

/// Called when focus is gained or lost (when focus events are enabled)
pub fn focusGained(self: *Termio, td: *ThreadData, focused: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    const focus_event = self.renderer_state.terminal.modes.get(.focus_event);
    self.renderer_state.mutex.unlock(global.io());

    // If we have focus events enabled, we send the focus event.
    if (focus_event) {
        var buf: [terminalpkg.focus.max_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        terminalpkg.focus.encode(&writer, if (focused) .gained else .lost) catch |err| {
            log.err("error encoding focus event err={}", .{err});
            return;
        };
        try self.queueWrite(td, writer.buffered(), false);
    }

    // We always notify our backend of focus changes.
    try self.backend.focusGained(td, focused);
}

/// Process output from the pty. This is the manual API that users can
/// call with pty data but it is also called by the read thread when using
/// an exec subprocess.
pub fn processOutput(self: *Termio, buf: []const u8) void {
    self.processOutputWithScreenChange(buf, true);
}

/// Process output while capturing any termio messages generated by terminal
/// parsing. Capture state is thread-local so concurrent PTY readers cannot
/// observe or write to the caller-owned message list even if parsing drops the
/// renderer state lock.
pub fn processOutputCaptureMessages(
    self: *Termio,
    buf: []const u8,
    notify_screen_change: bool,
    messages: *std.ArrayListUnmanaged(termio.Message),
) void {
    const data_callback = self.dataCallback();
    if (data_callback.callback) |callback| {
        callback(data_callback.userdata, buf.ptr, buf.len);
    }

    // Registered before the state lock so it runs after the unlock: the wake
    // reads the terminal's activity token under a try-lock and would otherwise
    // always find it contended.
    defer self.wakeCompression();

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    const handler = &self.terminal_stream.handler;
    handler.beginTermioMessageCapture(messages);
    handler.termio_messaged = false;
    defer {
        handler.endTermioMessageCapture();
        handler.termio_messaged = false;
    }

    self.processOutputLocked(buf, notify_screen_change);
}

/// Process output without queueing an app-thread screen-change notification.
/// Callers use this when they report the session mutation synchronously.
pub fn processOutputNoScreenChange(self: *Termio, buf: []const u8) void {
    self.processOutputWithScreenChange(buf, false);
}

fn processOutputWithScreenChange(
    self: *Termio,
    buf: []const u8,
    notify_screen_change: bool,
) void {
    const data_callback = self.dataCallback();
    if (data_callback.callback) |callback| {
        callback(data_callback.userdata, buf.ptr, buf.len);
    }

    // We are modifying terminal state from here on out and we need
    // the lock to grab our read data. The compression wake is registered first
    // so it runs after the unlock; see processOutputCaptureMessages.
    defer self.wakeCompression();
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.processOutputLocked(buf, notify_screen_change);
}

/// Process output from readdata but the lock is already held.
fn processOutputLocked(
    self: *Termio,
    buf: []const u8,
    notify_screen_change: bool,
) void {
    // Schedule a render. We can call this first because we have the lock.
    self.terminal_stream.handler.queueRender() catch |err| {
        log.warn("error queueing render for terminal output err={}", .{err});
    };

    // Whenever a character is typed, we ensure the cursor is in the
    // non-blink state so it is rendered if visible. If we're under
    // HEAVY read load, we don't want to send a ton of these so we
    // use a timer under the covers
    const now = std.Io.Timestamp.now(global.io(), .awake);
    cursor_reset: {
        if (self.last_cursor_reset) |last| {
            if (last.durationTo(now).toMilliseconds() <= 500) {
                break :cursor_reset;
            }
        }

        self.last_cursor_reset = now;
        self.renderer_endpoint_mutex.lockUncancelable(global.io());
        defer self.renderer_endpoint_mutex.unlock(global.io());

        const mailbox = self.renderer_mailbox orelse break :cursor_reset;
        _ = mailbox.push(global.io(), .{
            .reset_cursor_blink = {},
        }, .{ .instant = {} });
    }

    // If we have an inspector, we enter SLOW MODE because we need to
    // process a byte at a time alternating between the inspector handler
    // and the termio handler. This is very slow compared to our optimizations
    // below but at least users only pay for it if they're using the inspector.
    if (self.renderer_state.inspector) |insp| {
        for (buf, 0..) |byte, i| {
            insp.recordPtyRead(
                self.alloc,
                &self.terminal,
                buf[i .. i + 1],
            ) catch |err| {
                log.err("error recording pty read in inspector err={}", .{err});
            };

            self.terminal_stream.next(byte);
        }
    } else {
        self.terminal_stream.nextSlice(buf);
    }
    self.bytes_processed += buf.len;

    // If our stream handling caused messages to be sent to the mailbox
    // thread, then we need to wake it up so that it processes them.
    if (self.terminal_stream.handler.termio_messaged) {
        self.terminal_stream.handler.termio_messaged = false;
        self.mailbox.notify();
    }

    if (notify_screen_change) self.notifyScreenChange();
}

fn notifyScreenChange(self: *Termio) void {
    if (comptime !@hasDecl(apprt.runtime.Surface, "notifyOwnerSessionScreenChange")) return;
    if (!self.surface_mailbox.surface.queueScreenChangeNotification()) return;

    // This is a coalesced hint for session state consumers. If the app
    // mailbox is full, the failed push still wakes the app thread and
    // App.drainMailbox will flush the pending notification without blocking
    // the IO thread.
    _ = self.surface_mailbox.push(.screen_change, .{ .instant = {} });
}

/// Sends a DSR response for the current color scheme to the pty.
/// Record a Kitty clipboard protocol session grant so future requests
/// carrying the password skip the permission prompt.
pub fn kittyClipboardGrant(
    self: *Termio,
    pw: []const u8,
    dir: terminalpkg.kitty.clipboard.Grants.Direction,
) error{OutOfMemory}!void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.terminal_stream.handler.kittyClipboardGrant(pw, dir);
}

pub fn colorSchemeReport(self: *Termio, td: *ThreadData, force: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.colorSchemeReportLocked(td, force);
}

pub fn colorSchemeReportLocked(self: *Termio, td: *ThreadData, force: bool) !void {
    if (!force and !self.renderer_state.terminal.modes.get(.report_color_scheme)) {
        return;
    }
    const scheme: terminalpkg.device_status.ColorScheme = switch (self.config.conditional_state.theme) {
        .light => .light,
        .dark => .dark,
    };

    var buf: [terminalpkg.device_status.max_color_scheme_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeColorSchemeReport(&writer, scheme);
    try self.queueWrite(td, writer.buffered(), false);
}

/// Sends a visibility report to the pty. Unforced reports are only sent while
/// DEC mode 2033 is enabled.
pub fn visibilityReport(
    self: *Termio,
    td: *ThreadData,
    visible: bool,
    force: bool,
) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (!force and !self.renderer_state.terminal.modes.get(.report_visibility)) {
        return;
    }

    var buf: [terminalpkg.device_status.max_visibility_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeVisibilityReport(
        &writer,
        if (visible) .potentially_visible else .not_visible,
    );
    try self.queueWrite(td, writer.buffered(), false);
}

/// ThreadData is the data created and stored in the termio thread
/// when the thread is started and destroyed when the thread is
/// stopped.
///
/// All of the fields in this struct should only be read/written by
/// the termio thread. As such, a lock is not necessary.
pub const ThreadData = struct {
    /// Allocator used for the event data
    alloc: Allocator,

    /// The event loop associated with this thread. This is owned by
    /// the Thread but we have a pointer so we can queue new work to it.
    loop: *xev.Loop,

    /// The shared render state
    renderer_state: *renderer.State,

    /// Mailboxes for different threads
    surface_mailbox: apprt.surface.Mailbox,

    /// Data associated with the backend implementation (i.e. pty/exec state)
    backend: termio.backend.ThreadData,
    mailbox: *termio.Mailbox,

    pub fn deinit(self: *ThreadData) void {
        self.backend.deinit(self.alloc);
        self.* = undefined;
    }
};

/// Get information about the process(es) attached to the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Termio, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.backend.getProcessInfo(info);
}

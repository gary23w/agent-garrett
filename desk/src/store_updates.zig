//! Query Microsoft Store from the owning window, without blocking the event loop
//! on the asynchronous result. Store installs never use portable release assets.
//! ABI: Windows.Services.Store.IStoreContext, IAsyncOperation, IVectorView.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const abi: std.builtin.CallingConvention = if (windows) .winapi else .c;
const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const statics = Guid{ .a = 0x9c06ee5f, .b = 0x15c0, .c = 0x4e72, .d = .{ 0x93, 0x30, 0xd6, 0x19, 0x1c, 0xeb, 0xd1, 0x9c } };
const with_window = Guid{ .a = 0x3e68d4bd, .b = 0x7135, .c = 0x4d10, .d = .{ 0x80, 0x18, 0x9f, 0xb6, 0xd9, 0xf3, 0x3f, 0xa1 } };
const async_info = Guid{ .a = 0x36, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };

const Runtime = struct {
    handle: *anyopaque,
    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(abi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(lib: *anyopaque, name: [*:0]const u8) callconv(abi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(lib: *anyopaque) callconv(abi) i32;

    fn open() !Runtime {
        if (!windows) return error.NoRuntime;
        const name = std.unicode.utf8ToUtf16LeStringLiteral("combase.dll");
        return .{ .handle = LoadLibraryExW(name, null, 0x800) orelse return error.NoRuntime }; // SYSTEM32
    }
    fn lookup(self: Runtime, comptime T: type, name: [*:0]const u8) ?T {
        if (!windows) return null;
        return @ptrCast(@alignCast(GetProcAddress(self.handle, name) orelse return null));
    }
    fn close(self: Runtime) void {
        if (windows) _ = FreeLibrary(self.handle);
    }
};

const Interface = extern struct {
    vtable: [*]const *const anyopaque,

    fn release(self: *Interface) void {
        const f: *const fn (*Interface) callconv(abi) u32 = @ptrCast(@alignCast(self.vtable[2]));
        _ = f(self);
    }
    fn query(self: *Interface, guid: *const Guid) !*Interface {
        const f: *const fn (*Interface, *const Guid, *?*Interface) callconv(abi) i32 = @ptrCast(@alignCast(self.vtable[0]));
        var obj: ?*Interface = null;
        if (f(self, guid, &obj) < 0) return error.NoInterface;
        return obj orelse error.NoInterface;
    }
    fn object(self: *Interface, comptime slot: usize) !*Interface {
        const f: *const fn (*Interface, *?*Interface) callconv(abi) i32 = @ptrCast(@alignCast(self.vtable[slot]));
        var obj: ?*Interface = null;
        if (f(self, &obj) < 0) return error.StoreUnavailable;
        return obj orelse error.StoreUnavailable;
    }
    fn number(self: *Interface, comptime slot: usize) !u32 {
        const f: *const fn (*Interface, *u32) callconv(abi) i32 = @ptrCast(@alignCast(self.vtable[slot]));
        var value: u32 = 0;
        if (f(self, &value) < 0) return error.StoreUnavailable;
        return value;
    }
};

pub const Check = struct {
    runtime: Runtime,
    uninit: *const fn () callconv(abi) void,
    op: *Interface,
    info: *Interface,

    pub fn begin(hwnd: ?*anyopaque) !Check {
        if (!windows or hwnd == null) return error.NoStoreWindow;
        const dll = try Runtime.open();
        errdefer dll.close();
        const init = dll.lookup(*const fn (u32) callconv(abi) i32, "RoInitialize") orelse return error.NoRuntime;
        const uninit = dll.lookup(*const fn () callconv(abi) void, "RoUninitialize") orelse return error.NoRuntime;
        const create = dll.lookup(*const fn ([*]const u16, u32, *?*anyopaque) callconv(abi) i32, "WindowsCreateString") orelse return error.NoRuntime;
        const destroy = dll.lookup(*const fn (?*anyopaque) callconv(abi) i32, "WindowsDeleteString") orelse return error.NoRuntime;
        const factory = dll.lookup(*const fn (?*anyopaque, *const Guid, *?*Interface) callconv(abi) i32, "RoGetActivationFactory") orelse return error.NoRuntime;
        if (init(0) < 0 and init(1) < 0) return error.NoRuntime;
        errdefer uninit();
        const class = std.unicode.utf8ToUtf16LeStringLiteral("Windows.Services.Store.StoreContext");
        var text: ?*anyopaque = null;
        if (create(class, class.len, &text) < 0) return error.NoRuntime;
        defer _ = destroy(text);
        var obj: ?*Interface = null;
        if (factory(text, &statics, &obj) < 0) return error.NoStoreContext;
        const activation = obj orelse return error.NoStoreContext;
        defer activation.release();
        const context = try activation.object(6); // IStoreContextStatics.GetDefault
        defer context.release();
        const window = try context.query(&with_window);
        defer window.release();
        const attach: *const fn (*Interface, ?*anyopaque) callconv(abi) i32 = @ptrCast(@alignCast(window.vtable[3]));
        if (attach(window, hwnd) < 0) return error.NoStoreWindow;
        const op = try context.object(23); // IStoreContext.GetAppAndOptionalStorePackageUpdatesAsync
        errdefer op.release();
        return .{ .runtime = dll, .uninit = uninit, .op = op, .info = try op.query(&async_info) };
    }

    pub fn poll(self: *Check) !?bool {
        switch (try self.info.number(7)) { // IAsyncInfo.Status
            0 => return null,
            1 => {},
            else => return error.StoreUnavailable,
        }
        const results = try self.op.object(8); // IAsyncOperation.GetResults
        defer results.release();
        return (try results.number(7)) > 0; // IVectorView.Size
    }

    pub fn close(self: *Check) void {
        if ((self.info.number(7) catch 3) == 0) {
            const cancel: *const fn (*Interface) callconv(abi) i32 = @ptrCast(@alignCast(self.info.vtable[9]));
            _ = cancel(self.info);
        }
        self.info.release();
        self.op.release();
        self.uninit();
        self.runtime.close();
    }
};

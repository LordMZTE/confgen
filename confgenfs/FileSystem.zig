const std = @import("std");
const libcg = @import("libcg");
const c = @import("c");

const ffi = @import("ffi.zig");

const DataCache = @import("DataCache.zig");
const LFsCtx = @import("LFsCtx.zig");

const FileSystem = @This();

pub const fuse_ops = ops: {
    var ops = std.mem.zeroes(c.fuse_operations);
    for (@typeInfo(fuse_op_impl).@"struct".decl_names) |decl| {
        @field(ops, decl) = @field(fuse_op_impl, decl);
    }
    break :ops ops;
};

/// Data passed to the FUSE init function.
pub const InitData = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    confgenfile: [:0]const u8,
    eval: ?[]const u8,
    post_eval: ?[]const u8,
    mountpoint: [:0]const u8,
    data_cache: *DataCache,
    fuse: *c.fuse,
    fs_rwl: *std.Io.RwLock,
    l_mtx: *std.Io.Mutex,
    l: *libcg.c.lua_State,
    err: ?anyerror,
};

const fuse_op_impl = struct {
    pub fn init(ci: ?*c.fuse_conn_info, cfg: ?*c.fuse_config) callconv(.c) ?*anyopaque {
        var proto_major: u32 = undefined;
        var proto_minor: u32 = undefined;
        ffi.confgenfsGetFuseVersionFromConnInfo(ci.?, &proto_major, &proto_minor);
        std.log.info(
            "initializing FUSE with protocol version {}.{}",
            .{ proto_major, proto_minor },
        );

        // required to avoid deadlocks with directory reads that depend on eachother.
        _ = c.fuse_set_feature_flag(ci, c.FUSE_CAP_PARALLEL_DIROPS);

        // New files are only added on reloads, so long cache time is fine.
        cfg.?.negative_timeout = 10;

        // Attributes never change
        cfg.?.attr_timeout = 30;

        // Without this, no attempts to read files with a reported size of 0 will be made.
        cfg.?.direct_io = 1;

        const init_data: *InitData = @ptrCast(@alignCast(c.fuse_get_context().*.private_data));

        const fs = init_data.alloc.create(FileSystem) catch |e| {
            init_data.err = e;
            c.fuse_exit(init_data.fuse);
            return null;
        };

        fs.* = FileSystem.init(init_data.*) catch |e| {
            init_data.alloc.destroy(fs);
            init_data.err = e;
            c.fuse_exit(init_data.fuse);
            return null;
        };

        return fs;
    }

    pub fn destroy(udata: ?*anyopaque) callconv(.c) void {
        const fs: *FileSystem = @ptrCast(@alignCast(udata));
        fs.deinit();
    }

    pub fn open(path_p: ?[*:0]const u8, fi_r: ?*c.fuse_file_info) callconv(.c) c_int {
        const fuse_ctx = c.fuse_get_context().*;
        const fi: *ffi.fuse_file_info = @ptrCast(@alignCast(fi_r.?));
        const fs: *FileSystem = @ptrCast(@alignCast(fuse_ctx.private_data));
        const path = trimPath(path_p.?);

        const handle: FileHandle = if (std.mem.eql(u8, path, "_cgfs/eval")) blk: {
            if (fi.flags.ACCMODE != .WRONLY) return errnoRet(.ACCES);
            break :blk .{ .special_eval = .empty };
        } else if (std.mem.eql(u8, path, "_cgfs/opts.json")) blk: {
            if (fi.flags.ACCMODE != .RDONLY) return errnoRet(.ACCES);

            break :blk .{ .cgfile = .{
                .content = fs.generateOptsJSON() catch |e| {
                    std.log.err("generating opts.json: {}", .{e});
                    return errnoRet(.PERM);
                },
                .mode = 0o444,
                .assume_deterministic = false,
                .cachetime = 0,
            } };
        } else blk: {
            if (fi.flags.ACCMODE != .RDONLY) return errnoRet(.ACCES);

            const cgfile = getf: {
                fs.fs_rwl.lockSharedUncancelable(fs.io);
                defer fs.fs_rwl.unlockShared(fs.io);

                const cgf = fs.cg_state.files.get(path) orelse return errnoRet(.NOENT);

                if (fs.data_cache.inner.get(path)) |cached| {
                    std.log.info("cached {s}", .{path});
                    const content_d = fs.alloc.dupe(u8, cached.data) catch
                        return errnoRet(.NOMEM);
                    break :blk .{ .cgfile = .{
                        .content = content_d,
                        .mode = cached.mode,
                        .assume_deterministic = false,
                        .cachetime = 0,
                    } };
                }

                break :getf cgf;
            };

            const content = fs.generateCGFile(cgfile, path, fuse_ctx) catch |e| {
                std.log.err("generating '{s}': {}", .{ path, e });
                return errnoRet(.PERM);
            };

            break :blk .{ .cgfile = content };
        };

        {
            fs.fs_rwl.lockUncancelable(fs.io);
            defer fs.fs_rwl.unlock(fs.io);

            const handle_idx = for (fs.handles, 0..) |h, i| {
                if (h == null) {
                    break i;
                }
            } else {
                handle.deinit(fs.alloc);
                return errnoRet(.NFILE);
            };

            std.log.debug("new handle idx: {}", .{handle_idx});
            fs.handles[handle_idx] = handle;

            fi.fh = handle_idx;
        }

        return 0;
    }

    pub fn read(
        path_p: ?[*:0]const u8,
        buf_r: ?[*]u8,
        bufsiz: usize,
        offset: c_long,
        fi_r: ?*c.fuse_file_info,
    ) callconv(.c) c_int {
        _ = path_p;
        const fi: *ffi.fuse_file_info = @ptrCast(@alignCast(fi_r.?));
        const fs: *FileSystem = @ptrCast(@alignCast(c.fuse_get_context().*.private_data));

        const buf = buf_r.?[0..bufsiz];

        fs.fs_rwl.lockSharedUncancelable(fs.io);
        defer fs.fs_rwl.unlockShared(fs.io);

        const handle = fs.handles[fi.fh] orelse return errnoRet(.BADF);

        switch (handle) {
            .cgfile => |content| {
                if (offset >= content.content.len)
                    return 0;

                const cont_off = content.content[@intCast(offset)..];
                const len = @min(buf.len, cont_off.len);
                @memcpy(buf[0..len], cont_off[0..len]);
                return @intCast(len);
            },
            .special_eval => return 0,
        }
    }

    pub fn write(
        path_p: ?[*:0]const u8,
        buf_p: ?[*]const u8,
        bufsiz: usize,
        offset: c_long,
        fi_r: ?*c.fuse_file_info,
    ) callconv(.c) c_int {
        _ = path_p;
        _ = offset;
        const fi: *ffi.fuse_file_info = @ptrCast(@alignCast(fi_r));
        const fs: *FileSystem = @ptrCast(@alignCast(c.fuse_get_context().*.private_data));

        const buf = buf_p.?[0..bufsiz];

        fs.fs_rwl.lockUncancelable(fs.io);
        defer fs.fs_rwl.unlock(fs.io);

        switch (fs.handles[fi.fh] orelse return errnoRet(.BADF)) {
            .cgfile => return errnoRet(.BADF),
            .special_eval => |*content| {
                content.appendSlice(
                    fs.alloc,
                    buf,
                ) catch return errnoRet(.NOMEM);
                return @intCast(buf.len);
            },
        }

        return 0;
    }

    pub fn release(path_p: ?[*:0]const u8, fi_r: ?*c.fuse_file_info) callconv(.c) c_int {
        _ = path_p;
        const fi: *ffi.fuse_file_info = @ptrCast(@alignCast(fi_r));
        const fs: *FileSystem = @ptrCast(@alignCast(c.fuse_get_context().*.private_data));

        const maybe_h = get_h: {
            fs.fs_rwl.lockSharedUncancelable(fs.io);
            defer fs.fs_rwl.unlockShared(fs.io);

            break :get_h fs.handles[fi.fh];
        };

        if (maybe_h) |h| {
            defer {
                fs.fs_rwl.lockUncancelable(fs.io);
                defer fs.fs_rwl.unlock(fs.io);

                fs.handles[fi.fh] = null;
            }

            defer {
                h.deinit(fs.alloc);
                std.log.debug("freed handle idx {}", .{fi.fh});
            }

            switch (h) {
                .special_eval => |code| {
                    fs.eval(code.items) catch return errnoRet(.IO);
                },
                else => {},
            }
        } else {
            return errnoRet(.BADF);
        }

        return 0;
    }

    pub fn getattr(
        path_p: ?[*:0]const u8,
        stat_r: ?*c.struct_stat,
        fi: ?*c.fuse_file_info,
    ) callconv(.c) c_int {
        _ = fi;
        const stat = stat_r.?;
        const dir_mode = std.posix.S.IFDIR | 0o555;

        stat.* = std.mem.zeroInit(c.struct_stat, .{
            .st_uid = std.os.linux.getuid(),
            .st_gid = std.os.linux.getgid(),
        });

        const fs: *FileSystem = @ptrCast(@alignCast(c.fuse_get_context().*.private_data));

        const path = trimPath(path_p.?);

        if (path.len == 0) {
            stat.st_mode = dir_mode;
            stat.st_nlink = 2;
            return 0;
        }

        if (std.mem.eql(u8, path, "_cgfs/eval")) {
            stat.st_mode = std.posix.S.IFREG | 0o644;
            stat.st_nlink = 1;
            return 0;
        } else if (std.mem.eql(u8, path, "_cgfs/opts.json")) {
            stat.st_mode = std.posix.S.IFREG | 0o444;
            stat.st_nlink = 1;
            return 0;
        }

        const maybe_cgf = getf: {
            fs.fs_rwl.lockSharedUncancelable(fs.io);
            defer fs.fs_rwl.unlockShared(fs.io);

            break :getf fs.cg_state.files.get(path);
        };

        if (maybe_cgf) |cgf| {
            const meta = fs.getFileMeta(cgf, path) catch |e| {
                std.log.err("getting file meta: {}", .{e});
                return errnoRet(.IO);
            };
            stat.st_mode = std.posix.S.IFREG | meta.mode;
            stat.st_size = @intCast(meta.size);
            stat.st_nlink = 1;
        } else {
            fs.fs_rwl.lockSharedUncancelable(fs.io);
            defer fs.fs_rwl.unlockShared(fs.io);

            if (fs.directory_cache.contains(path)) {
                stat.st_mode = dir_mode;
                stat.st_nlink = 2;
            } else {
                return errnoRet(.NOENT);
            }
        }

        return 0;
    }

    pub fn access(path_p: ?[*:0]const u8, mask_c: c_int) callconv(.c) c_int {
        const mask = std.math.cast(u3, mask_c) orelse return errnoRet(.INVAL);

        var stat: c.struct_stat = undefined;
        const err = getattr(path_p, &stat, null);
        if (err < 0) return err;
        if (mask == std.os.linux.F_OK) return 0;

        const ctx = c.fuse_get_context().*;

        const perm_shift: u3 = if (ctx.uid == std.os.linux.getuid())
            6
        else if (ctx.gid == std.os.linux.getgid())
            3
        else
            0;

        const perms = (stat.st_mode >> perm_shift) & 0o7;
        if (perms & mask == mask) return 0;
        return errnoRet(.ACCES);
    }

    pub fn readdir(
        path_p: ?[*:0]const u8,
        buf: ?*anyopaque,
        filler: c.fuse_fill_dir_t,
        offset: c_long,
        fi: ?*c.fuse_file_info,
        flags: c.fuse_readdir_flags,
    ) callconv(.c) c_int {
        _ = offset;
        _ = fi;
        _ = flags;

        const path = trimPath(path_p.?);

        _ = filler.?(buf, ".", null, 0, 0);
        _ = filler.?(buf, "..", null, 0, 0);

        const fs: *FileSystem = @ptrCast(@alignCast(c.fuse_get_context().*.private_data));

        if (std.mem.eql(u8, path, "_cgfs")) {
            _ = filler.?(buf, "eval", null, 0, 0);
            _ = filler.?(buf, "opts.json", null, 0, 0);
            return 0;
        }

        fs.fs_rwl.lockSharedUncancelable(fs.io);
        defer fs.fs_rwl.unlockShared(fs.io);

        inline for (.{ fs.directory_cache, fs.cg_state.files }) |map| {
            var iter = map.keyIterator();
            while (iter.next()) |k| {
                var k_z_buf: [std.fs.max_path_bytes]u8 = undefined;
                const k_z = std.mem.printSentinel(&k_z_buf, "{s}", .{k.*}, 0) catch
                    return errnoRet(.NOMEM);

                if (path.len == 0) {
                    if (std.fs.path.dirname(k.*) == null) {
                        _ = filler.?(buf, k_z.ptr, null, 0, 0);
                    }
                } else {
                    if (std.mem.eql(u8, std.fs.path.dirname(k.*) orelse continue, path)) {
                        _ = filler.?(buf, k_z[path.len + 1 ..].ptr, null, 0, 0);
                    }
                }
            }
        }

        return 0;
    }
};

fn trimPath(p: [*:0]const u8) [:0]const u8 {
    const path = std.mem.span(p);
    return if (path.len != 0 and path[0] == '/') path[1..] else path;
}

inline fn errnoRet(e: std.posix.E) c_int {
    return -@as(c_int, @intCast(@backingInt(e)));
}

const CacheContext = struct {
    pub fn hash(_: @This(), s: [:0]const u8) u64 {
        return std.hash.Wyhash.hash(0, s);
    }

    pub fn eql(_: @This(), a: [:0]const u8, b: [:0]const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};
fn Cache(comptime V: type) type {
    return std.HashMapUnmanaged([:0]const u8, V, CacheContext, std.hash_map.default_max_load_percentage);
}

const FileMeta = struct {
    mode: u24,
    size: u64,
};

const FileHandle = union(enum) {
    cgfile: libcg.luaapi.GeneratedFile,
    special_eval: std.ArrayListUnmanaged(u8),

    pub fn deinit(self_const: FileHandle, alloc: std.mem.Allocator) void {
        var self = self_const;
        switch (self) {
            .cgfile => |data| alloc.free(data.content),
            .special_eval => |*data| data.deinit(alloc),
        }
    }
};

alloc: std.mem.Allocator,
io: std.Io,
cg_state: *libcg.luaapi.CgState,
l: *libcg.c.lua_State,

/// A mutex that is used when the Lua state is in use.  This may be unlocked whenever `l` is not
/// actively being used AND the stack does not hold any local values.
/// This is needed so we can support multithreading.
l_mtx: *std.Io.Mutex,

/// A mutex for the state of the filesystem except Lua.
fs_rwl: *std.Io.RwLock,

/// A set containing all directories.
directory_cache: Cache(void),

/// A cache containing metadata for a file at a given path.
/// Since the mode of templates required them to be generated, and that of copy files requiring a
/// stat call, not caching this would be stupid.
/// A downside of supporting modes at all is that we'll have to evaluate every template on a getattr
/// once and then cache it, but I don't think this is avoidable.
meta_cache: Cache(FileMeta),

/// A cache that stores file content that is to be cached for a certain duration.
data_cache: *DataCache,

/// An array storing all possible open file handles. When a new file is opened,
/// the first unused is used.
handles: [512]?FileHandle,

fn init(init_data: InitData) !FileSystem {
    const cg_state = try init_data.alloc.create(libcg.luaapi.CgState);
    errdefer init_data.alloc.destroy(cg_state);
    cg_state.* = libcg.luaapi.CgState{
        .alloc = init_data.alloc,
        .io = init_data.io,
        .rootpath = std.fs.path.dirname(init_data.confgenfile) orelse ".",
        .files = .empty,
    };
    errdefer cg_state.deinit();

    try std.process.setCurrentPath(cg_state.io, cg_state.rootpath);

    try init_data.l_mtx.lock(init_data.io);
    defer init_data.l_mtx.unlock(init_data.io);

    const l = init_data.l;
    try libcg.luaapi.initLuaState(cg_state, l);
    LFsCtx.initMetatable(l);

    // Initialize cg.fs table
    {
        var realpath_buf: [std.fs.max_path_bytes]u8 = undefined;
        // If the given mountpoint is absolute, just use that. Otherwise, try to get the absolute
        // path and fallback to the unmodified path if that fails.
        const mountpoint = if (std.fs.path.isAbsolute(init_data.mountpoint))
            init_data.mountpoint
        else if (std.Io.Dir.cwd().realPathFile(
            cg_state.io,
            init_data.mountpoint,
            &realpath_buf,
        )) |rp| realpath_buf[0..rp] else |e| fallb: {
            std.log.warn("failed to get real mountpoint: {}", .{e});
            break :fallb init_data.mountpoint;
        };

        libcg.c.lua_getglobal(l, "cg");
        defer libcg.c.lua_pop(l, 1);

        libcg.c.lua_createtable(l, 0, 2);
        defer libcg.c.lua_setfield(l, -2, "fs");

        libcg.ffi.luaPushString(l, mountpoint);
        libcg.c.lua_setfield(l, -2, "mountpoint");

        libcg.c.lua_pushinteger(l, 0);
        libcg.c.lua_setfield(l, -2, "cachtime");
    }

    if (init_data.eval) |code| {
        try libcg.luaapi.evalUserCode(l, code);
    }

    std.log.info("loading confgenfile @ {s}", .{init_data.confgenfile});
    try libcg.luaapi.loadCGFile(l, init_data.confgenfile);

    if (init_data.post_eval) |code| {
        try libcg.luaapi.evalUserCode(l, code);
    }

    var self = FileSystem{
        .alloc = init_data.alloc,
        .io = init_data.io,
        .cg_state = cg_state,
        .l = l,
        .l_mtx = init_data.l_mtx,
        .fs_rwl = init_data.fs_rwl,
        .directory_cache = .empty,
        .meta_cache = .empty,
        .data_cache = init_data.data_cache,
        .handles = @splat(null),
    };
    errdefer self.deinit();

    try self.computeDirectoryCache();

    return self;
}

fn computeDirectoryCache(self: *FileSystem) !void {
    {
        var iter = self.directory_cache.keyIterator();
        while (iter.next()) |key| {
            self.alloc.free(key.*);
        }
        self.directory_cache.clearRetainingCapacity();
    }

    {
        const cgfs_p = try self.alloc.dupeSentinel(u8, "_cgfs", 0);
        errdefer self.alloc.free(cgfs_p);

        try self.directory_cache.put(self.alloc, cgfs_p, {});
    }

    var iter = self.cg_state.files.keyIterator();
    while (iter.next()) |file| {
        var dir = file.*;
        while (std.fs.path.dirname(dir)) |dirname| {
            dir = dirname;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            @memcpy(buf[0..dirname.len], dirname);
            // I don't like this line.
            // Deal with it once it's a problem.
            buf[dirname.len] = 0;

            const dirname_z: [:0]const u8 = @ptrCast(buf[0..dirname.len]);

            const res = try self.directory_cache.getOrPutAdapted(
                self.alloc,
                dirname_z,
                CacheContext{},
            );
            if (!res.found_existing) {
                // TODO remove the entry again in case this allocation fails to not leave the map in
                // an invalid state
                res.key_ptr.* = try self.alloc.dupeSentinel(u8, dirname, 0);
                res.value_ptr.* = {};
            }
        }
    }
}

// FIXME: this is gonna cause us trouble when called while other requests are being handled
// concurrently.
fn deinit(self: *FileSystem) void {
    self.cg_state.deinit();
    self.alloc.destroy(self.cg_state);

    var dircache_iter = self.directory_cache.keyIterator();
    while (dircache_iter.next()) |key| {
        self.alloc.free(key.*);
    }
    self.directory_cache.deinit(self.alloc);

    var metacache_iter = self.meta_cache.keyIterator();
    while (metacache_iter.next()) |key| {
        self.alloc.free(key.*);
    }
    self.meta_cache.deinit(self.alloc);

    for (self.handles) |maybe_handle| {
        if (maybe_handle) |handle| {
            handle.deinit(self.alloc);
        }
    }

    self.alloc.destroy(self);
}

/// No locks must be held when calling this.
fn getFileMeta(self: *FileSystem, cgf: libcg.luaapi.CgFile, path: [:0]const u8) !FileMeta {
    {
        self.fs_rwl.lockSharedUncancelable(self.io);
        defer self.fs_rwl.unlockShared(self.io);

        const cached = self.meta_cache.get(path);
        if (cached) |meta| return meta;
    }

    std.log.debug("new in meta cache: {s}", .{path});

    if (cgf.copy) {
        var meta = FileMeta{
            .mode = 0o444,
            .size = 0,
        };
        switch (cgf.content) {
            .string => |s| meta.size = s.len,
            .path => |content_path| {
                const stat = try std.Io.Dir.cwd().statFile(self.io, content_path, .{});
                meta.mode = @truncate(stat.permissions.toMode());
                meta.mode &= 0o555; // read-only
                meta.size = stat.size;
            },
        }

        self.fs_rwl.lockUncancelable(self.io);
        defer self.fs_rwl.unlock(self.io);

        try self.updateMetaCache(path, meta);
        return meta;
    } else {
        // generateCGFile populates the meta cache for generated files
        const gen = try self.generateCGFile(cgf, path, null);
        defer self.alloc.free(gen.content);

        self.fs_rwl.lockSharedUncancelable(self.io);
        defer self.fs_rwl.unlockShared(self.io);
        return self.meta_cache.get(path) orelse blk: {
            std.log.err(
                "Meta cache not populated for generated file '{s}'! This is a bug!",
                .{path},
            );
            break :blk .{ .mode = 0o444, .size = 0 };
        };
    }
}

/// Caller must hold exclusive lock on fs state while calling this!
fn updateMetaCache(self: *FileSystem, name: [:0]const u8, meta: FileMeta) !void {
    if (self.meta_cache.getPtr(name)) |m| {
        m.* = meta;
    } else {
        const name_d = try self.alloc.dupeSentinel(u8, name, 0);
        errdefer self.alloc.free(name_d);
        try self.meta_cache.putNoClobber(self.alloc, name_d, meta);
    }
}

/// No locks must be held when calling this.
fn generateCGFile(
    self: *FileSystem,
    cgf: libcg.luaapi.CgFile,
    name: [:0]const u8,
    maybe_fsctx: ?c.fuse_context,
) !libcg.luaapi.GeneratedFile {
    var copy_mode: u24 = 0o644;
    var content: []const u8 = undefined;
    switch (cgf.content) {
        // CGFile contains content, no work needed.
        .string => |con| content = try self.alloc.dupe(u8, con),

        // CgFile points to a file on disk, read it.
        .path => |rel_path| {
            // TODO: use buffer pool
            var file = try std.Io.Dir.cwd().openFile(self.io, rel_path, .{});
            defer file.close(self.io);

            copy_mode = @truncate((try file.stat(self.io)).permissions.toMode());

            var read_buf: [1024]u8 = undefined;
            var reader = file.reader(self.io, &read_buf);
            content = try reader.interface.allocRemaining(
                self.alloc,
                .unlimited,
            );
        },
    }

    if (cgf.copy) {
        std.log.info("copying {s}", .{name});
        return .{
            .content = content,
            .mode = copy_mode & 0o555, // read-only
            .assume_deterministic = true,
            .cachetime = 0,
        };
    }

    std.log.info("generating {s}", .{name});
    var errors = errs: {
        errdefer self.alloc.free(content);
        break :errs try std.zig.ErrorBundle.Wip.init(self.alloc);
    };
    const tmpl = libcg.luagen.generateLua(
        self.alloc,
        &errors,
        content,
        name,
    ) catch |e| switch (e) {
        error.Reported => {
            var owned = try errors.toOwnedBundle("");
            defer owned.deinit(self.alloc);

            std.log.err("parsing template:", .{});
            try owned.renderToStderr(self.io, .{}, .auto);
            return error.Reported;
        },
        else => return e,
    };
    errors.deinit();

    var cachetime: i64 = 0;
    const genfile = runlua: {
        self.l_mtx.lockUncancelable(self.io);
        defer self.l_mtx.unlock(self.io);

        const l = libcg.lsyncstd.regThread(self.l);
        defer libcg.lsyncstd.unregThread(l);

        libcg.c.lua_newtable(l);
        libcg.luaapi.LTemplate.createTmplEnv(l);
        if (maybe_fsctx) |fsctx| {
            const lfsctx = LFsCtx{ .ctx = fsctx };

            lfsctx.push(l);
            libcg.c.lua_setfield(l, -2, "fsctx");
        }
        const gen = try libcg.luaapi.generateWithEnv(l, tmpl);

        cachetime = gen.cachetime orelse global: {
            libcg.c.lua_getglobal(l, "cg");
            libcg.c.lua_getfield(l, -1, "fs");
            libcg.c.lua_getfield(l, -1, "cachetime");
            defer libcg.c.lua_pop(l, 3);

            break :global libcg.c.lua_tointeger(l, -1);
        };

        break :runlua gen;
    };

    self.fs_rwl.lockUncancelable(self.io);
    defer self.fs_rwl.unlock(self.io);

    if (cachetime > 0) {
        std.log.debug("new in data cache: {s}", .{name});

        const data_d = try self.alloc.dupe(u8, genfile.content);
        errdefer self.alloc.free(data_d);

        try self.data_cache.put(self.alloc, name, .{
            .freetime = DataCache.now() + cachetime,
            .data = data_d,
            .mode = genfile.mode,
        });
    }

    const meta = FileMeta{
        .mode = genfile.mode,
        // we technically know the size here, but given it's non-deterministic nature, we'll
        // report 0 in order to prevent applications from naively reading too little data when
        // the file is larger the next time it's generated, unless the file has
        // assume_deterministic set in which case the user wishes for this behavior by asserting
        // that the file size is constant.
        .size = if (genfile.assume_deterministic) genfile.content.len else 0,
    };

    try self.updateMetaCache(name, meta);

    return genfile;
}

fn generateOptsJSON(self: *FileSystem) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(self.alloc);
    errdefer buf.deinit();

    var wstream: std.json.Stringify = .{
        .writer = &buf.writer,
        .options = .{ .whitespace = .indent_2 },
    };

    {
        self.l_mtx.lockUncancelable(self.io);
        defer self.l_mtx.unlock(self.io);

        const l = libcg.lsyncstd.regThread(self.l);
        defer libcg.lsyncstd.unregThread(l);

        const lua_top = libcg.c.lua_gettop(l);
        defer libcg.c.lua_settop(l, lua_top);

        libcg.c.lua_getglobal(l, "cg");
        libcg.c.lua_getfield(l, -1, "opt");

        try libcg.format.formats.json.luaToJSON(l, &wstream);
    }

    return try buf.toOwnedSlice();
}

fn eval(self: *FileSystem, code: []const u8) !void {
    self.l_mtx.lockUncancelable(self.io);
    defer self.l_mtx.unlock(self.io);

    const l = libcg.lsyncstd.regThread(self.l);
    defer libcg.lsyncstd.unregThread(l);

    if (libcg.c.luaL_loadbuffer(l, code.ptr, code.len, "<cgfs-eval>") != 0) {
        std.log.err("unable to load eval code: {?s}", .{libcg.ffi.luaToString(l, -1)});
        libcg.c.lua_pop(l, 1);
        return error.InvalidEvalCode;
    }

    if (libcg.c.lua_pcall(l, 0, 0, 0) != 0) {
        std.log.err("unable to run eval code: {?s}", .{libcg.ffi.luaToString(l, -1)});
        libcg.c.lua_pop(l, 1);
        return error.InvalidEvalCode;
    }
}

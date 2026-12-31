//! 9P2000.L file server (shared folders).
//!
//! Serves one exported host directory to the guest over virtio-9p
//! (`mount -t 9p -o trans=virtio,version=9p2000.L <tag> /mnt`). Pure
//! request→response over byte buffers: the virtio transport collects a
//! T-message and hands it to handle(), which encodes the R-message.
//!
//! Scope: everything a dev-workflow mount needs — version/attach/walk/
//! open/create/read/write/readdir/getattr/setattr(size,mode)/mkdir/
//! unlinkat/statfs/fsync/readlink/symlink/mknod/rename/renameat/link/clunk.
//! Not implemented (Rlerror EOPNOTSUPP): xattr/locks/special device mknod.
//!
//! Security: walks and mutations reject "" / "." / ".." and names containing
//! '/', and all host syscalls are anchored on root/directory fds with
//! `O_NOFOLLOW` / `AT_SYMLINK_NOFOLLOW`, so the export root cannot be escaped.
//!
//! Performance: each `Fid` caches an open directory fd (and/or parent dir fd)
//! bounded by `MAX_CACHED_FDS`, eliminating repeated root-to-leaf path walks.
//!
//! The guest is Linux: Tlopen/Tlcreate flags arrive as LINUX O_* values
//! and Rlerror wants LINUX errno numbers — both are translated here
//! (Darwin's differ).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const c = @import("p9_c");

extern "c" fn fdopendir(fd: std.c.fd_t) ?*std.c.DIR;
extern "c" fn rewinddir(dir: *std.c.DIR) void;
extern "c" fn renameat(
    olddirfd: std.c.fd_t,
    oldpath: [*:0]const u8,
    newdirfd: std.c.fd_t,
    newpath: [*:0]const u8,
) c_int;
extern "c" fn symlinkat(
    target: [*:0]const u8,
    newdirfd: std.c.fd_t,
    linkpath: [*:0]const u8,
) c_int;
extern "c" fn linkat(
    olddirfd: std.c.fd_t,
    oldpath: [*:0]const u8,
    newdirfd: std.c.fd_t,
    newpath: [*:0]const u8,
    flags: c_int,
) c_int;
extern "c" fn mkfifoat(dirfd: std.c.fd_t, pathname: [*:0]const u8, mode: std.c.mode_t) c_int;

extern "c" fn preadv(
    fd: std.c.fd_t,
    iov: [*]const std.posix.iovec,
    iovcnt: c_int,
    offset: std.c.off_t,
) isize;

extern "c" fn pwritev(
    fd: std.c.fd_t,
    iov: [*]const std.posix.iovec_const,
    iovcnt: c_int,
    offset: std.c.off_t,
) isize;

const log = std.log.scoped(.p9);

const HostStat = c.struct_stat;

// Message types (9P2000.L + classic core).
pub const Tlerror = 6; // R only
pub const Tstatfs = 8;
pub const Tlopen = 12;
pub const Tlcreate = 14;
pub const Tsymlink = 16;
pub const Tmknod = 18;
pub const Trename = 20;
pub const Treadlink = 22;
pub const Tgetattr = 24;
pub const Tsetattr = 26;
pub const Treaddir = 40;
pub const Tfsync = 50;
pub const Tlink = 70;
pub const Tmkdir = 72;
pub const Trenameat = 74;
pub const Tunlinkat = 76;
pub const Tversion = 100;
pub const Tattach = 104;
pub const Tflush = 108;
pub const Twalk = 110;
pub const Tread = 116;
pub const Twrite = 118;
pub const Tclunk = 120;
pub const Tremove = 122;

// Linux errno values (the guest's dialect).
pub const L_EPERM: u32 = 1;
pub const L_ENOENT: u32 = 2;
pub const L_EIO: u32 = 5;
pub const L_EBADF: u32 = 9;
pub const L_EACCES: u32 = 13;
pub const L_EEXIST: u32 = 17;
pub const L_EXDEV: u32 = 18;
pub const L_ENOTDIR: u32 = 20;
pub const L_EISDIR: u32 = 21;
pub const L_EINVAL: u32 = 22;
pub const L_ENOSPC: u32 = 28;
pub const L_ENOTEMPTY: u32 = 39;
pub const L_ELOOP: u32 = 40;
pub const L_EOPNOTSUPP: u32 = 95;

// Linux open(2) flag values (arrive in Tlopen/Tlcreate).
const L_O_WRONLY: u32 = 0o1;
const L_O_RDWR: u32 = 0o2;
const L_O_CREAT: u32 = 0o100;
const L_O_EXCL: u32 = 0o200;
const L_O_TRUNC: u32 = 0o1000;
const L_O_APPEND: u32 = 0o2000;
const L_O_DIRECTORY: u32 = 0o200000;

pub const MSIZE_MAX: u32 = 1024 * 1024;
const MAX_OPEN_DIRS: usize = 64;
const MAX_CACHED_FDS: usize = 512;
const MAX_QIDS_STACK: usize = 256;

/// One lookahead directory entry saved when a `Treaddir` chunk fills up so
/// the cached `DIR*` stream resumes at the exact next entry in O(1).
const CachedDirent = struct {
    ino: u64,
    dtype: u8,
    name_len: u16,
    name: [256]u8 = undefined,
};

/// One guest file handle.
const Fid = struct {
    /// Path relative to the export root ("" = the root itself).
    rel: []u8,
    /// Open host file descriptor (set by lopen/lcreate).
    fd: ?std.c.fd_t = null,
    /// Cached open directory fd when this fid refers to a directory.
    dir_fd: ?std.c.fd_t = null,
    /// True if `dir_fd` is owned by this fid (false when borrowing `root_fd`).
    dir_fd_owned: bool = false,
    /// Cached open directory fd of this fid's parent (non-root fids).
    parent_fd: ?std.c.fd_t = null,
    /// True if `parent_fd` is owned by this fid (false when borrowing `root_fd`).
    parent_fd_owned: bool = false,
    /// Linux open flags recorded at lopen/lcreate so a snapshot restore
    /// can re-open the file the same way (null = never opened).
    open_linux_flags: ?u32 = null,
    /// Cached directory stream for O(N) sequential `Treaddir`.
    dir: ?*std.c.DIR = null,
    /// Number of entries already returned from `dir`.
    dir_index: u64 = 0,
    /// True once `dir` reached EOF at `dir_index`.
    dir_eof: bool = false,
    /// Entry read from `dir` that did not fit in the previous chunk.
    dir_pending: ?CachedDirent = null,
    /// True if this fid refers to a directory.
    is_dir: bool = false,
    /// True if this fid refers to a symlink (blocks traversal/child ops).
    is_symlink: bool = false,
};

pub const P9Server = struct {
    alloc: Allocator,
    /// Absolute host path of the exported directory (owned).
    root: []u8,
    /// Lazily opened directory fd anchoring all `*at()` syscalls to `root`.
    root_fd: ?std.c.fd_t = null,
    /// Count of currently open cached `DIR*` streams (capped at `MAX_OPEN_DIRS`).
    open_dirs: usize = 0,
    /// Count of owned cached directory/parent fds across fids (capped at `MAX_CACHED_FDS`).
    cached_fds: usize = 0,
    fids: std.AutoHashMap(u32, Fid),
    msize: u32 = MSIZE_MAX,
    /// Host-side read-only enforcement. When set, every mutating
    /// 9p2000.L request is rejected, so a guest (or a sandbox) cannot
    /// write through a share the host declared read-only. The guest
    /// mount option is advisory; this is the real boundary.
    read_only: bool = false,
    /// Fixed before restore: disabled shares neither reopen fids nor dispatch requests.
    access_enabled: bool = true,

    pub fn init(alloc: Allocator, root_path: []const u8) !P9Server {
        const root = try alloc.dupe(u8, root_path);
        return initEmbedded(alloc, root);
    }

    pub fn initEmbedded(alloc: Allocator, root_storage: []u8) P9Server {
        assert(@sizeOf(u8) == 1);
        assert(@sizeOf([]u8) == 2 * @sizeOf(usize));
        return .{
            .alloc = alloc,
            .root = root_storage,
            .fids = std.AutoHashMap(u32, Fid).init(alloc),
        };
    }

    pub fn deinit(self: *P9Server) void {
        self.deinitFids();
        self.closeRootFd();
        self.alloc.free(self.root);
        self.root = &.{};
    }

    pub fn deinitEmbedded(self: *P9Server) void {
        self.deinitFids();
        self.closeRootFd();
        self.root = &.{};
    }

    fn closeRootFd(self: *P9Server) void {
        if (self.root_fd) |fd| {
            _ = std.c.close(fd);
            self.root_fd = null;
        }
    }

    fn ensureRootFd(self: *P9Server) Error!std.c.fd_t {
        if (self.root_fd) |fd| return fd;
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (self.root.len == 0 or self.root.len >= root_buf.len) return error.Invalid;
        @memcpy(root_buf[0..self.root.len], self.root);
        root_buf[self.root.len] = 0;
        var oflags = std.c.O{};
        oflags.ACCMODE = .RDONLY;
        oflags.DIRECTORY = true;
        oflags.CLOEXEC = true;
        const fd = std.c.open(root_buf[0..self.root.len :0].ptr, oflags);
        if (fd < 0) return error.Stat;
        self.root_fd = fd;
        return fd;
    }

    fn closeFidDir(self: *P9Server, fid: *Fid) void {
        if (fid.dir) |dir| {
            _ = std.c.closedir(dir);
            fid.dir = null;
            fid.dir_index = 0;
            fid.dir_eof = false;
            fid.dir_pending = null;
            assert(self.open_dirs > 0);
            self.open_dirs -= 1;
        }
    }

    fn evictOneCachedDir(self: *P9Server, keep_fid: *const Fid) void {
        var iter = self.fids.valueIterator();
        while (iter.next()) |candidate| {
            if (candidate == keep_fid) continue;
            if (candidate.dir != null) {
                self.closeFidDir(candidate);
                return;
            }
        }
    }

    fn closeFidCachedFds(self: *P9Server, fid: *Fid) void {
        if (fid.dir_fd) |fd| {
            if (fid.dir_fd_owned) {
                _ = std.c.close(fd);
                assert(self.cached_fds > 0);
                self.cached_fds -= 1;
            }
            fid.dir_fd = null;
            fid.dir_fd_owned = false;
        }
        if (fid.parent_fd) |fd| {
            if (fid.parent_fd_owned) {
                _ = std.c.close(fd);
                assert(self.cached_fds > 0);
                self.cached_fds -= 1;
            }
            fid.parent_fd = null;
            fid.parent_fd_owned = false;
        }
    }

    fn setFidDirFd(self: *P9Server, fid: *Fid, dir_handle: DirHandle) void {
        if (fid.dir_fd) |old| {
            if (fid.dir_fd_owned) {
                _ = std.c.close(old);
                assert(self.cached_fds > 0);
                self.cached_fds -= 1;
            }
        }
        if (dir_handle.owned) {
            if (self.cached_fds >= MAX_CACHED_FDS) self.evictOneCachedFd(fid);
            if (self.cached_fds >= MAX_CACHED_FDS) {
                dir_handle.close();
                fid.dir_fd = null;
                fid.dir_fd_owned = false;
                return;
            }
            self.cached_fds += 1;
        }
        fid.dir_fd = dir_handle.fd;
        fid.dir_fd_owned = dir_handle.owned;
    }

    fn setFidParentFd(self: *P9Server, fid: *Fid, dir_handle: DirHandle) void {
        if (fid.parent_fd) |old| {
            if (fid.parent_fd_owned) {
                _ = std.c.close(old);
                assert(self.cached_fds > 0);
                self.cached_fds -= 1;
            }
        }
        if (dir_handle.owned) {
            if (self.cached_fds >= MAX_CACHED_FDS) self.evictOneCachedFd(fid);
            if (self.cached_fds >= MAX_CACHED_FDS) {
                dir_handle.close();
                fid.parent_fd = null;
                fid.parent_fd_owned = false;
                return;
            }
            self.cached_fds += 1;
        }
        fid.parent_fd = dir_handle.fd;
        fid.parent_fd_owned = dir_handle.owned;
    }

    fn evictOneCachedFd(self: *P9Server, keep_fid: ?*const Fid) void {
        var iter = self.fids.valueIterator();
        while (iter.next()) |candidate| {
            if (keep_fid) |keep| {
                if (candidate == keep) continue;
            }
            if (candidate.dir_fd_owned or candidate.parent_fd_owned) {
                self.closeFidCachedFds(candidate);
                return;
            }
        }
    }

    fn deinitFids(self: *P9Server) void {
        var iter = self.fids.valueIterator();
        while (iter.next()) |fid| self.dropFid(fid);
        self.fids.deinit();
    }

    fn dropFid(self: *P9Server, fid: *Fid) void {
        self.closeFidDir(fid);
        self.closeFidCachedFds(fid);
        if (fid.fd) |fd| _ = std.c.close(fd);
        self.alloc.free(fid.rel);
    }

    /// Recreate a fid from snapshot state, re-opening the file when it
    /// had been opened (best effort: a vanished file leaves the fid
    /// unopened and later ops on it return EBADF, matching a file
    /// deleted underneath a live mount).
    pub fn restoreFid(
        self: *P9Server,
        alloc: Allocator,
        id: u32,
        rel: []const u8,
        open_flags: ?u32,
    ) !void {
        _ = alloc;
        if (!self.access_enabled) return;
        const owned = try self.alloc.dupe(u8, rel);
        errdefer self.alloc.free(owned);
        var fid = Fid{ .rel = owned, .open_linux_flags = open_flags };
        errdefer {
            self.closeFidCachedFds(&fid);
            if (fid.fd) |fd| _ = std.c.close(fd);
        }
        if (self.ensureRootFd()) |root_fd| {
            if (owned.len == 0) {
                fid.is_dir = true;
                self.setFidDirFd(&fid, .{ .fd = root_fd, .owned = false });
                if (open_flags) |flags| {
                    const fd = std.c.openat(root_fd, ".", linuxFlagsToDarwin(flags));
                    if (fd >= 0) fid.fd = fd;
                }
            } else {
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (resolveParentAtRoot(root_fd, owned, &name_buf)) |target| {
                    var st: HostStat = undefined;
                    if (c.fstatat(
                        target.dir.fd,
                        target.name_z.ptr,
                        &st,
                        c.AT_SYMLINK_NOFOLLOW,
                    ) == 0) {
                        const mode = statMode(st);
                        fid.is_symlink = std.c.S.ISLNK(mode);
                        fid.is_dir = std.c.S.ISDIR(mode);
                    }
                    if (open_flags) |flags| {
                        if (!fid.is_symlink) {
                            const fd = std.c.openat(
                                target.dir.fd,
                                target.name_z.ptr,
                                linuxFlagsToDarwin(flags),
                            );
                            if (fd >= 0) fid.fd = fd;
                        }
                    }
                    self.setFidParentFd(&fid, target.dir);
                } else |_| {}
            }
        } else |_| {}
        if (self.fids.fetchRemove(id)) |old| {
            var v = old.value;
            self.dropFid(&v);
        }
        try self.fids.put(id, fid);
    }

    // =========================================================================
    // Wire helpers
    // =========================================================================

    const Reader = struct {
        buf: []const u8,
        off: usize = 0,

        fn u8v(self: *Reader) !u8 {
            if (1 > self.buf.len - self.off) return error.Truncated;
            defer self.off += 1;
            return self.buf[self.off];
        }
        fn u16v(self: *Reader) !u16 {
            if (2 > self.buf.len - self.off) return error.Truncated;
            defer self.off += 2;
            return std.mem.readInt(u16, self.buf[self.off..][0..2], .little);
        }
        fn u32v(self: *Reader) !u32 {
            if (4 > self.buf.len - self.off) return error.Truncated;
            defer self.off += 4;
            return std.mem.readInt(u32, self.buf[self.off..][0..4], .little);
        }
        fn u64v(self: *Reader) !u64 {
            if (8 > self.buf.len - self.off) return error.Truncated;
            defer self.off += 8;
            return std.mem.readInt(u64, self.buf[self.off..][0..8], .little);
        }
        fn str(self: *Reader) ![]const u8 {
            const len = try self.u16v();
            if (len > self.buf.len - self.off) return error.Truncated;
            defer self.off += len;
            return self.buf[self.off..][0..len];
        }
        fn bytes(self: *Reader, len: usize) ![]const u8 {
            if (len > self.buf.len - self.off) return error.Truncated;
            defer self.off += len;
            return self.buf[self.off..][0..len];
        }
    };

    const Writer = struct {
        buf: []u8,
        limit: usize,
        off: usize = 7, // header written by finish()

        fn ensureUnusedCapacity(self: *Writer, len: usize) Error!void {
            if (self.off > self.limit or len > self.limit - self.off) return error.NoSpace;
        }
        fn setLimit(self: *Writer, limit: usize) void {
            self.limit = @min(self.buf.len, limit);
        }
        fn u8v(self: *Writer, v: u8) Error!void {
            try self.ensureUnusedCapacity(1);
            self.buf[self.off] = v;
            self.off += 1;
        }
        fn u16v(self: *Writer, v: u16) Error!void {
            try self.ensureUnusedCapacity(2);
            std.mem.writeInt(u16, self.buf[self.off..][0..2], v, .little);
            self.off += 2;
        }
        fn u32v(self: *Writer, v: u32) Error!void {
            try self.ensureUnusedCapacity(4);
            std.mem.writeInt(u32, self.buf[self.off..][0..4], v, .little);
            self.off += 4;
        }
        fn u64v(self: *Writer, v: u64) Error!void {
            try self.ensureUnusedCapacity(8);
            std.mem.writeInt(u64, self.buf[self.off..][0..8], v, .little);
            self.off += 8;
        }
        fn str(self: *Writer, s: []const u8) Error!void {
            if (s.len > std.math.maxInt(u16)) return error.NoSpace;
            const encoded_len = std.math.add(usize, @sizeOf(u16), s.len) catch
                return error.NoSpace;
            try self.ensureUnusedCapacity(encoded_len);
            try self.u16v(@intCast(s.len));
            @memcpy(self.buf[self.off..][0..s.len], s);
            self.off += s.len;
        }
        fn qid(self: *Writer, q: Qid) Error!void {
            try self.ensureUnusedCapacity(13);
            try self.u8v(q.type);
            try self.u32v(q.version);
            try self.u64v(q.path);
        }
        fn finish(self: *Writer, msg_type: u8, tag: u16) Error!usize {
            if (self.off > self.limit or self.off > std.math.maxInt(u32)) {
                return error.NoSpace;
            }
            std.mem.writeInt(u32, self.buf[0..4], @intCast(self.off), .little);
            self.buf[4] = msg_type;
            std.mem.writeInt(u16, self.buf[5..7], tag, .little);
            return self.off;
        }
    };

    const Qid = struct { type: u8, version: u32, path: u64 };

    fn qidFromStat(st: HostStat) Qid {
        const mode = statMode(st);
        const t: u8 = if (std.c.S.ISDIR(mode))
            0x80
        else if (std.c.S.ISLNK(mode))
            0x02
        else
            0x00;
        return .{
            .type = t,
            .version = @truncate(@as(u64, @bitCast(statMtimeSec(st)))),
            .path = @intCast(st.st_ino),
        };
    }

    fn statMode(st: HostStat) u32 {
        return @intCast(st.st_mode);
    }

    fn statAtimeSec(st: HostStat) i64 {
        if (comptime @hasField(HostStat, "st_atimespec")) {
            return @intCast(st.st_atimespec.tv_sec);
        }
        return @intCast(st.st_atim.tv_sec);
    }

    fn statAtimeNsec(st: HostStat) i64 {
        if (comptime @hasField(HostStat, "st_atimespec")) {
            return @intCast(st.st_atimespec.tv_nsec);
        }
        return @intCast(st.st_atim.tv_nsec);
    }

    fn statMtimeSec(st: HostStat) i64 {
        if (comptime @hasField(HostStat, "st_mtimespec")) {
            return @intCast(st.st_mtimespec.tv_sec);
        }
        return @intCast(st.st_mtim.tv_sec);
    }

    fn statMtimeNsec(st: HostStat) i64 {
        if (comptime @hasField(HostStat, "st_mtimespec")) {
            return @intCast(st.st_mtimespec.tv_nsec);
        }
        return @intCast(st.st_mtim.tv_nsec);
    }

    fn statCtimeSec(st: HostStat) i64 {
        if (comptime @hasField(HostStat, "st_ctimespec")) {
            return @intCast(st.st_ctimespec.tv_sec);
        }
        return @intCast(st.st_ctim.tv_sec);
    }

    fn statCtimeNsec(st: HostStat) i64 {
        if (comptime @hasField(HostStat, "st_ctimespec")) {
            return @intCast(st.st_ctimespec.tv_nsec);
        }
        return @intCast(st.st_ctim.tv_nsec);
    }

    fn lerror(w: *Writer, tag: u16, ecode: u32) usize {
        w.off = 7;
        w.u32v(ecode) catch return 0;
        return w.finish(Tlerror + 1, tag) catch return 0;
    }

    fn errnoToLinux() u32 {
        return switch (std.c.errno(@as(c_int, -1))) {
            .NOENT => L_ENOENT,
            .PERM => L_EPERM,
            .ACCES => L_EACCES,
            .EXIST => L_EEXIST,
            .XDEV => L_EXDEV,
            .NOTDIR => L_ENOTDIR,
            .ISDIR => L_EISDIR,
            .INVAL => L_EINVAL,
            .NOSPC => L_ENOSPC,
            .NOTEMPTY => L_ENOTEMPTY,
            .LOOP => L_ELOOP,
            .BADF => L_EBADF,
            .OPNOTSUPP => L_EOPNOTSUPP,
            else => L_EIO,
        };
    }

    // =========================================================================
    // Path handling (root_fd-anchored component-by-component *at helpers)
    // =========================================================================

    const DirHandle = struct {
        fd: std.c.fd_t,
        owned: bool,

        fn close(self: DirHandle) void {
            if (self.owned) _ = std.c.close(self.fd);
        }
    };

    const ResolvedParent = struct {
        dir: DirHandle,
        name_z: [:0]const u8,
    };

    fn dirNoFollowFlags() std.c.O {
        var oflags = std.c.O{};
        oflags.ACCMODE = .RDONLY;
        oflags.DIRECTORY = true;
        oflags.NOFOLLOW = true;
        oflags.CLOEXEC = true;
        return oflags;
    }

    /// Open a child directory with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`,
    /// falling back to macOS `O_SEARCH` (`O_EXEC | O_DIRECTORY`) on `EACCES`
    /// so execute-only directories remain traversable.
    fn openDirChild(parent_fd: std.c.fd_t, name_z: [*:0]const u8) std.c.fd_t {
        const oflags = dirNoFollowFlags();
        const fd = std.c.openat(parent_fd, name_z, oflags);
        if (fd >= 0) return fd;
        if (comptime builtin.os.tag == .macos) {
            if (std.c.errno(@as(c_int, -1)) == .ACCES) {
                // macOS O_EXEC = 0x40000000; O_SEARCH = O_EXEC | O_DIRECTORY.
                const raw: u32 = (@as(u32, @bitCast(oflags)) & ~@as(u32, 0x3)) | 0x4000_0000;
                return std.c.openat(parent_fd, name_z, @bitCast(raw));
            }
        }
        return fd;
    }

    fn baseName(rel: []const u8) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, rel, '/')) |sep| {
            return rel[sep + 1 ..];
        }
        return rel;
    }

    /// Obtain a directory handle for `fid` (borrowed if cached, owned fallback if cache full).
    fn borrowOrOpenFidDir(self: *P9Server, fid: *Fid) Error!DirHandle {
        if (fid.is_symlink) return error.Access;
        if (fid.dir_fd) |fd| return .{ .fd = fd, .owned = false };
        const root_fd = try self.ensureRootFd();
        if (fid.rel.len == 0) {
            fid.is_dir = true;
            self.setFidDirFd(fid, .{ .fd = root_fd, .owned = false });
            return .{ .fd = root_fd, .owned = false };
        }
        const dir_handle = if (fid.parent_fd) |pfd| blk: {
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const name_z = try nameZInto(baseName(fid.rel), &name_buf);
            const fd = openDirChild(pfd, name_z.ptr);
            if (fd < 0) return error.Errno;
            break :blk DirHandle{ .fd = fd, .owned = true };
        } else try openDirAtRoot(root_fd, fid.rel);
        fid.is_dir = true;
        if (self.cached_fds < MAX_CACHED_FDS) {
            self.setFidDirFd(fid, dir_handle);
            return .{ .fd = fid.dir_fd.?, .owned = false };
        }
        return dir_handle;
    }

    /// Resolve a non-root `fid` to its parent dir handle and basename without
    /// walking from `root_fd` when `fid.parent_fd` is already cached.
    fn resolveFidParent(
        self: *P9Server,
        fid: *Fid,
        name_storage: []u8,
    ) Error!ResolvedParent {
        assert(fid.rel.len > 0);
        if (fid.parent_fd) |pfd| {
            const name_z = try nameZInto(baseName(fid.rel), name_storage);
            return .{
                .dir = .{ .fd = pfd, .owned = false },
                .name_z = name_z,
            };
        }
        const root_fd = try self.ensureRootFd();
        const target = try resolveParentAtRoot(root_fd, fid.rel, name_storage);
        if (target.dir.owned and self.cached_fds < MAX_CACHED_FDS) {
            self.setFidParentFd(fid, target.dir);
            return .{
                .dir = .{ .fd = fid.parent_fd.?, .owned = false },
                .name_z = target.name_z,
            };
        }
        return target;
    }

    fn dupDirHandle(fd: std.c.fd_t) ?DirHandle {
        const duped = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (duped < 0) return null;
        return .{ .fd = duped, .owned = true };
    }

    fn statFid(self: *P9Server, fid: *Fid) Error!HostStat {
        var st: HostStat = undefined;
        if (fid.fd) |fd| {
            if (c.fstat(fd, &st) != 0) return error.Stat;
            return st;
        }
        if (fid.rel.len == 0) {
            const root_fd = try self.ensureRootFd();
            if (c.fstat(root_fd, &st) != 0) return error.Stat;
            return st;
        }
        if (fid.dir_fd) |dfd| {
            if (c.fstat(dfd, &st) != 0 or st.st_nlink == 0) return error.Stat;
            return st;
        }
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target = try self.resolveFidParent(fid, &name_buf);
        defer target.dir.close();
        if (c.fstatat(target.dir.fd, target.name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Stat;
        }
        return st;
    }

    fn nameZInto(name: []const u8, storage: []u8) Error![:0]const u8 {
        if (!validName(name)) return error.Access;
        if (name.len >= storage.len) return error.Invalid;
        @memcpy(storage[0..name.len], name);
        storage[name.len] = 0;
        return storage[0..name.len :0];
    }

    /// Resolve a relative directory path component-by-component from `root_fd`
    /// with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, refusing any symlink or
    /// invalid component along the way.
    fn openDirAtRoot(root_fd: std.c.fd_t, rel: []const u8) Error!DirHandle {
        if (rel.len == 0) return .{ .fd = root_fd, .owned = false };
        if (rel[0] == '/') return error.Access;
        var cur: DirHandle = .{ .fd = root_fd, .owned = false };
        errdefer cur.close();

        var comp_buf: [std.fs.max_path_bytes]u8 = undefined;
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |comp| {
            const comp_z = try nameZInto(comp, &comp_buf);
            const next_fd = openDirChild(cur.fd, comp_z.ptr);
            if (next_fd < 0) return error.Errno;
            cur.close();
            cur = .{ .fd = next_fd, .owned = true };
        }
        return cur;
    }

    /// Resolve a non-empty relative path to its verified non-symlink parent
    /// directory fd (anchored inside `root_fd`) and NUL-terminated final
    /// component name.
    fn resolveParentAtRoot(
        root_fd: std.c.fd_t,
        rel: []const u8,
        name_storage: []u8,
    ) Error!ResolvedParent {
        assert(rel.len > 0);
        if (rel[0] == '/') return error.Access;
        const parent_rel, const final_name = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |sep|
            .{ rel[0..sep], rel[sep + 1 ..] }
        else
            .{ "", rel };

        const name_z = try nameZInto(final_name, name_storage);
        const dir = try openDirAtRoot(root_fd, parent_rel);
        return .{ .dir = dir, .name_z = name_z };
    }

    fn childRelAlloc(self: *P9Server, parent: []const u8, name: []const u8) Error![]u8 {
        assert(parent.len <= MSIZE_MAX);
        assert(validName(name));
        const separator_len: usize = @intFromBool(parent.len > 0);
        const prefix_len = std.math.add(usize, parent.len, separator_len) catch
            return error.Invalid;
        const rel_len = std.math.add(usize, prefix_len, name.len) catch return error.Invalid;
        if (rel_len > MSIZE_MAX) return error.Invalid;

        const rel = try self.alloc.alloc(u8, rel_len);
        @memcpy(rel[0..parent.len], parent);
        if (parent.len > 0) rel[parent.len] = '/';
        @memcpy(rel[prefix_len..], name);
        return rel;
    }

    fn validName(name: []const u8) bool {
        if (name.len == 0) return false;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
        if (std.mem.indexOfScalar(u8, name, 0) != null) return false;
        return true;
    }

    fn statAtRoot(root_fd: std.c.fd_t, rel: []const u8) Error!HostStat {
        var st: HostStat = undefined;
        if (rel.len == 0) {
            if (c.fstat(root_fd, &st) != 0) return error.Stat;
            return st;
        }
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target = try resolveParentAtRoot(root_fd, rel, &name_buf);
        defer target.dir.close();
        if (c.fstatat(target.dir.fd, target.name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Stat;
        }
        return st;
    }

    /// Zero-copy vectored `Tread`: reads directly into guest memory `iovs` via
    /// `preadv`, writing only the 11-byte Rread/Rlerror header into `resp_hdr`.
    /// Returns total R-message bytes (header + payload, or 11 on error).
    pub fn handleReadVectored(
        self: *P9Server,
        req_hdr: []const u8,
        resp_hdr: *[11]u8,
        iovs: []std.posix.iovec,
    ) usize {
        var w = Writer{ .buf = resp_hdr, .limit = resp_hdr.len };
        if (req_hdr.len < 23) return lerror(&w, 0, L_EINVAL);
        const declared_size = std.mem.readInt(u32, req_hdr[0..4], .little);
        const msg_type = req_hdr[4];
        const tag = std.mem.readInt(u16, req_hdr[5..7], .little);
        if (msg_type != Tread or declared_size != 23 or declared_size > self.msize) {
            return lerror(&w, tag, L_EINVAL);
        }
        if (!self.access_enabled) return lerror(&w, tag, L_EACCES);

        const fid_id = std.mem.readInt(u32, req_hdr[7..11], .little);
        const offset = std.mem.readInt(u64, req_hdr[11..19], .little);
        const count = std.mem.readInt(u32, req_hdr[19..23], .little);
        const fid = self.getFid(fid_id) catch return lerror(&w, tag, L_EBADF);
        const fd = fid.fd orelse return lerror(&w, tag, L_EBADF);

        const max_bytes: usize = @min(@as(usize, count), @as(usize, self.msize) - 11);
        const capped = trimIovecs(iovs, max_bytes);
        var bytes_read: usize = 0;
        if (capped.len > 0) {
            const off = std.math.cast(std.c.off_t, offset) orelse return lerror(&w, tag, L_EINVAL);
            while (true) {
                const rc = preadv(fd, capped.ptr, @intCast(capped.len), off);
                if (rc < 0) {
                    if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                    return lerror(&w, tag, errnoToLinux());
                }
                bytes_read = @intCast(rc);
                break;
            }
        }

        const total_len: u32 = @intCast(11 + bytes_read);
        std.mem.writeInt(u32, resp_hdr[0..4], total_len, .little);
        resp_hdr[4] = Tread + 1;
        std.mem.writeInt(u16, resp_hdr[5..7], tag, .little);
        std.mem.writeInt(u32, resp_hdr[7..11], @intCast(bytes_read), .little);
        return total_len;
    }

    /// Zero-copy vectored `Twrite`: writes directly from guest memory `iovs`
    /// via `pwritev`, writing the 11-byte Rwrite/Rlerror reply into `resp_hdr`.
    pub fn handleWriteVectored(
        self: *P9Server,
        req_hdr: []const u8,
        iovs: []std.posix.iovec_const,
        available_payload: usize,
        total_readable_bytes: usize,
        resp_hdr: *[11]u8,
    ) usize {
        var w = Writer{ .buf = resp_hdr, .limit = resp_hdr.len };
        if (req_hdr.len < 23) return lerror(&w, 0, L_EINVAL);
        const declared_size = std.mem.readInt(u32, req_hdr[0..4], .little);
        const msg_type = req_hdr[4];
        const tag = std.mem.readInt(u16, req_hdr[5..7], .little);
        if (msg_type != Twrite or declared_size < 23 or
            declared_size > total_readable_bytes or declared_size > self.msize)
        {
            return lerror(&w, tag, L_EINVAL);
        }
        if (!self.access_enabled or self.read_only) return lerror(&w, tag, L_EACCES);

        const fid_id = std.mem.readInt(u32, req_hdr[7..11], .little);
        const offset = std.mem.readInt(u64, req_hdr[11..19], .little);
        const count = std.mem.readInt(u32, req_hdr[19..23], .little);
        if (@as(u64, count) + 23 > declared_size or count > available_payload) {
            return lerror(&w, tag, L_EINVAL);
        }
        const fid = self.getFid(fid_id) catch return lerror(&w, tag, L_EBADF);
        const fd = fid.fd orelse return lerror(&w, tag, L_EBADF);

        const capped = trimConstIovecs(iovs, count);
        var written: usize = 0;
        if (capped.len > 0) {
            const off = std.math.cast(std.c.off_t, offset) orelse return lerror(&w, tag, L_EINVAL);
            while (true) {
                const rc = pwritev(fd, capped.ptr, @intCast(capped.len), off);
                if (rc < 0) {
                    if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                    return lerror(&w, tag, errnoToLinux());
                }
                written = @intCast(rc);
                break;
            }
        }

        std.mem.writeInt(u32, resp_hdr[0..4], 11, .little);
        resp_hdr[4] = Twrite + 1;
        std.mem.writeInt(u16, resp_hdr[5..7], tag, .little);
        std.mem.writeInt(u32, resp_hdr[7..11], @intCast(written), .little);
        return 11;
    }

    fn trimIovecs(iovs: []std.posix.iovec, max_bytes: usize) []std.posix.iovec {
        var rem = max_bytes;
        var count: usize = 0;
        for (iovs) |*v| {
            if (rem == 0) break;
            if (v.len > rem) v.len = rem;
            rem -= v.len;
            count += 1;
        }
        return iovs[0..count];
    }

    fn trimConstIovecs(
        iovs: []std.posix.iovec_const,
        max_bytes: usize,
    ) []std.posix.iovec_const {
        var rem = max_bytes;
        var count: usize = 0;
        for (iovs) |*v| {
            if (rem == 0) break;
            if (v.len > rem) v.len = rem;
            rem -= v.len;
            count += 1;
        }
        return iovs[0..count];
    }

    // =========================================================================
    // Dispatch
    // =========================================================================

    /// Handle one T-message; encodes the R-message into resp and returns
    /// its length. resp must hold at least msize bytes.
    pub fn handle(self: *P9Server, req: []const u8, resp: []u8) usize {
        var w = Writer{ .buf = resp, .limit = @min(resp.len, self.msize) };
        if (req.len < 7) return lerror(&w, 0, L_EINVAL);
        const declared_size = std.mem.readInt(u32, req[0..4], .little);
        const tag = std.mem.readInt(u16, req[5..7], .little);
        if (declared_size < 7 or declared_size > req.len or declared_size > self.msize) {
            return lerror(&w, tag, L_EINVAL);
        }
        var r = Reader{ .buf = req[0..declared_size], .off = 4 };
        const msg_type = r.u8v() catch unreachable;
        _ = r.u16v() catch unreachable;

        return self.dispatch(msg_type, tag, &r, &w) catch |err| switch (err) {
            error.Truncated => lerror(&w, tag, L_EINVAL),
            error.Errno => lerror(&w, tag, errnoToLinux()),
            error.Stat => lerror(&w, tag, L_ENOENT),
            error.BadFid => lerror(&w, tag, L_EBADF),
            error.NotSupported => lerror(&w, tag, L_EOPNOTSUPP),
            error.Invalid => lerror(&w, tag, L_EINVAL),
            error.Access => lerror(&w, tag, L_EACCES),
            error.OutOfMemory => lerror(&w, tag, L_EIO),
            error.NoSpace => lerror(&w, tag, L_ENOSPC),
        };
    }

    const Error = error{
        Truncated,
        Errno,
        Stat,
        BadFid,
        NotSupported,
        Invalid,
        Access,
        OutOfMemory,
        NoSpace,
    };

    fn getFid(self: *P9Server, id: u32) Error!*Fid {
        return self.fids.getPtr(id) orelse error.BadFid;
    }

    /// Requests that create, modify, or delete filesystem content.
    /// Tlopen is checked separately (only write-intent opens mutate).
    fn isMutating(msg_type: u8) bool {
        return switch (msg_type) {
            Tlcreate,
            Tsymlink,
            Tmknod,
            Trename,
            Trenameat,
            Tlink,
            Tsetattr,
            Tmkdir,
            Tunlinkat,
            Twrite,
            Tremove,
            => true,
            else => false,
        };
    }

    fn dispatch(self: *P9Server, msg_type: u8, tag: u16, r: *Reader, w: *Writer) Error!usize {
        // Host-side read-only enforcement: reject mutating requests
        // before touching the filesystem. error.Access maps to EACCES,
        // which the guest surfaces on the write/create/unlink.
        if (!self.access_enabled) return error.Access;
        if (self.read_only and isMutating(msg_type)) return error.Access;
        switch (msg_type) {
            Tversion => {
                const client_msize = try r.u32v();
                const version = try r.str();
                const response_version = if (std.mem.eql(u8, version, "9P2000.L"))
                    "9P2000.L"
                else
                    "unknown";
                const response_size = 7 + @sizeOf(u32) + @sizeOf(u16) + response_version.len;
                if (client_msize < response_size) return error.Invalid;
                self.msize = @min(client_msize, MSIZE_MAX);
                w.setLimit(self.msize);
                // Fresh session: drop all fids.
                var iter = self.fids.valueIterator();
                while (iter.next()) |fid| self.dropFid(fid);
                self.fids.clearRetainingCapacity();
                try w.u32v(self.msize);
                try w.str(response_version);
                return try w.finish(Tversion + 1, tag);
            },
            Tattach => {
                const fid = try r.u32v();
                const root_fd = try self.ensureRootFd();
                var st: HostStat = undefined;
                if (c.fstat(root_fd, &st) != 0) return error.Stat;
                const rel = try self.alloc.dupe(u8, "");
                errdefer self.alloc.free(rel);
                if (self.fids.fetchRemove(fid)) |old| {
                    var v = old.value;
                    self.dropFid(&v);
                }
                try self.fids.put(fid, .{
                    .rel = rel,
                    .dir_fd = root_fd,
                    .dir_fd_owned = false,
                    .is_dir = true,
                });
                try w.qid(qidFromStat(st));
                return try w.finish(Tattach + 1, tag);
            },
            Twalk => {
                const fid = try r.u32v();
                const newfid = try r.u32v();
                const nwname = try r.u16v();
                const src = try self.getFid(fid);
                if (nwname > 0 and src.is_symlink) return error.Access;

                const root_fd = try self.ensureRootFd();
                var cur_dir: DirHandle = .{ .fd = -1, .owned = false };
                defer cur_dir.close();
                if (nwname > 0) {
                    cur_dir = try self.borrowOrOpenFidDir(src);
                }

                var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (src.rel.len >= rel_buf.len) return error.Invalid;
                @memcpy(rel_buf[0..src.rel.len], src.rel);
                var rel_len: usize = src.rel.len;

                var qid_stack: [MAX_QIDS_STACK]Qid = undefined;
                var qid_heap: std.ArrayListUnmanaged(Qid) = .empty;
                defer qid_heap.deinit(self.alloc);
                var qid_count: usize = 0;

                var i: u16 = 0;
                var target_is_symlink = src.is_symlink;
                var target_is_dir = src.is_dir;
                var can_descend = true;
                while (i < nwname) : (i += 1) {
                    const name = try r.str();
                    // Never traverse through an intermediate symlink or non-dir
                    // (prevents sandbox escape via symlink-to-host-dir).
                    if (target_is_symlink or !can_descend) break;
                    if (!validName(name)) {
                        if (qid_count == 0) return error.Access;
                        break;
                    }
                    const prev_len = rel_len;
                    const sep: usize = @intFromBool(rel_len > 0);
                    const next_len = std.math.add(usize, rel_len + sep, name.len) catch {
                        if (qid_count == 0) return error.Invalid;
                        break;
                    };
                    if (next_len >= rel_buf.len or next_len > MSIZE_MAX) {
                        if (qid_count == 0) return error.Invalid;
                        break;
                    }
                    if (sep != 0) rel_buf[rel_len] = '/';
                    @memcpy(rel_buf[rel_len + sep ..][0..name.len], name);
                    rel_buf[next_len] = 0;

                    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const name_z = nameZInto(name, &name_buf) catch {
                        if (qid_count == 0) return error.Invalid;
                        break;
                    };
                    var st: HostStat = undefined;
                    if (i + 1 < nwname) {
                        // Intermediate component: open directory directly with O_NOFOLLOW
                        // and fstat the fd to avoid a separate path lookup + TOCTOU.
                        const next_fd = openDirChild(cur_dir.fd, name_z.ptr);
                        if (next_fd >= 0) {
                            if (c.fstat(next_fd, &st) != 0) {
                                _ = std.c.close(next_fd);
                                rel_len = prev_len;
                                break;
                            }
                            cur_dir.close();
                            cur_dir = .{ .fd = next_fd, .owned = true };
                        } else {
                            if (c.fstatat(cur_dir.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
                                rel_len = prev_len;
                                break;
                            }
                            can_descend = false;
                        }
                    } else {
                        if (c.fstatat(cur_dir.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
                            rel_len = prev_len;
                            break;
                        }
                    }
                    rel_len = next_len;
                    const mode = statMode(st);
                    target_is_symlink = std.c.S.ISLNK(mode);
                    target_is_dir = std.c.S.ISDIR(mode);
                    const q = qidFromStat(st);
                    if (qid_count < qid_stack.len) {
                        qid_stack[qid_count] = q;
                    } else {
                        if (qid_heap.items.len == 0) {
                            try qid_heap.ensureTotalCapacity(self.alloc, nwname);
                            qid_heap.appendSliceAssumeCapacity(&qid_stack);
                        }
                        try qid_heap.append(self.alloc, q);
                    }
                    qid_count += 1;
                }

                // Only a FULL walk moves/creates newfid (9p semantics).
                if (qid_count == nwname) {
                    if (nwname == 0 and newfid == fid) {
                        // In-place clone of same fid is a no-op.
                    } else {
                        const owned = try self.alloc.dupe(u8, rel_buf[0..rel_len]);
                        errdefer self.alloc.free(owned);
                        var new_entry = Fid{
                            .rel = owned,
                            .is_dir = target_is_dir,
                            .is_symlink = target_is_symlink,
                        };
                        errdefer self.closeFidCachedFds(&new_entry);
                        if (nwname == 0) {
                            if (owned.len == 0) {
                                new_entry.is_dir = true;
                                self.setFidDirFd(&new_entry, .{ .fd = root_fd, .owned = false });
                            } else {
                                if (src.dir_fd) |dfd| {
                                    if (!src.dir_fd_owned) {
                                        self.setFidDirFd(&new_entry, .{ .fd = dfd, .owned = false });
                                    } else if (self.cached_fds < MAX_CACHED_FDS) {
                                        if (dupDirHandle(dfd)) |h| self.setFidDirFd(&new_entry, h);
                                    }
                                }
                                if (src.parent_fd) |pfd| {
                                    if (!src.parent_fd_owned) {
                                        self.setFidParentFd(&new_entry, .{ .fd = pfd, .owned = false });
                                    } else if (self.cached_fds < MAX_CACHED_FDS) {
                                        if (dupDirHandle(pfd)) |h| self.setFidParentFd(&new_entry, h);
                                    }
                                }
                            }
                        } else if (cur_dir.fd >= 0) {
                            if (cur_dir.owned) {
                                const transferred = cur_dir;
                                cur_dir = .{ .fd = -1, .owned = false };
                                self.setFidParentFd(&new_entry, transferred);
                            } else if (cur_dir.fd == root_fd) {
                                self.setFidParentFd(&new_entry, .{ .fd = root_fd, .owned = false });
                            } else if (self.cached_fds < MAX_CACHED_FDS) {
                                if (dupDirHandle(cur_dir.fd)) |h| self.setFidParentFd(&new_entry, h);
                            }
                        }
                        if (self.fids.fetchRemove(newfid)) |old| {
                            var v = old.value;
                            self.dropFid(&v);
                        }
                        try self.fids.put(newfid, new_entry);
                    }
                } else if (nwname > 0 and qid_count == 0) {
                    return lerror(w, tag, L_ENOENT);
                }

                try w.u16v(@intCast(qid_count));
                const qids = if (qid_heap.items.len > 0) qid_heap.items else qid_stack[0..qid_count];
                for (qids) |q| try w.qid(q);
                return try w.finish(Twalk + 1, tag);
            },
            Tlopen => {
                const fid_id = try r.u32v();
                const flags = try r.u32v();
                // On a read-only share, refuse to open for writing (or
                // to truncate) so the write is denied at open, matching
                // a real read-only mount.
                if (self.read_only and
                    (flags & (L_O_WRONLY | L_O_RDWR | L_O_TRUNC | L_O_CREAT)) != 0)
                {
                    return error.Access;
                }
                const fid = try self.getFid(fid_id);
                const root_fd = try self.ensureRootFd();

                const fd = if (fid.rel.len == 0)
                    std.c.openat(root_fd, ".", linuxFlagsToDarwin(flags))
                else blk: {
                    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const target = try self.resolveFidParent(fid, &name_buf);
                    defer target.dir.close();
                    break :blk std.c.openat(
                        target.dir.fd,
                        target.name_z.ptr,
                        linuxFlagsToDarwin(flags),
                    );
                };
                if (fd < 0) return error.Errno;
                self.closeFidDir(fid);
                if (fid.fd) |old| _ = std.c.close(old);
                fid.fd = fd;
                fid.open_linux_flags = flags;

                var st: HostStat = undefined;
                if (c.fstat(fd, &st) != 0) return error.Errno;
                try w.qid(qidFromStat(st));
                try w.u32v(0); // iounit: use msize-derived default
                return try w.finish(Tlopen + 1, tag);
            },
            Tlcreate => {
                const fid_id = try r.u32v();
                const name = try r.str();
                const flags = try r.u32v();
                const mode = try r.u32v();
                _ = try r.u32v(); // gid
                if (!validName(name)) return error.Access;
                const fid = try self.getFid(fid_id);
                if (fid.is_symlink) return error.Access;

                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const name_z = try nameZInto(name, &name_buf);
                const parent = try self.borrowOrOpenFidDir(fid);
                defer parent.close();

                const rel = try self.childRelAlloc(fid.rel, name);
                errdefer self.alloc.free(rel);

                var oflags = linuxFlagsToDarwin(flags);
                oflags.CREAT = true;
                const fd = std.c.openat(
                    parent.fd,
                    name_z.ptr,
                    oflags,
                    @as(std.c.mode_t, @intCast(mode & 0o7777)),
                );
                if (fd < 0) return error.Errno;

                // The fid now refers to the created (open) file; old dir_fd becomes parent_fd.
                const old_dir_fd = fid.dir_fd;
                const old_dir_owned = fid.dir_fd_owned;
                fid.dir_fd = null;
                fid.dir_fd_owned = false;
                if (old_dir_owned) {
                    assert(self.cached_fds > 0);
                    self.cached_fds -= 1;
                }
                self.closeFidDir(fid);
                self.closeFidCachedFds(fid);
                if (old_dir_fd) |dfd| {
                    self.setFidParentFd(fid, .{ .fd = dfd, .owned = old_dir_owned });
                }
                if (fid.fd) |old| _ = std.c.close(old);
                self.alloc.free(fid.rel);
                fid.rel = rel;
                fid.fd = fd;
                fid.is_dir = false;
                fid.is_symlink = false;
                // On restore, re-open WITHOUT re-creating/truncating.
                fid.open_linux_flags = flags & ~@as(u32, L_O_CREAT | L_O_EXCL | L_O_TRUNC);

                var st: HostStat = undefined;
                if (c.fstat(fd, &st) != 0) return error.Errno;
                try w.qid(qidFromStat(st));
                try w.u32v(0);
                return try w.finish(Tlcreate + 1, tag);
            },
            Tsymlink => {
                const fid_id = try r.u32v();
                const name = try r.str();
                const symtgt = try r.str();
                _ = try r.u32v(); // gid
                if (!validName(name)) return error.Access;
                if (symtgt.len == 0 or std.mem.indexOfScalar(u8, symtgt, 0) != null) {
                    return error.Invalid;
                }
                const fid = try self.getFid(fid_id);
                if (fid.is_symlink) return error.Access;

                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const name_z = try nameZInto(name, &name_buf);
                var tgt_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (symtgt.len >= tgt_buf.len) return error.Invalid;
                @memcpy(tgt_buf[0..symtgt.len], symtgt);
                tgt_buf[symtgt.len] = 0;

                const parent = try self.borrowOrOpenFidDir(fid);
                defer parent.close();
                if (symlinkat(tgt_buf[0..symtgt.len :0].ptr, parent.fd, name_z.ptr) != 0) {
                    return error.Errno;
                }
                var st: HostStat = undefined;
                if (c.fstatat(parent.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
                    return error.Stat;
                }
                try w.qid(qidFromStat(st));
                return try w.finish(Tsymlink + 1, tag);
            },
            Tmknod => {
                const dfid_id = try r.u32v();
                const name = try r.str();
                const mode = try r.u32v();
                _ = try r.u32v(); // major
                _ = try r.u32v(); // minor
                _ = try r.u32v(); // gid
                if (!validName(name)) return error.Access;
                const dfid = try self.getFid(dfid_id);
                if (dfid.is_symlink) return error.Access;

                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const name_z = try nameZInto(name, &name_buf);
                const parent = try self.borrowOrOpenFidDir(dfid);
                defer parent.close();

                const ftype = mode & 0o170000;
                const perms: std.c.mode_t = @intCast(mode & 0o7777);
                if (ftype == 0o010000) {
                    // S_IFIFO
                    if (mkfifoat(parent.fd, name_z.ptr, perms) != 0) return error.Errno;
                } else if (ftype == 0o100000 or ftype == 0) {
                    // S_IFREG
                    var oflags = std.c.O{};
                    oflags.ACCMODE = .WRONLY;
                    oflags.CREAT = true;
                    oflags.EXCL = true;
                    oflags.NOFOLLOW = true;
                    oflags.CLOEXEC = true;
                    const fd = std.c.openat(parent.fd, name_z.ptr, oflags, perms);
                    if (fd < 0) return error.Errno;
                    _ = std.c.close(fd);
                } else {
                    // Refuse character/block device nodes and raw mknod sockets.
                    return error.NotSupported;
                }

                var st: HostStat = undefined;
                if (c.fstatat(parent.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
                    return error.Stat;
                }
                try w.qid(qidFromStat(st));
                return try w.finish(Tmknod + 1, tag);
            },
            Trename => {
                const fid_id = try r.u32v();
                const dfid_id = try r.u32v();
                const new_name = try r.str();
                if (!validName(new_name)) return error.Access;
                const fid = try self.getFid(fid_id);
                if (fid.rel.len == 0) return error.Access;
                const dfid = try self.getFid(dfid_id);
                if (dfid.is_symlink) return error.Access;

                var old_name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const old_target = try self.resolveFidParent(fid, &old_name_buf);
                defer old_target.dir.close();
                var new_name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const new_name_z = try nameZInto(new_name, &new_name_buf);
                const new_dir = try self.borrowOrOpenFidDir(dfid);
                defer new_dir.close();

                const new_rel = try self.childRelAlloc(dfid.rel, new_name);
                errdefer self.alloc.free(new_rel);

                if (renameat(
                    old_target.dir.fd,
                    old_target.name_z.ptr,
                    new_dir.fd,
                    new_name_z.ptr,
                ) != 0) return error.Errno;

                // Update fid path and cached parent_fd (preserve dir_fd if directory).
                self.alloc.free(fid.rel);
                fid.rel = new_rel;
                if (fid.parent_fd) |pfd| {
                    if (fid.parent_fd_owned) {
                        _ = std.c.close(pfd);
                        assert(self.cached_fds > 0);
                        self.cached_fds -= 1;
                    }
                    fid.parent_fd = null;
                    fid.parent_fd_owned = false;
                }
                const root_fd = try self.ensureRootFd();
                if (new_dir.fd == root_fd) {
                    self.setFidParentFd(fid, .{ .fd = root_fd, .owned = false });
                } else if (self.cached_fds < MAX_CACHED_FDS) {
                    if (dupDirHandle(new_dir.fd)) |h| self.setFidParentFd(fid, h);
                }
                return try w.finish(Trename + 1, tag);
            },
            Trenameat => {
                const olddirfid_id = try r.u32v();
                const oldname = try r.str();
                const newdirfid_id = try r.u32v();
                const newname = try r.str();
                if (!validName(oldname) or !validName(newname)) return error.Access;
                const olddirfid = try self.getFid(olddirfid_id);
                if (olddirfid.is_symlink) return error.Access;
                const newdirfid = try self.getFid(newdirfid_id);
                if (newdirfid.is_symlink) return error.Access;

                var old_buf: [std.fs.max_path_bytes]u8 = undefined;
                const old_z = try nameZInto(oldname, &old_buf);
                var new_buf: [std.fs.max_path_bytes]u8 = undefined;
                const new_z = try nameZInto(newname, &new_buf);

                const old_dir = try self.borrowOrOpenFidDir(olddirfid);
                defer old_dir.close();
                const new_dir = try self.borrowOrOpenFidDir(newdirfid);
                defer new_dir.close();

                if (renameat(old_dir.fd, old_z.ptr, new_dir.fd, new_z.ptr) != 0) {
                    return error.Errno;
                }
                return try w.finish(Trenameat + 1, tag);
            },
            Tlink => {
                const dfid_id = try r.u32v();
                const fid_id = try r.u32v();
                const name = try r.str();
                if (!validName(name)) return error.Access;
                const dfid = try self.getFid(dfid_id);
                if (dfid.is_symlink) return error.Access;
                const fid = try self.getFid(fid_id);
                if (fid.rel.len == 0) return error.Access;

                var old_buf: [std.fs.max_path_bytes]u8 = undefined;
                const old_target = try self.resolveFidParent(fid, &old_buf);
                defer old_target.dir.close();
                var new_buf: [std.fs.max_path_bytes]u8 = undefined;
                const new_z = try nameZInto(name, &new_buf);
                const new_dir = try self.borrowOrOpenFidDir(dfid);
                defer new_dir.close();

                // flags = 0: never follow symlinks (AT_SYMLINK_FOLLOW not set).
                if (linkat(old_target.dir.fd, old_target.name_z.ptr, new_dir.fd, new_z.ptr, 0) != 0) {
                    return error.Errno;
                }
                return try w.finish(Tlink + 1, tag);
            },
            Tgetattr => {
                const fid_id = try r.u32v();
                _ = try r.u64v(); // request_mask: we always fill the basics
                const fid = try self.getFid(fid_id);
                const st = try self.statFid(fid);

                try w.u64v(0x000007ff); // valid: P9_GETATTR_BASIC
                try w.qid(qidFromStat(st));
                try w.u32v(statMode(st));
                try w.u32v(@intCast(st.st_uid));
                try w.u32v(@intCast(st.st_gid));
                try w.u64v(@intCast(st.st_nlink));
                try w.u64v(@bitCast(@as(i64, @intCast(st.st_rdev))));
                try w.u64v(@bitCast(@as(i64, @intCast(st.st_size))));
                try w.u64v(4096); // blksize
                try w.u64v(@bitCast(@as(i64, @intCast(st.st_blocks))));
                try w.u64v(@bitCast(statAtimeSec(st)));
                try w.u64v(@bitCast(statAtimeNsec(st)));
                try w.u64v(@bitCast(statMtimeSec(st)));
                try w.u64v(@bitCast(statMtimeNsec(st)));
                try w.u64v(@bitCast(statCtimeSec(st)));
                try w.u64v(@bitCast(statCtimeNsec(st)));
                try w.u64v(0); // btime sec
                try w.u64v(0); // btime nsec
                try w.u64v(0); // gen
                try w.u64v(0); // data_version
                return try w.finish(Tgetattr + 1, tag);
            },
            Tsetattr => {
                const fid_id = try r.u32v();
                const valid = try r.u32v();
                const mode = try r.u32v();
                _ = try r.u32v(); // uid
                _ = try r.u32v(); // gid
                const size = try r.u64v();
                const fid = try self.getFid(fid_id);
                if (fid.is_symlink) return error.Access;
                const root_fd = try self.ensureRootFd();

                const SETATTR_MODE: u32 = 0x1;
                const SETATTR_SIZE: u32 = 0x8;
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                var resolved: ?ResolvedParent = null;
                defer if (resolved) |target| target.dir.close();
                if (fid.fd == null and fid.rel.len > 0 and
                    (valid & (SETATTR_SIZE | SETATTR_MODE)) != 0)
                {
                    resolved = try self.resolveFidParent(fid, &name_buf);
                }

                if (valid & SETATTR_SIZE != 0) {
                    const trunc_size = std.math.cast(std.c.off_t, size) orelse return error.Invalid;
                    if (fid.fd) |fd| {
                        if (std.c.ftruncate(fd, trunc_size) != 0) return error.Errno;
                    } else {
                        var oflags = std.c.O{};
                        oflags.ACCMODE = .WRONLY;
                        oflags.NOFOLLOW = true;
                        oflags.CLOEXEC = true;
                        const fd = if (resolved) |target|
                            std.c.openat(target.dir.fd, target.name_z.ptr, oflags)
                        else
                            std.c.openat(root_fd, ".", oflags);
                        if (fd < 0) return error.Errno;
                        defer _ = std.c.close(fd);
                        if (std.c.ftruncate(fd, trunc_size) != 0) return error.Errno;
                    }
                }
                if (valid & SETATTR_MODE != 0) {
                    if (fid.fd) |fd| {
                        if (std.c.fchmod(fd, @intCast(mode & 0o7777)) != 0) return error.Errno;
                    } else if (resolved) |target| {
                        if (c.fchmodat(
                            target.dir.fd,
                            target.name_z.ptr,
                            @intCast(mode & 0o7777),
                            c.AT_SYMLINK_NOFOLLOW,
                        ) != 0) return error.Errno;
                    } else {
                        if (std.c.fchmod(root_fd, @intCast(mode & 0o7777)) != 0) return error.Errno;
                    }
                }
                // Timestamps/ownership: accepted and ignored.
                return try w.finish(Tsetattr + 1, tag);
            },
            Treaddir => {
                const fid_id = try r.u32v();
                const offset = try r.u64v();
                const count = try r.u32v();
                const fid = try self.getFid(fid_id);

                // Fast EOF return when sequential scan already reached EOF.
                if (fid.dir != null and fid.dir_eof and offset == fid.dir_index and
                    fid.dir_pending == null)
                {
                    try w.u32v(0);
                    return try w.finish(Treaddir + 1, tag);
                }

                if (fid.dir == null) {
                    if (self.open_dirs >= MAX_OPEN_DIRS) self.evictOneCachedDir(fid);
                    const dir_handle = try self.borrowOrOpenFidDir(fid);
                    defer dir_handle.close();
                    // Verify the directory has not been unlinked (e.g. replaced with a symlink).
                    var st: HostStat = undefined;
                    if (c.fstat(dir_handle.fd, &st) != 0 or st.st_nlink == 0) {
                        return error.Stat;
                    }
                    const dir_fd = std.c.openat(dir_handle.fd, ".", dirNoFollowFlags());
                    if (dir_fd < 0) return error.Errno;
                    const dir = fdopendir(dir_fd) orelse {
                        _ = std.c.close(dir_fd);
                        return error.Errno;
                    };
                    fid.dir = dir;
                    fid.dir_index = 0;
                    fid.dir_eof = false;
                    fid.dir_pending = null;
                    self.open_dirs += 1;
                }
                const dir = fid.dir.?;

                // Rewind only on restart (offset == 0) or backward seek.
                if (offset == 0) {
                    if (fid.dir_index != 0 or fid.dir_eof or fid.dir_pending != null) {
                        rewinddir(dir);
                        fid.dir_index = 0;
                        fid.dir_eof = false;
                        fid.dir_pending = null;
                    }
                } else if (offset < fid.dir_index) {
                    rewinddir(dir);
                    fid.dir_index = 0;
                    fid.dir_eof = false;
                    fid.dir_pending = null;
                }

                if (w.limit < 15) return error.NoSpace;
                const max = @min(count, @as(u32, @intCast(w.limit - 11 - 4)));
                try w.u32v(0); // count patched below
                const data_start = w.off;

                // Drain buffered lookahead entry from previous chunk if aligned.
                var room_exhausted = false;
                if (fid.dir_pending) |pending| {
                    if (fid.dir_index < offset) {
                        fid.dir_index += 1;
                        fid.dir_pending = null;
                    } else {
                        const name = pending.name[0..pending.name_len];
                        const entry_len = 13 + 8 + 1 + 2 + name.len;
                        if (w.off - data_start + entry_len > max) {
                            room_exhausted = true;
                        } else {
                            fid.dir_index += 1;
                            fid.dir_pending = null;
                            try w.qid(.{
                                .type = if (pending.dtype == 4) 0x80 else if (pending.dtype == 10) 0x02 else 0x00,
                                .version = 0,
                                .path = pending.ino,
                            });
                            try w.u64v(fid.dir_index);
                            try w.u8v(pending.dtype);
                            try w.str(name);
                        }
                    }
                }

                if (!room_exhausted and !fid.dir_eof) {
                    while (std.c.readdir(dir)) |ent| {
                        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
                        if (fid.dir_index < offset) {
                            fid.dir_index += 1;
                            continue;
                        }
                        const entry_len = 13 + 8 + 1 + 2 + name.len;
                        if (w.off - data_start + entry_len > max) {
                            if (name.len <= 256) {
                                var cached = CachedDirent{
                                    .ino = ent.ino,
                                    .dtype = ent.type,
                                    .name_len = @intCast(name.len),
                                };
                                @memcpy(cached.name[0..name.len], name);
                                fid.dir_pending = cached;
                            } else {
                                // Pathologically long name: force rewind next call.
                                self.closeFidDir(fid);
                            }
                            room_exhausted = true;
                            break;
                        }
                        fid.dir_index += 1;
                        try w.qid(.{
                            .type = if (ent.type == 4) 0x80 else if (ent.type == 10) 0x02 else 0x00,
                            .version = 0,
                            .path = ent.ino,
                        });
                        try w.u64v(fid.dir_index); // offset of NEXT entry
                        try w.u8v(ent.type);
                        try w.str(name);
                    }
                    if (!room_exhausted and fid.dir != null) {
                        fid.dir_eof = true;
                    }
                }
                std.mem.writeInt(u32, w.buf[data_start - 4 ..][0..4], @intCast(w.off - data_start), .little);
                return try w.finish(Treaddir + 1, tag);
            },
            Tread => {
                const fid_id = try r.u32v();
                const offset = try r.u64v();
                const count = try r.u32v();
                const fid = try self.getFid(fid_id);
                const fd = fid.fd orelse return error.BadFid;

                if (w.limit < 15) return error.NoSpace;
                const max = @min(count, @as(u32, @intCast(w.limit - 11 - 4)));
                try w.u32v(0); // count patched below
                const data_start = w.off;
                const n = std.c.pread(fd, w.buf[w.off..].ptr, max, @intCast(offset));
                if (n < 0) return error.Errno;
                w.off += @intCast(n);
                std.mem.writeInt(u32, w.buf[data_start - 4 ..][0..4], @intCast(n), .little);
                return try w.finish(Tread + 1, tag);
            },
            Twrite => {
                const fid_id = try r.u32v();
                const offset = try r.u64v();
                const count = try r.u32v();
                const data = try r.bytes(count);
                const fid = try self.getFid(fid_id);
                const fd = fid.fd orelse return error.BadFid;

                const n = std.c.pwrite(fd, data.ptr, data.len, @intCast(offset));
                if (n < 0) return error.Errno;
                try w.u32v(@intCast(n));
                return try w.finish(Twrite + 1, tag);
            },
            Tmkdir => {
                const fid_id = try r.u32v();
                const name = try r.str();
                const mode = try r.u32v();
                if (!validName(name)) return error.Access;
                const fid = try self.getFid(fid_id);
                if (fid.is_symlink) return error.Access;
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const name_z = try nameZInto(name, &name_buf);
                const parent = try self.borrowOrOpenFidDir(fid);
                defer parent.close();

                if (c.mkdirat(parent.fd, name_z.ptr, @intCast(mode & 0o7777)) != 0) {
                    return error.Errno;
                }
                var st: HostStat = undefined;
                if (c.fstatat(parent.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
                    return error.Stat;
                }
                try w.qid(qidFromStat(st));
                return try w.finish(Tmkdir + 1, tag);
            },
            Tunlinkat => {
                const fid_id = try r.u32v();
                const name = try r.str();
                const flags = try r.u32v();
                if (!validName(name)) return error.Access;
                const fid = try self.getFid(fid_id);
                if (fid.is_symlink) return error.Access;
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const name_z = try nameZInto(name, &name_buf);
                const parent = try self.borrowOrOpenFidDir(fid);
                defer parent.close();

                // Linux AT_REMOVEDIR=0x200; translate to host AT_REMOVEDIR.
                const at_flags: c_int = if (flags & 0x200 != 0) c.AT_REMOVEDIR else 0;
                if (c.unlinkat(parent.fd, name_z.ptr, at_flags) != 0) return error.Errno;
                return try w.finish(Tunlinkat + 1, tag);
            },
            Tremove => {
                const fid_id = try r.u32v();
                const fid = try self.getFid(fid_id);
                if (fid.rel.len == 0) return error.Access;
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const target = try self.resolveFidParent(fid, &name_buf);
                defer target.dir.close();
                var st: HostStat = undefined;
                if (c.fstatat(target.dir.fd, target.name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
                    return error.Stat;
                }
                const at_flags: c_int = if (std.c.S.ISDIR(statMode(st))) c.AT_REMOVEDIR else 0;
                const rc = c.unlinkat(target.dir.fd, target.name_z.ptr, at_flags);
                if (self.fids.fetchRemove(fid_id)) |old| {
                    var v = old.value;
                    self.dropFid(&v);
                }
                if (rc != 0) return error.Errno;
                return try w.finish(Tremove + 1, tag);
            },
            Treadlink => {
                const fid_id = try r.u32v();
                const fid = try self.getFid(fid_id);
                if (fid.rel.len == 0) return error.Invalid;
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const target = try self.resolveFidParent(fid, &name_buf);
                defer target.dir.close();
                var link_buf: [1024]u8 = undefined;
                const n = c.readlinkat(target.dir.fd, target.name_z.ptr, &link_buf, link_buf.len);
                if (n < 0) return error.Errno;
                try w.str(link_buf[0..@intCast(n)]);
                return try w.finish(Treadlink + 1, tag);
            },
            Tstatfs => {
                _ = try r.u32v();
                try w.u32v(0x01021997); // V9FS_MAGIC
                try w.u32v(4096); // bsize
                try w.u64v(1 << 28); // blocks (fabricated ~1TB)
                try w.u64v(1 << 27); // bfree
                try w.u64v(1 << 27); // bavail
                try w.u64v(1 << 20); // files
                try w.u64v(1 << 19); // ffree
                try w.u64v(0); // fsid
                try w.u32v(255); // namelen
                return try w.finish(Tstatfs + 1, tag);
            },
            Tfsync => {
                const fid_id = try r.u32v();
                const fid = try self.getFid(fid_id);
                if (fid.fd) |fd| {
                    if (std.c.fsync(fd) != 0) return error.Errno;
                }
                return try w.finish(Tfsync + 1, tag);
            },
            Tclunk => {
                const fid_id = try r.u32v();
                if (self.fids.fetchRemove(fid_id)) |old| {
                    var v = old.value;
                    self.dropFid(&v);
                } else return error.BadFid;
                return try w.finish(Tclunk + 1, tag);
            },
            Tflush => {
                _ = try r.u16v(); // oldtag: we're synchronous, nothing in flight
                return try w.finish(Tflush + 1, tag);
            },
            else => return error.NotSupported,
        }
    }

    /// Translate Linux open(2) flags (the guest's) to Darwin's.
    fn linuxFlagsToDarwin(flags: u32) std.c.O {
        var o = std.c.O{};
        switch (flags & 0o3) {
            L_O_WRONLY => o.ACCMODE = .WRONLY,
            L_O_RDWR => o.ACCMODE = .RDWR,
            else => o.ACCMODE = .RDONLY,
        }
        if (flags & L_O_CREAT != 0) o.CREAT = true;
        if (flags & L_O_EXCL != 0) o.EXCL = true;
        if (flags & L_O_TRUNC != 0) o.TRUNC = true;
        if (flags & L_O_APPEND != 0) o.APPEND = true;
        if (flags & L_O_DIRECTORY != 0) o.DIRECTORY = true;
        o.NOFOLLOW = true; // never follow symlinks out of the export
        o.CLOEXEC = true;
        return o;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

/// Build a T-message: header + provided payload bytes.
fn tmsg(alloc: Allocator, msg_type: u8, tag: u16, payload: []const u8) ![]u8 {
    const buf = try alloc.alloc(u8, 7 + payload.len);
    std.mem.writeInt(u32, buf[0..4], @intCast(buf.len), .little);
    buf[4] = msg_type;
    std.mem.writeInt(u16, buf[5..7], tag, .little);
    @memcpy(buf[7..], payload);
    return buf;
}

const TestPayload = struct {
    buf: [512]u8 = undefined,
    off: usize = 0,

    fn u16v(self: *TestPayload, v: u16) *TestPayload {
        std.mem.writeInt(u16, self.buf[self.off..][0..2], v, .little);
        self.off += 2;
        return self;
    }
    fn u32v(self: *TestPayload, v: u32) *TestPayload {
        std.mem.writeInt(u32, self.buf[self.off..][0..4], v, .little);
        self.off += 4;
        return self;
    }
    fn u64v(self: *TestPayload, v: u64) *TestPayload {
        std.mem.writeInt(u64, self.buf[self.off..][0..8], v, .little);
        self.off += 8;
        return self;
    }
    fn str(self: *TestPayload, s: []const u8) *TestPayload {
        _ = self.u16v(@intCast(s.len));
        @memcpy(self.buf[self.off..][0..s.len], s);
        self.off += s.len;
        return self;
    }
    fn bytes(self: *TestPayload, s: []const u8) *TestPayload {
        @memcpy(self.buf[self.off..][0..s.len], s);
        self.off += s.len;
        return self;
    }
    fn slice(self: *TestPayload) []const u8 {
        return self.buf[0..self.off];
    }
};

fn expectRType(resp: []const u8, expected: u8) !void {
    try testing.expect(resp.len >= 7);
    if (resp[4] == Tlerror + 1) {
        const ecode = std.mem.readInt(u32, resp[7..11], .little);
        std.debug.print("unexpected Rlerror ecode={}\n", .{ecode});
    }
    try testing.expectEqual(expected, resp[4]);
}

test "p9: full session — attach/walk/open/read/readdir/create/write/mkdir/unlink" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-root";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    {
        const f = try std.Io.Dir.cwd().createFile(io, root ++ "/hello.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "host says hi", 0);
    }
    try std.Io.Dir.cwd().symLink(io, "hello.txt", root ++ "/hello.link", .{});

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [65536]u8 = undefined;

    // TVERSION
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tversion, 0xFFFF, p.u32v(65536).str("9P2000.L").slice());
        defer testing.allocator.free(req);
        const n = srv.handle(req, &resp);
        try expectRType(resp[0..n], Tversion + 1);
        try testing.expect(std.mem.indexOf(u8, resp[0..n], "9P2000.L") != null);
    }
    // TATTACH fid 1
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tattach, 1, p.u32v(1).u32v(0xFFFF_FFFF).str("user").str("").u32v(1000).slice());
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Tattach + 1);
        try testing.expectEqual(@as(u8, 0x80), resp[7]); // root qid is a dir
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    }
    // TWALK fid1 -> fid2 "hello.txt"
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Twalk, 2, p.u32v(1).u32v(2).u16v(1).str("hello.txt").slice());
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Twalk + 1);
        try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, resp[7..9], .little));
        try testing.expectEqual(@as(usize, 1), counted.allocations);
        try testing.expectEqual(@as(usize, 9), counted.allocated_bytes);
    }
    // TLOPEN fid2 rdonly + TREAD
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tlopen, 3, p.u32v(2).u32v(0).slice());
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Tlopen + 1);
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);

        var p2 = TestPayload{};
        const req2 = try tmsg(testing.allocator, Tread, 4, p2.u32v(2).u64v(0).u32v(100).slice());
        defer testing.allocator.free(req2);
        const n2 = srv.handle(req2, &resp);
        try expectRType(resp[0..n2], Tread + 1);
        const count = std.mem.readInt(u32, resp[7..11], .little);
        try testing.expectEqualStrings("host says hi", resp[11 .. 11 + count]);
    }
    // TREADDIR on the root (fid 1 needs open first)
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tlopen, 5, p.u32v(1).u32v(0o200000).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);

        var p2 = TestPayload{};
        const req2 = try tmsg(testing.allocator, Treaddir, 6, p2.u32v(1).u64v(0).u32v(8192).slice());
        defer testing.allocator.free(req2);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n2 = srv.handle(req2, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n2], Treaddir + 1);
        try testing.expect(std.mem.indexOf(u8, resp[0..n2], "hello.txt") != null);
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    }
    // TWALK fid1 -> fid3 (clone root), TLCREATE guest.txt, TWRITE
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Twalk, 7, p.u32v(1).u32v(3).u16v(0).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);

        var p2 = TestPayload{};
        const req2 = try tmsg(testing.allocator, Tlcreate, 8, p2.u32v(3).str("guest.txt").u32v(0o101101).u32v(0o644).u32v(100).slice());
        defer testing.allocator.free(req2);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n2 = srv.handle(req2, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n2], Tlcreate + 1);
        try testing.expectEqual(@as(usize, 1), counted.allocations);
        try testing.expectEqual(@as(usize, 9), counted.allocated_bytes);

        var p3 = TestPayload{};
        const req3 = try tmsg(testing.allocator, Twrite, 9, p3.u32v(3).u64v(0).u32v(9).bytes("from vm!!").slice());
        defer testing.allocator.free(req3);
        const n3 = srv.handle(req3, &resp);
        try expectRType(resp[0..n3], Twrite + 1);
        try testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, resp[7..11], .little));

        // The write really landed on the host.
        const f = try std.Io.Dir.cwd().openFile(io, root ++ "/guest.txt", .{});
        defer f.close(io);
        var got: [16]u8 = undefined;
        const got_n = try f.readPositionalAll(io, &got, 0);
        try testing.expectEqualStrings("from vm!!", got[0..got_n]);
    }
    // TMKDIR + TUNLINKAT(REMOVEDIR)
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tmkdir, 10, p.u32v(1).str("subdir").u32v(0o755).u32v(100).slice());
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Tmkdir + 1);
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);

        var p2 = TestPayload{};
        const req2 = try tmsg(testing.allocator, Tunlinkat, 11, p2.u32v(1).str("subdir").u32v(0x200).slice());
        defer testing.allocator.free(req2);
        var counted2 = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted2.allocator();
        const n2 = srv.handle(req2, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n2], Tunlinkat + 1);
        try testing.expectEqual(@as(usize, 0), counted2.allocations);
        try testing.expectEqual(@as(usize, 0), counted2.allocated_bytes);
    }
    // TGETATTR on fid 2
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tgetattr, 12, p.u32v(2).u64v(0x7ff).slice());
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Tgetattr + 1);
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
        const size = std.mem.readInt(u64, resp[7 + 8 + 13 + 4 + 4 + 4 + 8 + 8 ..][0..8], .little);
        try testing.expectEqual(@as(u64, 12), size); // "host says hi"
    }
    // TSETATTR mode on fid 2
    {
        var p = TestPayload{};
        const payload = p.u32v(2).u32v(0x1).u32v(0o644).u32v(0).u32v(0).u64v(0).slice();
        const req = try tmsg(testing.allocator, Tsetattr, 13, payload);
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Tsetattr + 1);
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    }
    // TWALK to fid 4 "hello.link" + TREADLINK
    {
        var p = TestPayload{};
        const walk_payload = p.u32v(1).u32v(4).u16v(1).str("hello.link").slice();
        const walk = try tmsg(testing.allocator, Twalk, 14, walk_payload);
        defer testing.allocator.free(walk);
        const walk_n = srv.handle(walk, &resp);
        try expectRType(resp[0..walk_n], Twalk + 1);

        var p2 = TestPayload{};
        const req = try tmsg(testing.allocator, Treadlink, 15, p2.u32v(4).slice());
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Treadlink + 1);
        try testing.expectEqualStrings("hello.txt", resp[9..n]);
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
    }
    // TREMOVE fid 3 and its guest-created file
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tremove, 16, p.u32v(3).slice());
        defer testing.allocator.free(req);
        var counted = testing.FailingAllocator.init(testing.allocator, .{});
        srv.alloc = counted.allocator();
        const n = srv.handle(req, &resp);
        srv.alloc = testing.allocator;
        try expectRType(resp[0..n], Tremove + 1);
        try testing.expectEqual(@as(usize, 0), counted.allocations);
        try testing.expectEqual(@as(usize, 0), counted.allocated_bytes);
        try testing.expect(!srv.fids.contains(3));
        try testing.expectError(
            error.FileNotFound,
            std.Io.Dir.cwd().openFile(io, root ++ "/guest.txt", .{}),
        );
    }
    // TCLUNK everything
    {
        for ([_]u32{ 1, 2, 4 }) |fid| {
            var p = TestPayload{};
            const req = try tmsg(testing.allocator, Tclunk, 17, p.u32v(fid).slice());
            defer testing.allocator.free(req);
            const n = srv.handle(req, &resp);
            try expectRType(resp[0..n], Tclunk + 1);
        }
    }
}

test "p9: restore reopens saved fid" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-restore";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    {
        const file = try std.Io.Dir.cwd().createFile(io, root ++ "/saved.txt", .{});
        file.close(io);
    }

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    srv.alloc = counted.allocator();
    try srv.restoreFid(testing.allocator, 7, "saved.txt", 0);
    srv.alloc = testing.allocator;

    const restored = srv.fids.get(7).?;
    try testing.expect(restored.fd != null);
    try testing.expectEqual(@as(usize, 1), counted.allocations);
    try testing.expectEqual(@as(usize, 9), counted.allocated_bytes);
}

test "p9: path escapes and unknown ops are rejected" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-sec";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [65536]u8 = undefined;

    var p0 = TestPayload{};
    const attach = try tmsg(testing.allocator, Tattach, 1, p0.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice());
    defer testing.allocator.free(attach);
    _ = srv.handle(attach, &resp);

    // Walk ".." is refused.
    var p = TestPayload{};
    const req = try tmsg(testing.allocator, Twalk, 2, p.u32v(1).u32v(2).u16v(1).str("..").slice());
    defer testing.allocator.free(req);
    const n = srv.handle(req, &resp);
    try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    _ = n;

    // Unknown/unsupported op -> EOPNOTSUPP.
    var p2 = TestPayload{};
    const req2 = try tmsg(testing.allocator, 52, 3, p2.u32v(1).slice()); // Tlock
    defer testing.allocator.free(req2);
    const n2 = srv.handle(req2, &resp);
    try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    const ecode = std.mem.readInt(u32, resp[7..11], .little);
    try testing.expectEqual(L_EOPNOTSUPP, ecode);
    _ = n2;

    // Bad fid -> EBADF.
    var p3 = TestPayload{};
    const req3 = try tmsg(testing.allocator, Tclunk, 4, p3.u32v(99).slice());
    defer testing.allocator.free(req3);
    _ = srv.handle(req3, &resp);
    try testing.expectEqual(L_EBADF, std.mem.readInt(u32, resp[7..11], .little));
}

test "p9: request parsing is bounded by the declared message size" {
    var root = [_]u8{'.'};
    var server = P9Server.initEmbedded(testing.allocator, &root);
    defer server.deinitEmbedded();
    var response: [65536]u8 = undefined;

    var payload = TestPayload{};
    const request = try tmsg(testing.allocator, Tflush, 42, payload.u16v(1).slice());
    defer testing.allocator.free(request);
    std.mem.writeInt(u32, request[0..4], 7, .little);

    const response_len = server.handle(request, &response);
    try testing.expectEqual(@as(usize, 11), response_len);
    try testing.expectEqual(@as(u8, Tlerror + 1), response[4]);
    try testing.expectEqual(@as(u16, 42), std.mem.readInt(u16, response[5..7], .little));
    try testing.expectEqual(L_EINVAL, std.mem.readInt(u32, response[7..11], .little));

    std.mem.writeInt(u32, request[0..4], @intCast(request.len + 1), .little);
    _ = server.handle(request, &response);
    try testing.expectEqual(L_EINVAL, std.mem.readInt(u32, response[7..11], .little));
}

test "p9: read-only share rejects mutating requests but allows reads" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-ro-test-root";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    {
        const f = try std.Io.Dir.cwd().createFile(io, root ++ "/data.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "host content", 0);
    }

    var srv = try P9Server.init(testing.allocator, root);
    srv.read_only = true;
    defer srv.deinit();
    var resp: [65536]u8 = undefined;

    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tversion, 0xFFFF, p.u32v(65536).str("9P2000.L").slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tattach, 1, p.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice());
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tattach + 1);
    }

    const expectEacces = struct {
        fn check(server: *P9Server, buf: []u8, req: []const u8) !void {
            _ = server.handle(req, buf);
            try testing.expectEqual(@as(u8, Tlerror + 1), buf[4]);
            try testing.expectEqual(L_EACCES, std.mem.readInt(u32, buf[7..11], .little));
        }
    }.check;

    // Every mutating request is refused with EACCES.
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tlcreate, 3, p.u32v(1).str("new.txt").u32v(0o101101).u32v(0o644).u32v(0).slice());
        defer testing.allocator.free(req);
        try expectEacces(&srv, &resp, req);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tmkdir, 4, p.u32v(1).str("dir").u32v(0o755).u32v(0).slice());
        defer testing.allocator.free(req);
        try expectEacces(&srv, &resp, req);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tremove, 5, p.u32v(1).slice());
        defer testing.allocator.free(req);
        try expectEacces(&srv, &resp, req);
    }
    // Opening the existing file for writing is refused at open, but a
    // read-only open still works.
    {
        var p = TestPayload{};
        const walk = try tmsg(testing.allocator, Twalk, 6, p.u32v(1).u32v(7).u16v(1).str("data.txt").slice());
        defer testing.allocator.free(walk);
        try expectRType(resp[0..srv.handle(walk, &resp)], Twalk + 1);

        var pw = TestPayload{};
        const open_w = try tmsg(testing.allocator, Tlopen, 7, pw.u32v(7).u32v(L_O_WRONLY).slice());
        defer testing.allocator.free(open_w);
        try expectEacces(&srv, &resp, open_w);

        var pr = TestPayload{};
        const open_r = try tmsg(testing.allocator, Tlopen, 8, pr.u32v(7).u32v(0).slice());
        defer testing.allocator.free(open_r);
        try expectRType(resp[0..srv.handle(open_r, &resp)], Tlopen + 1);
    }

    // The host file is untouched and no stray files were created.
    const f = try std.Io.Dir.cwd().openFile(io, root ++ "/data.txt", .{});
    defer f.close(io);
    var got: [32]u8 = undefined;
    const got_n = try f.readPositionalAll(io, &got, 0);
    try testing.expectEqualStrings("host content", got[0..got_n]);
    try testing.expect(std.Io.Dir.cwd().access(io, root ++ "/new.txt", .{}) == error.FileNotFound);
}

test "p9: isolated share refuses restored fids and all requests" {
    var server = try P9Server.init(testing.allocator, ".zig-cache/p9-isolated-missing-root");
    defer server.deinit();
    server.access_enabled = false;
    // A disabled share must not reopen even a snapshot's write-intent handle.
    try server.restoreFid(testing.allocator, 7, "unopened.txt", L_O_WRONLY | L_O_TRUNC);
    try testing.expectEqual(@as(usize, 0), server.fids.count());
    var response: [65536]u8 = undefined;
    for ([_]u8{ Tversion, Tattach, Tread, Twrite, Tlopen, Tlcreate }) |kind| {
        const request = try tmsg(testing.allocator, kind, 42, &.{});
        defer testing.allocator.free(request);
        const len = server.handle(request, &response);
        try testing.expectEqual(@as(usize, 11), len);
        try testing.expectEqual(@as(u16, 42), std.mem.readInt(u16, response[5..7], .little));
        try testing.expectEqual(L_EACCES, std.mem.readInt(u32, response[7..11], .little));
    }
}

test "p9: cached DIR* readdir streams all entries across small chunks, rewinds, and caps open_dirs" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-readdir-cache";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const num_files: usize = 60;
    var name_buf: [64]u8 = undefined;
    for (0..num_files) |i| {
        const path = try std.fmt.bufPrint(&name_buf, "{s}/entry_{d:0>3}.txt", .{ root, i });
        const f = try std.Io.Dir.cwd().createFile(io, path, .{});
        f.close(io);
    }

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [65536]u8 = undefined;

    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tattach, 1, p.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice());
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tattach + 1);
    }

    // Stream with tiny 128-byte chunks to exercise dir_pending lookahead + EOF fast path.
    for (0..2) |_| {
        var offset: u64 = 0;
        var seen: usize = 0;
        while (true) {
            var p = TestPayload{};
            const req = try tmsg(testing.allocator, Treaddir, 2, p.u32v(1).u64v(offset).u32v(128).slice());
            defer testing.allocator.free(req);
            const n = srv.handle(req, &resp);
            try expectRType(resp[0..n], Treaddir + 1);
            const count = std.mem.readInt(u32, resp[7..11], .little);
            if (count == 0) break;
            var pos: usize = 11;
            const end = 11 + count;
            while (pos + 24 <= end) {
                offset = std.mem.readInt(u64, resp[pos + 13 ..][0..8], .little);
                const nlen = std.mem.readInt(u16, resp[pos + 22 ..][0..2], .little);
                pos += 24 + nlen;
                seen += 1;
            }
        }
        try testing.expectEqual(num_files + 2, seen); // files + "." + ".."
        try testing.expectEqual(@as(usize, 1), srv.open_dirs);
        try testing.expect(srv.fids.get(1).?.dir_eof);
    }

    // Open MAX_OPEN_DIRS + 4 distinct directory fids and verify open_dirs stays bounded.
    for (0..MAX_OPEN_DIRS + 4) |i| {
        const fid_id: u32 = @intCast(100 + i);
        var p = TestPayload{};
        const walk = try tmsg(testing.allocator, Twalk, 3, p.u32v(1).u32v(fid_id).u16v(0).slice());
        defer testing.allocator.free(walk);
        try expectRType(resp[0..srv.handle(walk, &resp)], Twalk + 1);

        var p2 = TestPayload{};
        const rd = try tmsg(testing.allocator, Treaddir, 4, p2.u32v(fid_id).u64v(0).u32v(128).slice());
        defer testing.allocator.free(rd);
        try expectRType(resp[0..srv.handle(rd, &resp)], Treaddir + 1);
        try testing.expect(srv.open_dirs <= MAX_OPEN_DIRS);
    }
}

test "p9: handleReadVectored and handleWriteVectored transfer directly across iovecs" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-vectored";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [4096]u8 = undefined;

    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tattach, 1, p.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice());
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tattach + 1);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tlcreate, 2, p.u32v(1).str("vec.bin").u32v(L_O_RDWR | L_O_CREAT).u32v(0o644).u32v(0).slice());
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tlcreate + 1);
    }

    // Vectored Twrite from two disjoint slices.
    const part_a = "hello ";
    const part_b = "zero-copy 9p!";
    const total_payload = part_a.len + part_b.len;
    var whdr: [23]u8 = undefined;
    std.mem.writeInt(u32, whdr[0..4], @intCast(23 + total_payload), .little);
    whdr[4] = Twrite;
    std.mem.writeInt(u16, whdr[5..7], 10, .little);
    std.mem.writeInt(u32, whdr[7..11], 1, .little);
    std.mem.writeInt(u64, whdr[11..19], 0, .little);
    std.mem.writeInt(u32, whdr[19..23], @intCast(total_payload), .little);
    var w_iovs = [_]std.posix.iovec_const{
        .{ .base = part_a.ptr, .len = part_a.len },
        .{ .base = part_b.ptr, .len = part_b.len },
    };
    var resp_hdr: [11]u8 = undefined;
    const w_len = srv.handleWriteVectored(
        &whdr,
        &w_iovs,
        total_payload,
        23 + total_payload,
        &resp_hdr,
    );
    try testing.expectEqual(@as(usize, 11), w_len);
    try testing.expectEqual(@as(u8, Twrite + 1), resp_hdr[4]);
    try testing.expectEqual(@as(u32, @intCast(total_payload)), std.mem.readInt(u32, resp_hdr[7..11], .little));

    // Vectored Tread into two disjoint slices.
    var out_a: [6]u8 = @splat(0);
    var out_b: [32]u8 = @splat(0);
    var r_iovs = [_]std.posix.iovec{
        .{ .base = &out_a, .len = out_a.len },
        .{ .base = &out_b, .len = out_b.len },
    };
    var rhdr: [23]u8 = undefined;
    std.mem.writeInt(u32, rhdr[0..4], 23, .little);
    rhdr[4] = Tread;
    std.mem.writeInt(u16, rhdr[5..7], 11, .little);
    std.mem.writeInt(u32, rhdr[7..11], 1, .little);
    std.mem.writeInt(u64, rhdr[11..19], 0, .little);
    std.mem.writeInt(u32, rhdr[19..23], 64, .little);
    const r_len = srv.handleReadVectored(&rhdr, &resp_hdr, &r_iovs);
    try testing.expectEqual(@as(usize, 11 + total_payload), r_len);
    try testing.expectEqual(@as(u8, Tread + 1), resp_hdr[4]);
    try testing.expectEqualStrings(part_a, &out_a);
    try testing.expectEqualStrings(part_b, out_b[0..part_b.len]);
}

test "p9: 2-step symlink traversal and child ops on symlink fid are blocked" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-sym-sandbox";
    const outside = ".zig-cache/p9-test-sym-outside";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    std.Io.Dir.cwd().deleteTree(io, outside) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    try std.Io.Dir.cwd().createDir(io, outside, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, outside) catch {};
    {
        const f = try std.Io.Dir.cwd().createFile(io, outside ++ "/secret.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "host-secret", 0);
    }
    try std.Io.Dir.cwd().symLink(io, "../p9-test-sym-outside", root ++ "/escape_dir", .{});

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [4096]u8 = undefined;

    // Attach root as fid 1.
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tattach, 1, p.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice());
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tattach + 1);
    }
    // Step 1: Twalk(root -> fid 2, ["escape_dir"]) succeeds so Treadlink can inspect it.
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Twalk, 2, p.u32v(1).u32v(2).u16v(1).str("escape_dir").slice());
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Twalk + 1);
    }
    // Step 2: Twalk(fid 2 -> fid 3, ["secret.txt"]) MUST be rejected with L_EACCES.
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Twalk, 3, p.u32v(2).u32v(3).u16v(1).str("secret.txt").slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expectEqual(L_EACCES, std.mem.readInt(u32, resp[7..11], .little));
        try testing.expect(!srv.fids.contains(3));
    }
    // Child mutating ops on symlink fid 2 must also be rejected with L_EACCES.
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tlcreate, 4, p.u32v(2).str("evil.txt").u32v(L_O_RDWR | L_O_CREAT).u32v(0o644).u32v(0).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expectEqual(L_EACCES, std.mem.readInt(u32, resp[7..11], .little));
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tmkdir, 5, p.u32v(2).str("evil_dir").u32v(0o755).u32v(0).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expectEqual(L_EACCES, std.mem.readInt(u32, resp[7..11], .little));
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tunlinkat, 6, p.u32v(2).str("secret.txt").u32v(0).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expectEqual(L_EACCES, std.mem.readInt(u32, resp[7..11], .little));
    }
    // Tiny response buffer (< 15 bytes) on Treaddir/Tread returns Rlerror without underflow.
    {
        var p = TestPayload{};
        const open_req = try tmsg(testing.allocator, Tlopen, 7, p.u32v(1).u32v(0).slice());
        defer testing.allocator.free(open_req);
        try expectRType(resp[0..srv.handle(open_req, &resp)], Tlopen + 1);

        var pr = TestPayload{};
        const rd_req = try tmsg(testing.allocator, Treaddir, 8, pr.u32v(1).u64v(0).u32v(64).slice());
        defer testing.allocator.free(rd_req);
        var tiny: [12]u8 = undefined;
        const n = srv.handle(rd_req, &tiny);
        try testing.expectEqual(@as(usize, 11), n);
        try testing.expectEqual(@as(u8, Tlerror + 1), tiny[4]);
    }
}

test "p9: Tsetattr(SETATTR_SIZE) rejects symlinks and never truncates outside root" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-setattr-sym-root";
    const outside = ".zig-cache/p9-test-setattr-sym-outside";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    std.Io.Dir.cwd().deleteTree(io, outside) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    try std.Io.Dir.cwd().createDir(io, outside, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, outside) catch {};

    const victim_content = "untouched-host-victim";
    {
        const f = try std.Io.Dir.cwd().createFile(io, outside ++ "/victim.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, victim_content, 0);
    }
    {
        const f = try std.Io.Dir.cwd().createFile(io, root ++ "/regular.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "hello world", 0);
    }
    {
        const f = try std.Io.Dir.cwd().createFile(io, root ++ "/toctou.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "original", 0);
    }
    try std.Io.Dir.cwd().symLink(
        io,
        "../p9-test-setattr-sym-outside/victim.txt",
        root ++ "/escape_file",
        .{},
    );

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [4096]u8 = undefined;

    // Attach root as fid 1.
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tattach,
            1,
            p.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tattach + 1);
    }

    // Walk to symlink escape_file -> fid 2.
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Twalk,
            2,
            p.u32v(1).u32v(2).u16v(1).str("escape_file").slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Twalk + 1);
    }

    // Tsetattr(SETATTR_SIZE, size=0) on symlink fid MUST return Rlerror(L_EACCES).
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tsetattr,
            3,
            p.u32v(2).u32v(0x8).u32v(0).u32v(0).u32v(0).u64v(0).slice(),
        );
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expectEqual(L_EACCES, std.mem.readInt(u32, resp[7..11], .little));
    }

    // TOCTOU: walk regular file -> fid 4, replace it on host with symlink, then Tsetattr.
    {
        var p = TestPayload{};
        const walk = try tmsg(
            testing.allocator,
            Twalk,
            4,
            p.u32v(1).u32v(4).u16v(1).str("toctou.txt").slice(),
        );
        defer testing.allocator.free(walk);
        try expectRType(resp[0..srv.handle(walk, &resp)], Twalk + 1);

        try std.Io.Dir.cwd().deleteFile(io, root ++ "/toctou.txt");
        try std.Io.Dir.cwd().symLink(
            io,
            "../p9-test-setattr-sym-outside/victim.txt",
            root ++ "/toctou.txt",
            .{},
        );

        var ps = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tsetattr,
            5,
            ps.u32v(4).u32v(0x8).u32v(0).u32v(0).u32v(0).u64v(0).slice(),
        );
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }

    // Victim file outside export root MUST remain completely untouched.
    {
        const f = try std.Io.Dir.cwd().openFile(io, outside ++ "/victim.txt", .{});
        defer f.close(io);
        var buf: [64]u8 = undefined;
        const n = try f.readPositionalAll(io, &buf, 0);
        try testing.expectEqualStrings(victim_content, buf[0..n]);
    }

    // Control: regular unopened file inside root truncates cleanly via openat+ftruncate.
    {
        var p = TestPayload{};
        const walk = try tmsg(
            testing.allocator,
            Twalk,
            6,
            p.u32v(1).u32v(3).u16v(1).str("regular.txt").slice(),
        );
        defer testing.allocator.free(walk);
        try expectRType(resp[0..srv.handle(walk, &resp)], Twalk + 1);

        var ps = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tsetattr,
            7,
            ps.u32v(3).u32v(0x8).u32v(0).u32v(0).u32v(0).u64v(5).slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tsetattr + 1);

        const f = try std.Io.Dir.cwd().openFile(io, root ++ "/regular.txt", .{});
        defer f.close(io);
        var buf: [32]u8 = undefined;
        const n = try f.readPositionalAll(io, &buf, 0);
        try testing.expectEqualStrings("hello", buf[0..n]);
    }
}

test "p9: intermediate-directory symlink escape is blocked in restoreFid and live TOCTOU ops" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-inter-sym-root";
    const outside = ".zig-cache/p9-test-inter-sym-outside";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    std.Io.Dir.cwd().deleteTree(io, outside) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    try std.Io.Dir.cwd().createDir(io, outside, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, outside) catch {};

    const secret = "outside-host-secret";
    {
        const f = try std.Io.Dir.cwd().createFile(io, outside ++ "/victim.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, secret, 0);
    }

    // 1. restoreFid must NOT open through an intermediate directory symlink.
    try std.Io.Dir.cwd().symLink(io, "../p9-test-inter-sym-outside", root ++ "/sub", .{});
    {
        var srv = try P9Server.init(testing.allocator, root);
        defer srv.deinit();
        try srv.restoreFid(testing.allocator, 20, "sub/victim.txt", 0);
        try testing.expect(srv.fids.get(20).?.fd == null);

        var resp: [4096]u8 = undefined;
        var p = TestPayload{};
        const open_req = try tmsg(testing.allocator, Tlopen, 1, p.u32v(20).u32v(0).slice());
        defer testing.allocator.free(open_req);
        _ = srv.handle(open_req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }

    // 2. Live TOCTOU: walk real root/sub/victim.txt, then replace root/sub with symlink -> outside.
    try std.Io.Dir.cwd().deleteFile(io, root ++ "/sub");
    try std.Io.Dir.cwd().createDir(io, root ++ "/sub", .default_dir);
    {
        const f = try std.Io.Dir.cwd().createFile(io, root ++ "/sub/victim.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "inside-file", 0);
    }

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [4096]u8 = undefined;

    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tattach,
            1,
            p.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tattach + 1);
    }
    // fid 2 -> "sub", fid 3 -> "sub/victim.txt".
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Twalk,
            2,
            p.u32v(1).u32v(2).u16v(1).str("sub").slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Twalk + 1);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Twalk,
            3,
            p.u32v(1).u32v(3).u16v(2).str("sub").str("victim.txt").slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Twalk + 1);
    }

    // Swap real directory root/sub for a symlink pointing outside export root.
    try std.Io.Dir.cwd().deleteTree(io, root ++ "/sub");
    try std.Io.Dir.cwd().symLink(io, "../p9-test-inter-sym-outside", root ++ "/sub", .{});

    // Tsetattr(SETATTR_SIZE=0) on fid 3 must fail and leave outside/victim.txt untouched.
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tsetattr,
            4,
            p.u32v(3).u32v(0x8).u32v(0).u32v(0).u32v(0).u64v(0).slice(),
        );
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }
    // Tlopen, Tgetattr, Tremove on fid 3 must all fail.
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tlopen, 5, p.u32v(3).u32v(0).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tgetattr, 6, p.u32v(3).u64v(0x7ff).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Tremove, 7, p.u32v(3).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }
    // Twalk, Tlcreate, Tmkdir, Tunlinkat, Treaddir via swapped dir fid 2 must all fail.
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Twalk,
            8,
            p.u32v(2).u32v(4).u16v(1).str("victim.txt").slice(),
        );
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expect(!srv.fids.contains(4));
    }
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tlcreate,
            9,
            p.u32v(2).str("evil.txt").u32v(L_O_RDWR | L_O_CREAT).u32v(0o644).u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tmkdir,
            10,
            p.u32v(2).str("evildir").u32v(0o755).u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tunlinkat,
            11,
            p.u32v(2).str("victim.txt").u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }
    {
        var p = TestPayload{};
        const req = try tmsg(testing.allocator, Treaddir, 12, p.u32v(2).u64v(0).u32v(4096).slice());
        defer testing.allocator.free(req);
        _ = srv.handle(req, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
    }

    // Verify outside/victim.txt is completely untouched and no evil files/dirs were created.
    {
        const f = try std.Io.Dir.cwd().openFile(io, outside ++ "/victim.txt", .{});
        defer f.close(io);
        var buf: [64]u8 = undefined;
        const n = try f.readPositionalAll(io, &buf, 0);
        try testing.expectEqualStrings(secret, buf[0..n]);
    }
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, outside ++ "/evil.txt", .{}),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, outside ++ "/evildir", .{}),
    );
}

test "p9: symlink, mknod, link, rename, renameat and cached dirfd semantics" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/p9-test-posix-ops";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root ++ "/dir_a", .default_dir);
    try std.Io.Dir.cwd().createDir(io, root ++ "/dir_b", .default_dir);
    {
        const f = try std.Io.Dir.cwd().createFile(io, root ++ "/dir_a/orig.txt", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "posix-data", 0);
    }

    var srv = try P9Server.init(testing.allocator, root);
    defer srv.deinit();
    var resp: [8192]u8 = undefined;

    // Tattach fid 1 (root)
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tattach,
            1,
            p.u32v(1).u32v(0xFFFF_FFFF).str("u").str("").u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tattach + 1);
        try testing.expect(srv.fids.get(1).?.dir_fd != null);
    }
    // Twalk fid 2 -> dir_a, fid 3 -> dir_b, fid 4 -> dir_a/orig.txt
    {
        var p = TestPayload{};
        const r2 = try tmsg(testing.allocator, Twalk, 2, p.u32v(1).u32v(2).u16v(1).str("dir_a").slice());
        defer testing.allocator.free(r2);
        try expectRType(resp[0..srv.handle(r2, &resp)], Twalk + 1);

        var p3 = TestPayload{};
        const r3 = try tmsg(testing.allocator, Twalk, 3, p3.u32v(1).u32v(3).u16v(1).str("dir_b").slice());
        defer testing.allocator.free(r3);
        try expectRType(resp[0..srv.handle(r3, &resp)], Twalk + 1);

        var p4 = TestPayload{};
        const r4 = try tmsg(testing.allocator, Twalk, 4, p4.u32v(1).u32v(4).u16v(2).str("dir_a").str("orig.txt").slice());
        defer testing.allocator.free(r4);
        try expectRType(resp[0..srv.handle(r4, &resp)], Twalk + 1);
        // Deep walk caches parent dirfd directly on fid 4.
        try testing.expect(srv.fids.get(4).?.parent_fd != null);
    }
    // Tsymlink in dir_a: link.txt -> orig.txt
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tsymlink,
            5,
            p.u32v(2).str("link.txt").str("orig.txt").u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tsymlink + 1);
        try testing.expectEqual(@as(u8, 0x02), resp[7]); // Qid symlink type
    }
    // Tmknod FIFO in dir_a + reject char device node
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tmknod,
            6,
            p.u32v(2).str("pipe0").u32v(0o010644).u32v(0).u32v(0).u32v(0).slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tmknod + 1);

        var p_chr = TestPayload{};
        const req_chr = try tmsg(
            testing.allocator,
            Tmknod,
            7,
            p_chr.u32v(2).str("baddev").u32v(0o020600).u32v(1).u32v(3).u32v(0).slice(),
        );
        defer testing.allocator.free(req_chr);
        _ = srv.handle(req_chr, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expectEqual(L_EOPNOTSUPP, std.mem.readInt(u32, resp[7..11], .little));
    }
    // Tlink: hard-link fid 4 (dir_a/orig.txt) into dir_b as hard.txt
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Tlink,
            8,
            p.u32v(3).u32v(4).str("hard.txt").slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Tlink + 1);

        const f = try std.Io.Dir.cwd().openFile(io, root ++ "/dir_b/hard.txt", .{});
        defer f.close(io);
        var buf: [32]u8 = undefined;
        const n = try f.readPositionalAll(io, &buf, 0);
        try testing.expectEqualStrings("posix-data", buf[0..n]);
    }
    // Trename: move fid 4 (dir_a/orig.txt) into dir_b as moved.txt and verify Tgetattr still works
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Trename,
            9,
            p.u32v(4).u32v(3).str("moved.txt").slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Trename + 1);
        try testing.expectEqualStrings("dir_b/moved.txt", srv.fids.get(4).?.rel);

        var pg = TestPayload{};
        const rg = try tmsg(testing.allocator, Tgetattr, 10, pg.u32v(4).u64v(0x7ff).slice());
        defer testing.allocator.free(rg);
        try expectRType(resp[0..srv.handle(rg, &resp)], Tgetattr + 1);
    }
    // Trenameat: move dir_b/moved.txt back to dir_a/restored.txt
    {
        var p = TestPayload{};
        const req = try tmsg(
            testing.allocator,
            Trenameat,
            11,
            p.u32v(3).str("moved.txt").u32v(2).str("restored.txt").slice(),
        );
        defer testing.allocator.free(req);
        try expectRType(resp[0..srv.handle(req, &resp)], Trenameat + 1);
        try std.Io.Dir.cwd().access(io, root ++ "/dir_a/restored.txt", .{});
    }
    // Path escape and read-only enforcement on new ops.
    {
        var p = TestPayload{};
        const bad = try tmsg(
            testing.allocator,
            Trenameat,
            12,
            p.u32v(2).str("restored.txt").u32v(3).str("../escape").slice(),
        );
        defer testing.allocator.free(bad);
        _ = srv.handle(bad, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);

        srv.read_only = true;
        var p_ro = TestPayload{};
        const ro_sym = try tmsg(
            testing.allocator,
            Tsymlink,
            13,
            p_ro.u32v(2).str("ro_sym").str("restored.txt").u32v(0).slice(),
        );
        defer testing.allocator.free(ro_sym);
        _ = srv.handle(ro_sym, &resp);
        try testing.expectEqual(@as(u8, Tlerror + 1), resp[4]);
        try testing.expectEqual(L_EACCES, std.mem.readInt(u32, resp[7..11], .little));
    }
}

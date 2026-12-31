//! FUSE 7.x filesystem server for virtio-fs shared folders.
//!
//! Confined to a single exported host directory anchored on `root_fd`. Every
//! path operation uses `*at()` syscalls with `O_NOFOLLOW` / `AT_SYMLINK_NOFOLLOW`
//! and rejects `""`, `"."`, `".."`, `'/'`, and embedded NUL bytes so the guest
//! cannot escape the exported directory.
//!
//! Supports zero-copy vectored `FUSE_READ` / `FUSE_WRITE` directly against guest
//! memory iovecs (`preadv` / `pwritev`), directory-fd-backed inodes for O(1)
//! child lookups without re-traversing from the root, and Linux-to-host flag
//! and errno translation.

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

const HostStat = c.struct_stat;

// FUSE 7.x protocol version & constants.
pub const FUSE_KERNEL_VERSION: u32 = 7;
pub const FUSE_KERNEL_MINOR_VERSION: u32 = 31;
pub const FUSE_ROOT_ID: u64 = 1;
pub const MAX_WRITE_BYTES: u32 = 1024 * 1024;
pub const MAX_READAHEAD_BYTES: u32 = 1024 * 1024;
pub const MAX_BACKGROUND: u16 = 64;
pub const CONGESTION_THRESHOLD: u16 = 48;
const MAX_CACHED_DIR_FDS: usize = 512;

// FUSE_INIT capability flags advertised to Linux virtiofs.
pub const FUSE_BIG_WRITES: u32 = 1 << 5;
pub const FUSE_DO_READDIRPLUS: u32 = 1 << 13;
pub const FUSE_READDIRPLUS_AUTO: u32 = 1 << 14;
pub const FUSE_MAX_PAGES: u32 = 1 << 22;

// FUSE opcodes (Linux include/uapi/linux/fuse.h).
pub const FUSE_LOOKUP: u32 = 1;
pub const FUSE_FORGET: u32 = 2;
pub const FUSE_GETATTR: u32 = 3;
pub const FUSE_SETATTR: u32 = 4;
pub const FUSE_READLINK: u32 = 5;
pub const FUSE_SYMLINK: u32 = 6;
pub const FUSE_MKNOD: u32 = 8;
pub const FUSE_MKDIR: u32 = 9;
pub const FUSE_UNLINK: u32 = 10;
pub const FUSE_RMDIR: u32 = 11;
pub const FUSE_RENAME: u32 = 12;
pub const FUSE_LINK: u32 = 13;
pub const FUSE_OPEN: u32 = 14;
pub const FUSE_READ: u32 = 15;
pub const FUSE_WRITE: u32 = 16;
pub const FUSE_STATFS: u32 = 17;
pub const FUSE_RELEASE: u32 = 18;
pub const FUSE_FSYNC: u32 = 20;
pub const FUSE_FLUSH: u32 = 25;
pub const FUSE_INIT: u32 = 26;
pub const FUSE_OPENDIR: u32 = 27;
pub const FUSE_READDIR: u32 = 28;
pub const FUSE_RELEASEDIR: u32 = 29;
pub const FUSE_FSYNCDIR: u32 = 30;
pub const FUSE_ACCESS: u32 = 34;
pub const FUSE_CREATE: u32 = 35;
pub const FUSE_DESTROY: u32 = 38;
pub const FUSE_BATCH_FORGET: u32 = 42;
pub const FUSE_FALLOCATE: u32 = 43;
pub const FUSE_READDIRPLUS: u32 = 44;
pub const FUSE_RENAME2: u32 = 45;
pub const FUSE_LSEEK: u32 = 46;

// FUSE_SETATTR valid bits.
const FATTR_MODE: u32 = 1 << 0;
const FATTR_SIZE: u32 = 1 << 3;
const FATTR_FH: u32 = 1 << 6;

// FUSE_GETATTR flags.
const FUSE_GETATTR_FH: u32 = 1 << 0;

// Linux errno values (negated in FuseOutHeader.err).
pub const L_EPERM: i32 = 1;
pub const L_ENOENT: i32 = 2;
pub const L_EIO: i32 = 5;
pub const L_EBADF: i32 = 9;
pub const L_EACCES: i32 = 13;
pub const L_EEXIST: i32 = 17;
pub const L_EXDEV: i32 = 18;
pub const L_ENOTDIR: i32 = 20;
pub const L_EISDIR: i32 = 21;
pub const L_EINVAL: i32 = 22;
pub const L_ENOSPC: i32 = 28;
pub const L_EROFS: i32 = 30;
pub const L_ENOSYS: i32 = 38;
pub const L_ENOTEMPTY: i32 = 39;
pub const L_ELOOP: i32 = 40;
pub const L_EOPNOTSUPP: i32 = 95;

// Linux open(2) flags.
const L_O_WRONLY: u32 = 0o1;
const L_O_RDWR: u32 = 0o2;
const L_O_CREAT: u32 = 0o100;
const L_O_EXCL: u32 = 0o200;
const L_O_TRUNC: u32 = 0o1000;
const L_O_APPEND: u32 = 0o2000;
const L_O_DIRECTORY: u32 = 0o200000;

// Exact Linux FUSE 7.x ABI wire structures.
pub const FuseInHeader = extern struct {
    len: u32,
    opcode: u32,
    unique: u64,
    nodeid: u64,
    uid: u32,
    gid: u32,
    pid: u32,
    padding: u32,
};

pub const FuseOutHeader = extern struct {
    len: u32,
    err: i32,
    unique: u64,
};

pub const FuseAttr = extern struct {
    ino: u64,
    size: u64,
    blocks: u64,
    atime: u64,
    mtime: u64,
    ctime: u64,
    atimensec: u32,
    mtimensec: u32,
    ctimensec: u32,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    rdev: u32,
    blksize: u32,
    flags: u32,
};

pub const FuseEntryOut = extern struct {
    nodeid: u64,
    generation: u64,
    entry_valid: u64,
    attr_valid: u64,
    entry_valid_nsec: u32,
    attr_valid_nsec: u32,
    attr: FuseAttr,
};

pub const FuseAttrOut = extern struct {
    attr_valid: u64,
    attr_valid_nsec: u32,
    dummy: u32,
    attr: FuseAttr,
};

pub const FuseInitIn = extern struct {
    major: u32,
    minor: u32,
    max_readahead: u32,
    flags: u32,
};

pub const FuseInitOut = extern struct {
    major: u32,
    minor: u32,
    max_readahead: u32,
    flags: u32,
    max_background: u16,
    congestion_threshold: u16,
    max_write: u32,
    time_gran: u32,
    max_pages: u16,
    map_alignment: u16,
    flags2: u32,
    unused: [7]u32,
};

pub const FuseOpenIn = extern struct {
    flags: u32,
    open_flags: u32,
};

pub const FuseOpenOut = extern struct {
    fh: u64,
    open_flags: u32,
    padding: u32,
};

pub const FuseCreateIn = extern struct {
    flags: u32,
    mode: u32,
    umask: u32,
    open_flags: u32,
};

pub const FuseReadIn = extern struct {
    fh: u64,
    offset: u64,
    size: u32,
    read_flags: u32,
    lock_owner: u64,
    flags: u32,
    padding: u32,
};

pub const FuseWriteIn = extern struct {
    fh: u64,
    offset: u64,
    size: u32,
    write_flags: u32,
    lock_owner: u64,
    flags: u32,
    padding: u32,
};

pub const FuseWriteOut = extern struct {
    size: u32,
    padding: u32,
};

pub const FuseReleaseIn = extern struct {
    fh: u64,
    flags: u32,
    release_flags: u32,
    lock_owner: u64,
};

pub const FuseFlushIn = extern struct {
    fh: u64,
    unused: u32,
    padding: u32,
    lock_owner: u64,
};

pub const FuseFsyncIn = extern struct {
    fh: u64,
    fsync_flags: u32,
    padding: u32,
};

pub const FuseGetattrIn = extern struct {
    getattr_flags: u32,
    dummy: u32,
    fh: u64,
};

pub const FuseSetattrIn = extern struct {
    valid: u32,
    padding: u32,
    fh: u64,
    size: u64,
    lock_owner: u64,
    atime: u64,
    mtime: u64,
    ctime: u64,
    atimensec: u32,
    mtimensec: u32,
    ctimensec: u32,
    mode: u32,
    unused4: u32,
    uid: u32,
    gid: u32,
    unused5: u32,
};

pub const FuseMkdirIn = extern struct {
    mode: u32,
    umask: u32,
};

pub const FuseMknodIn = extern struct {
    mode: u32,
    rdev: u32,
    umask: u32,
    padding: u32,
};

pub const FuseRenameIn = extern struct {
    newdir: u64,
};

pub const FuseRename2In = extern struct {
    newdir: u64,
    flags: u32,
    padding: u32,
};

pub const FuseLinkIn = extern struct {
    oldnodeid: u64,
};

pub const FuseForgetIn = extern struct {
    nlookup: u64,
};

pub const FuseBatchForgetIn = extern struct {
    count: u32,
    dummy: u32,
};

pub const FuseForgetOne = extern struct {
    nodeid: u64,
    nlookup: u64,
};

pub const FuseDirent = extern struct {
    ino: u64,
    off: u64,
    namelen: u32,
    type: u32,
};

pub const FuseKstatfs = extern struct {
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    bsize: u32,
    namelen: u32,
    frsize: u32,
    padding: u32,
    spare: [6]u32,
};

pub const FuseAccessIn = extern struct {
    mask: u32,
    padding: u32,
};

pub const FuseFallocateIn = extern struct {
    fh: u64,
    offset: u64,
    length: u64,
    mode: u32,
    padding: u32,
};

pub const FuseLseekIn = extern struct {
    fh: u64,
    offset: u64,
    whence: u32,
    padding: u32,
};

pub const FuseLseekOut = extern struct {
    offset: u64,
};

comptime {
    assert(@sizeOf(FuseInHeader) == 40);
    assert(@sizeOf(FuseOutHeader) == 16);
    assert(@sizeOf(FuseAttr) == 88);
    assert(@sizeOf(FuseEntryOut) == 128);
    assert(@sizeOf(FuseAttrOut) == 104);
    assert(@sizeOf(FuseInitIn) == 16);
    assert(@sizeOf(FuseInitOut) == 64);
    assert(@sizeOf(FuseOpenIn) == 8);
    assert(@sizeOf(FuseOpenOut) == 16);
    assert(@sizeOf(FuseCreateIn) == 16);
    assert(@sizeOf(FuseReadIn) == 40);
    assert(@sizeOf(FuseWriteIn) == 40);
    assert(@sizeOf(FuseWriteOut) == 8);
    assert(@sizeOf(FuseReleaseIn) == 24);
    assert(@sizeOf(FuseFlushIn) == 24);
    assert(@sizeOf(FuseFsyncIn) == 16);
    assert(@sizeOf(FuseGetattrIn) == 16);
    assert(@sizeOf(FuseSetattrIn) == 88);
    assert(@sizeOf(FuseDirent) == 24);
    assert(@sizeOf(FuseKstatfs) == 80);
}

const InoKey = struct {
    dev: u64,
    ino: u64,
};

const Inode = struct {
    nodeid: u64,
    key: InoKey,
    parent_id: u64,
    name: []u8,
    nlookup: u64,
    dir_fd: ?std.c.fd_t = null,
    dir_fd_owned: bool = false,
    is_dir: bool = false,
    is_symlink: bool = false,
};

const OpenHandle = struct {
    fd: std.c.fd_t,
    dir: ?*std.c.DIR = null,
    dir_index: u64 = 0,
    is_dir: bool = false,
};

pub const VirtioFsServer = struct {
    alloc: Allocator,
    root: []u8,
    root_fd: ?std.c.fd_t = null,
    inodes: std.AutoHashMap(u64, Inode),
    ino_to_id: std.AutoHashMap(InoKey, u64),
    handles: std.AutoHashMap(u64, OpenHandle),
    next_nodeid: u64 = FUSE_ROOT_ID + 1,
    next_fh: u64 = 1,
    cached_dir_fds: usize = 0,
    initialized: bool = false,
    read_only: bool = false,
    access_enabled: bool = true,

    pub fn init(alloc: Allocator, root_path: []const u8) !VirtioFsServer {
        const root = try alloc.dupe(u8, root_path);
        return initEmbedded(alloc, root);
    }

    pub fn initEmbedded(alloc: Allocator, root_storage: []u8) VirtioFsServer {
        return .{
            .alloc = alloc,
            .root = root_storage,
            .inodes = std.AutoHashMap(u64, Inode).init(alloc),
            .ino_to_id = std.AutoHashMap(InoKey, u64).init(alloc),
            .handles = std.AutoHashMap(u64, OpenHandle).init(alloc),
        };
    }

    pub fn deinit(self: *VirtioFsServer) void {
        self.resetState();
        self.inodes.deinit();
        self.ino_to_id.deinit();
        self.handles.deinit();
        self.closeRootFd();
        self.alloc.free(self.root);
        self.root = &.{};
    }

    pub fn deinitEmbedded(self: *VirtioFsServer) void {
        self.resetState();
        self.inodes.deinit();
        self.ino_to_id.deinit();
        self.handles.deinit();
        self.closeRootFd();
        self.root = &.{};
    }

    fn closeRootFd(self: *VirtioFsServer) void {
        if (self.root_fd) |fd| {
            _ = std.c.close(fd);
            self.root_fd = null;
        }
    }

    pub fn resetState(self: *VirtioFsServer) void {
        var h_iter = self.handles.valueIterator();
        while (h_iter.next()) |h| closeOpenHandle(h);
        self.handles.clearRetainingCapacity();

        var i_iter = self.inodes.valueIterator();
        while (i_iter.next()) |inode| self.dropInodeResources(inode);
        self.inodes.clearRetainingCapacity();
        self.ino_to_id.clearRetainingCapacity();
        self.cached_dir_fds = 0;
        self.next_nodeid = FUSE_ROOT_ID + 1;
        self.next_fh = 1;
        self.initialized = false;
    }

    fn closeOpenHandle(h: *OpenHandle) void {
        if (h.dir) |dir| {
            _ = std.c.closedir(dir);
            h.dir = null;
        } else if (h.fd >= 0) {
            _ = std.c.close(h.fd);
        }
        h.fd = -1;
    }

    fn dropInodeResources(self: *VirtioFsServer, inode: *Inode) void {
        if (inode.dir_fd) |fd| {
            if (inode.dir_fd_owned) {
                _ = std.c.close(fd);
                assert(self.cached_dir_fds > 0);
                self.cached_dir_fds -= 1;
            }
            inode.dir_fd = null;
            inode.dir_fd_owned = false;
        }
        if (inode.name.len > 0) {
            self.alloc.free(inode.name);
            inode.name = &.{};
        }
    }

    fn ensureRoot(self: *VirtioFsServer) !std.c.fd_t {
        if (self.root_fd) |fd| {
            if (!self.inodes.contains(FUSE_ROOT_ID)) try self.seedRootInode(fd);
            return fd;
        }
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (self.root.len == 0 or self.root.len >= root_buf.len) return error.Invalid;
        @memcpy(root_buf[0..self.root.len], self.root);
        root_buf[self.root.len] = 0;
        var oflags = std.c.O{};
        oflags.ACCMODE = .RDONLY;
        oflags.DIRECTORY = true;
        oflags.CLOEXEC = true;
        const fd = std.c.open(root_buf[0..self.root.len :0].ptr, oflags);
        if (fd < 0) return error.Errno;
        self.root_fd = fd;
        try self.seedRootInode(fd);
        return fd;
    }

    fn seedRootInode(self: *VirtioFsServer, root_fd: std.c.fd_t) !void {
        var st: HostStat = undefined;
        if (c.fstat(root_fd, &st) != 0) return error.Errno;
        const key = inoKey(st);
        try self.inodes.put(FUSE_ROOT_ID, .{
            .nodeid = FUSE_ROOT_ID,
            .key = key,
            .parent_id = FUSE_ROOT_ID,
            .name = &.{},
            .nlookup = 1,
            .dir_fd = root_fd,
            .dir_fd_owned = false,
            .is_dir = true,
            .is_symlink = false,
        });
        try self.ino_to_id.put(key, FUSE_ROOT_ID);
    }

    // =========================================================================
    // Zero-copy vectored READ / WRITE entry points (called by virtio/fs.zig)
    // =========================================================================

    /// Zero-copy vectored `FUSE_READ`: reads directly into guest memory `iovs`
    /// via `preadv` and writes the 16-byte `FuseOutHeader` into `resp_hdr`.
    pub fn handleReadVectored(
        self: *VirtioFsServer,
        in_hdr: FuseInHeader,
        read_in: FuseReadIn,
        resp_hdr: *[16]u8,
        iovs: []std.posix.iovec,
    ) usize {
        if (!self.access_enabled) return writeErrorHdr(resp_hdr, in_hdr.unique, L_EACCES);
        const h = self.handles.get(read_in.fh) orelse
            return writeErrorHdr(resp_hdr, in_hdr.unique, L_EBADF);
        if (h.is_dir) return writeErrorHdr(resp_hdr, in_hdr.unique, L_EISDIR);

        const capped = trimIovecs(iovs, read_in.size);
        var bytes_read: usize = 0;
        if (capped.len > 0) {
            const off = std.math.cast(std.c.off_t, read_in.offset) orelse
                return writeErrorHdr(resp_hdr, in_hdr.unique, L_EINVAL);
            while (true) {
                const rc = preadv(h.fd, capped.ptr, @intCast(capped.len), off);
                if (rc < 0) {
                    if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                    return writeErrorHdr(resp_hdr, in_hdr.unique, errnoToLinux());
                }
                bytes_read = @intCast(rc);
                break;
            }
        }
        const total = @sizeOf(FuseOutHeader) + bytes_read;
        const out = FuseOutHeader{
            .len = @intCast(total),
            .err = 0,
            .unique = in_hdr.unique,
        };
        @memcpy(resp_hdr, std.mem.asBytes(&out));
        return total;
    }

    /// Zero-copy vectored `FUSE_WRITE`: writes directly from guest memory `iovs`
    /// via `pwritev` and writes `FuseOutHeader + FuseWriteOut` (24 bytes) into `resp_buf`.
    pub fn handleWriteVectored(
        self: *VirtioFsServer,
        in_hdr: FuseInHeader,
        write_in: FuseWriteIn,
        iovs: []std.posix.iovec_const,
        available_payload: usize,
        resp_buf: *[24]u8,
    ) usize {
        if (!self.access_enabled) return writeErrorHdr(resp_buf[0..16], in_hdr.unique, L_EACCES);
        if (self.read_only) return writeErrorHdr(resp_buf[0..16], in_hdr.unique, L_EROFS);
        if (write_in.size > available_payload) {
            return writeErrorHdr(resp_buf[0..16], in_hdr.unique, L_EINVAL);
        }
        const h = self.handles.get(write_in.fh) orelse
            return writeErrorHdr(resp_buf[0..16], in_hdr.unique, L_EBADF);
        if (h.is_dir) return writeErrorHdr(resp_buf[0..16], in_hdr.unique, L_EISDIR);

        const capped = trimConstIovecs(iovs, write_in.size);
        var written: usize = 0;
        if (capped.len > 0) {
            const off = std.math.cast(std.c.off_t, write_in.offset) orelse
                return writeErrorHdr(resp_buf[0..16], in_hdr.unique, L_EINVAL);
            while (true) {
                const rc = pwritev(h.fd, capped.ptr, @intCast(capped.len), off);
                if (rc < 0) {
                    if (std.c.errno(@as(c_int, -1)) == .INTR) continue;
                    return writeErrorHdr(resp_buf[0..16], in_hdr.unique, errnoToLinux());
                }
                written = @intCast(rc);
                break;
            }
        }
        const hdr = FuseOutHeader{
            .len = 24,
            .err = 0,
            .unique = in_hdr.unique,
        };
        const out = FuseWriteOut{
            .size = @intCast(written),
            .padding = 0,
        };
        @memcpy(resp_buf[0..16], std.mem.asBytes(&hdr));
        @memcpy(resp_buf[16..24], std.mem.asBytes(&out));
        return 24;
    }

    // =========================================================================
    // General request dispatcher
    // =========================================================================

    /// Handle one FUSE request buffer; encodes the reply into `resp` and returns
    /// bytes written (0 for reply-less opcodes `FUSE_FORGET`/`FUSE_BATCH_FORGET`).
    pub fn handle(self: *VirtioFsServer, req: []const u8, resp: []u8) usize {
        if (req.len < @sizeOf(FuseInHeader)) return 0;
        const in_hdr = std.mem.bytesToValue(FuseInHeader, req[0..@sizeOf(FuseInHeader)]);
        if (in_hdr.len < @sizeOf(FuseInHeader) or in_hdr.len > req.len) {
            if (resp.len < @sizeOf(FuseOutHeader)) return 0;
            return writeErrorHdr(resp[0..16], in_hdr.unique, L_EINVAL);
        }
        const body = req[@sizeOf(FuseInHeader)..in_hdr.len];

        // Reply-less opcodes.
        if (in_hdr.opcode == FUSE_FORGET) {
            if (body.len >= @sizeOf(FuseForgetIn)) {
                const fin = std.mem.bytesToValue(FuseForgetIn, body[0..@sizeOf(FuseForgetIn)]);
                self.forgetInode(in_hdr.nodeid, fin.nlookup);
            }
            return 0;
        }
        if (in_hdr.opcode == FUSE_BATCH_FORGET) {
            self.handleBatchForget(body);
            return 0;
        }

        if (resp.len < @sizeOf(FuseOutHeader)) return 0;
        if (!self.access_enabled) return writeErrorHdr(resp[0..16], in_hdr.unique, L_EACCES);
        if (self.read_only and isMutating(in_hdr.opcode)) {
            return writeErrorHdr(resp[0..16], in_hdr.unique, L_EROFS);
        }

        const payload_len = self.dispatch(in_hdr, body, resp[@sizeOf(FuseOutHeader)..]) catch |err| {
            const ecode: i32 = switch (err) {
                error.Errno => errnoToLinux(),
                error.NoEnt => L_ENOENT,
                error.BadFd => L_EBADF,
                error.Access => L_EACCES,
                error.ReadOnly => L_EROFS,
                error.Invalid => L_EINVAL,
                error.NotDir => L_ENOTDIR,
                error.IsDir => L_EISDIR,
                error.NoSpace => L_ENOSPC,
                error.NotSupported => L_ENOSYS,
                error.OutOfMemory => L_EIO,
            };
            return writeErrorHdr(resp[0..16], in_hdr.unique, ecode);
        };

        const total = @sizeOf(FuseOutHeader) + payload_len;
        const out_hdr = FuseOutHeader{
            .len = @intCast(total),
            .err = 0,
            .unique = in_hdr.unique,
        };
        @memcpy(resp[0..@sizeOf(FuseOutHeader)], std.mem.asBytes(&out_hdr));
        return total;
    }

    const Error = error{
        Errno,
        NoEnt,
        BadFd,
        Access,
        ReadOnly,
        Invalid,
        NotDir,
        IsDir,
        NoSpace,
        NotSupported,
        OutOfMemory,
    };

    fn isMutating(opcode: u32) bool {
        return switch (opcode) {
            FUSE_SETATTR,
            FUSE_SYMLINK,
            FUSE_MKNOD,
            FUSE_MKDIR,
            FUSE_UNLINK,
            FUSE_RMDIR,
            FUSE_RENAME,
            FUSE_RENAME2,
            FUSE_LINK,
            FUSE_WRITE,
            FUSE_CREATE,
            FUSE_FALLOCATE,
            => true,
            else => false,
        };
    }

    fn dispatch(self: *VirtioFsServer, hdr: FuseInHeader, body: []const u8, out: []u8) Error!usize {
        return switch (hdr.opcode) {
            FUSE_INIT => self.opInit(body, out),
            FUSE_DESTROY => blk: {
                self.resetState();
                break :blk 0;
            },
            FUSE_LOOKUP => self.opLookup(hdr.nodeid, body, out),
            FUSE_GETATTR => self.opGetattr(hdr.nodeid, body, out),
            FUSE_SETATTR => self.opSetattr(hdr.nodeid, body, out),
            FUSE_READLINK => self.opReadlink(hdr.nodeid, out),
            FUSE_SYMLINK => self.opSymlink(hdr.nodeid, body, out),
            FUSE_MKNOD => self.opMknod(hdr.nodeid, body, out),
            FUSE_MKDIR => self.opMkdir(hdr.nodeid, body, out),
            FUSE_UNLINK => self.opUnlink(hdr.nodeid, body, false),
            FUSE_RMDIR => self.opUnlink(hdr.nodeid, body, true),
            FUSE_RENAME => self.opRename(hdr.nodeid, body, false),
            FUSE_RENAME2 => self.opRename(hdr.nodeid, body, true),
            FUSE_LINK => self.opLink(hdr.nodeid, body, out),
            FUSE_OPEN => self.opOpen(hdr.nodeid, body, out),
            FUSE_CREATE => self.opCreate(hdr.nodeid, body, out),
            FUSE_READ => self.opReadBuffered(body, out),
            FUSE_WRITE => self.opWriteBuffered(body, out),
            FUSE_RELEASE, FUSE_RELEASEDIR => self.opRelease(body),
            FUSE_FLUSH => self.opFlush(body),
            FUSE_FSYNC, FUSE_FSYNCDIR => self.opFsync(body),
            FUSE_OPENDIR => self.opOpendir(hdr.nodeid, out),
            FUSE_READDIR => self.opReaddir(hdr.nodeid, body, out, false),
            FUSE_READDIRPLUS => self.opReaddir(hdr.nodeid, body, out, true),
            FUSE_STATFS => self.opStatfs(out),
            FUSE_ACCESS => self.opAccess(hdr.nodeid, body),
            FUSE_FALLOCATE => self.opFallocate(body),
            FUSE_LSEEK => self.opLseek(body, out),
            else => error.NotSupported,
        };
    }

    // =========================================================================
    // FUSE operations
    // =========================================================================

    fn opInit(self: *VirtioFsServer, body: []const u8, out: []u8) Error!usize {
        if (body.len < @sizeOf(FuseInitIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseInitOut)) return error.NoSpace;
        const init_in = std.mem.bytesToValue(FuseInitIn, body[0..@sizeOf(FuseInitIn)]);
        self.resetState();
        _ = try self.ensureRoot();
        self.initialized = true;

        const wanted = FUSE_BIG_WRITES | FUSE_DO_READDIRPLUS |
            FUSE_READDIRPLUS_AUTO | FUSE_MAX_PAGES;
        const reply = FuseInitOut{
            .major = FUSE_KERNEL_VERSION,
            .minor = @min(init_in.minor, FUSE_KERNEL_MINOR_VERSION),
            .max_readahead = @min(init_in.max_readahead, MAX_READAHEAD_BYTES),
            .flags = init_in.flags & wanted,
            .max_background = MAX_BACKGROUND,
            .congestion_threshold = CONGESTION_THRESHOLD,
            .max_write = MAX_WRITE_BYTES,
            .time_gran = 1,
            .max_pages = @intCast(MAX_WRITE_BYTES / 4096),
            .map_alignment = 0,
            .flags2 = 0,
            .unused = @splat(0),
        };
        @memcpy(out[0..@sizeOf(FuseInitOut)], std.mem.asBytes(&reply));
        return @sizeOf(FuseInitOut);
    }

    fn opLookup(self: *VirtioFsServer, parent_id: u64, body: []const u8, out: []u8) Error!usize {
        if (out.len < @sizeOf(FuseEntryOut)) return error.NoSpace;
        const name = parseCString(body) orelse return error.Invalid;
        if (!validName(name)) return error.Access;

        const parent_dir = try self.borrowOrOpenDirFd(parent_id);
        defer parent_dir.close();
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name_z = try nameZInto(name, &name_buf);

        var st: HostStat = undefined;
        if (c.fstatat(parent_dir.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Errno;
        }
        const entry_out = try self.registerLookup(parent_id, name, st);
        @memcpy(out[0..@sizeOf(FuseEntryOut)], std.mem.asBytes(&entry_out));
        return @sizeOf(FuseEntryOut);
    }

    fn opGetattr(self: *VirtioFsServer, nodeid: u64, body: []const u8, out: []u8) Error!usize {
        if (out.len < @sizeOf(FuseAttrOut)) return error.NoSpace;
        var st: HostStat = undefined;
        var used_fh = false;
        if (body.len >= @sizeOf(FuseGetattrIn)) {
            const gin = std.mem.bytesToValue(FuseGetattrIn, body[0..@sizeOf(FuseGetattrIn)]);
            if ((gin.getattr_flags & FUSE_GETATTR_FH) != 0) {
                if (self.handles.get(gin.fh)) |h| {
                    if (c.fstat(h.fd, &st) != 0) return error.Errno;
                    used_fh = true;
                }
            }
        }
        if (!used_fh) st = try self.statNode(nodeid);

        const attr_out = FuseAttrOut{
            .attr_valid = 1,
            .attr_valid_nsec = 0,
            .dummy = 0,
            .attr = statToFuseAttr(st),
        };
        @memcpy(out[0..@sizeOf(FuseAttrOut)], std.mem.asBytes(&attr_out));
        return @sizeOf(FuseAttrOut);
    }

    fn opSetattr(self: *VirtioFsServer, nodeid: u64, body: []const u8, out: []u8) Error!usize {
        if (body.len < @sizeOf(FuseSetattrIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseAttrOut)) return error.NoSpace;
        const sin = std.mem.bytesToValue(FuseSetattrIn, body[0..@sizeOf(FuseSetattrIn)]);
        const fh_fd: ?std.c.fd_t = if ((sin.valid & FATTR_FH) != 0)
            (if (self.handles.get(sin.fh)) |h| h.fd else null)
        else
            null;

        if ((sin.valid & FATTR_SIZE) != 0) {
            const new_size = std.math.cast(std.c.off_t, sin.size) orelse return error.Invalid;
            if (fh_fd) |fd| {
                if (std.c.ftruncate(fd, new_size) != 0) return error.Errno;
            } else {
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const resolved = try self.resolveNodeParent(nodeid, &name_buf);
                defer resolved.dir.close();
                var oflags = std.c.O{};
                oflags.ACCMODE = .WRONLY;
                oflags.NOFOLLOW = true;
                oflags.CLOEXEC = true;
                const fd = std.c.openat(resolved.dir.fd, resolved.name_z.ptr, oflags);
                if (fd < 0) return error.Errno;
                defer _ = std.c.close(fd);
                if (std.c.ftruncate(fd, new_size) != 0) return error.Errno;
            }
        }
        if ((sin.valid & FATTR_MODE) != 0) {
            const perms: std.c.mode_t = @intCast(sin.mode & 0o7777);
            if (fh_fd) |fd| {
                if (std.c.fchmod(fd, perms) != 0) return error.Errno;
            } else if (nodeid == FUSE_ROOT_ID) {
                const root_fd = try self.ensureRoot();
                if (std.c.fchmod(root_fd, perms) != 0) return error.Errno;
            } else {
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const resolved = try self.resolveNodeParent(nodeid, &name_buf);
                defer resolved.dir.close();
                if (c.fchmodat(resolved.dir.fd, resolved.name_z.ptr, perms, c.AT_SYMLINK_NOFOLLOW) != 0) {
                    return error.Errno;
                }
            }
        }

        const st = if (fh_fd) |fd| blk: {
            var s: HostStat = undefined;
            if (c.fstat(fd, &s) != 0) return error.Errno;
            break :blk s;
        } else try self.statNode(nodeid);

        const attr_out = FuseAttrOut{
            .attr_valid = 1,
            .attr_valid_nsec = 0,
            .dummy = 0,
            .attr = statToFuseAttr(st),
        };
        @memcpy(out[0..@sizeOf(FuseAttrOut)], std.mem.asBytes(&attr_out));
        return @sizeOf(FuseAttrOut);
    }

    fn opReadlink(self: *VirtioFsServer, nodeid: u64, out: []u8) Error!usize {
        if (nodeid == FUSE_ROOT_ID) return error.Invalid;
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = try self.resolveNodeParent(nodeid, &name_buf);
        defer resolved.dir.close();
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = c.readlinkat(resolved.dir.fd, resolved.name_z.ptr, &link_buf, link_buf.len);
        if (n < 0) return error.Errno;
        const len: usize = @intCast(n);
        if (len > out.len) return error.NoSpace;
        @memcpy(out[0..len], link_buf[0..len]);
        return len;
    }

    fn opSymlink(self: *VirtioFsServer, parent_id: u64, body: []const u8, out: []u8) Error!usize {
        if (out.len < @sizeOf(FuseEntryOut)) return error.NoSpace;
        const first_nul = std.mem.indexOfScalar(u8, body, 0) orelse return error.Invalid;
        const name = body[0..first_nul];
        const rest = body[first_nul + 1 ..];
        const target = parseCString(rest) orelse return error.Invalid;
        if (!validName(name)) return error.Access;
        if (target.len == 0 or target.len >= std.fs.max_path_bytes) return error.Invalid;

        const parent_dir = try self.borrowOrOpenDirFd(parent_id);
        defer parent_dir.close();
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name_z = try nameZInto(name, &name_buf);
        var tgt_buf: [std.fs.max_path_bytes]u8 = undefined;
        @memcpy(tgt_buf[0..target.len], target);
        tgt_buf[target.len] = 0;

        if (symlinkat(tgt_buf[0..target.len :0].ptr, parent_dir.fd, name_z.ptr) != 0) {
            return error.Errno;
        }
        var st: HostStat = undefined;
        if (c.fstatat(parent_dir.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Errno;
        }
        const entry_out = try self.registerLookup(parent_id, name, st);
        @memcpy(out[0..@sizeOf(FuseEntryOut)], std.mem.asBytes(&entry_out));
        return @sizeOf(FuseEntryOut);
    }

    fn opMknod(self: *VirtioFsServer, parent_id: u64, body: []const u8, out: []u8) Error!usize {
        if (body.len <= @sizeOf(FuseMknodIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseEntryOut)) return error.NoSpace;
        const min = std.mem.bytesToValue(FuseMknodIn, body[0..@sizeOf(FuseMknodIn)]);
        const name = parseCString(body[@sizeOf(FuseMknodIn)..]) orelse return error.Invalid;
        if (!validName(name)) return error.Access;

        const parent_dir = try self.borrowOrOpenDirFd(parent_id);
        defer parent_dir.close();
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name_z = try nameZInto(name, &name_buf);

        const ftype = min.mode & 0o170000;
        const perms: std.c.mode_t = @intCast((min.mode & ~min.umask) & 0o7777);
        if (ftype == 0o010000) {
            if (mkfifoat(parent_dir.fd, name_z.ptr, perms) != 0) return error.Errno;
        } else if (ftype == 0o100000 or ftype == 0) {
            var oflags = std.c.O{};
            oflags.ACCMODE = .WRONLY;
            oflags.CREAT = true;
            oflags.EXCL = true;
            oflags.NOFOLLOW = true;
            oflags.CLOEXEC = true;
            const fd = std.c.openat(parent_dir.fd, name_z.ptr, oflags, perms);
            if (fd < 0) return error.Errno;
            _ = std.c.close(fd);
        } else {
            return error.NotSupported;
        }

        var st: HostStat = undefined;
        if (c.fstatat(parent_dir.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Errno;
        }
        const entry_out = try self.registerLookup(parent_id, name, st);
        @memcpy(out[0..@sizeOf(FuseEntryOut)], std.mem.asBytes(&entry_out));
        return @sizeOf(FuseEntryOut);
    }

    fn opMkdir(self: *VirtioFsServer, parent_id: u64, body: []const u8, out: []u8) Error!usize {
        if (body.len <= @sizeOf(FuseMkdirIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseEntryOut)) return error.NoSpace;
        const min = std.mem.bytesToValue(FuseMkdirIn, body[0..@sizeOf(FuseMkdirIn)]);
        const name = parseCString(body[@sizeOf(FuseMkdirIn)..]) orelse return error.Invalid;
        if (!validName(name)) return error.Access;

        const parent_dir = try self.borrowOrOpenDirFd(parent_id);
        defer parent_dir.close();
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name_z = try nameZInto(name, &name_buf);

        const perms: std.c.mode_t = @intCast((min.mode & ~min.umask) & 0o7777);
        if (c.mkdirat(parent_dir.fd, name_z.ptr, perms) != 0) return error.Errno;
        var st: HostStat = undefined;
        if (c.fstatat(parent_dir.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Errno;
        }
        const entry_out = try self.registerLookup(parent_id, name, st);
        @memcpy(out[0..@sizeOf(FuseEntryOut)], std.mem.asBytes(&entry_out));
        return @sizeOf(FuseEntryOut);
    }

    fn opUnlink(self: *VirtioFsServer, parent_id: u64, body: []const u8, is_dir: bool) Error!usize {
        const name = parseCString(body) orelse return error.Invalid;
        if (!validName(name)) return error.Access;

        const parent_dir = try self.borrowOrOpenDirFd(parent_id);
        defer parent_dir.close();
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name_z = try nameZInto(name, &name_buf);

        const flags: c_int = if (is_dir) c.AT_REMOVEDIR else 0;
        if (c.unlinkat(parent_dir.fd, name_z.ptr, flags) != 0) return error.Errno;
        return 0;
    }

    fn opRename(self: *VirtioFsServer, old_parent_id: u64, body: []const u8, is_v2: bool) Error!usize {
        const hdr_size: usize = if (is_v2) @sizeOf(FuseRename2In) else @sizeOf(FuseRenameIn);
        if (body.len <= hdr_size) return error.Invalid;
        const new_parent_id: u64 = if (is_v2) blk: {
            const r2 = std.mem.bytesToValue(FuseRename2In, body[0..@sizeOf(FuseRename2In)]);
            if (r2.flags != 0) return error.NotSupported;
            break :blk r2.newdir;
        } else std.mem.bytesToValue(FuseRenameIn, body[0..@sizeOf(FuseRenameIn)]).newdir;

        const names = body[hdr_size..];
        const first_nul = std.mem.indexOfScalar(u8, names, 0) orelse return error.Invalid;
        const old_name = names[0..first_nul];
        const new_name = parseCString(names[first_nul + 1 ..]) orelse return error.Invalid;
        if (!validName(old_name) or !validName(new_name)) return error.Access;

        const old_dir = try self.borrowOrOpenDirFd(old_parent_id);
        defer old_dir.close();
        const new_dir = try self.borrowOrOpenDirFd(new_parent_id);
        defer new_dir.close();

        var old_buf: [std.fs.max_path_bytes]u8 = undefined;
        const old_z = try nameZInto(old_name, &old_buf);
        var new_buf: [std.fs.max_path_bytes]u8 = undefined;
        const new_z = try nameZInto(new_name, &new_buf);

        var moved_st: HostStat = undefined;
        const have_st = c.fstatat(old_dir.fd, old_z.ptr, &moved_st, c.AT_SYMLINK_NOFOLLOW) == 0;
        if (renameat(old_dir.fd, old_z.ptr, new_dir.fd, new_z.ptr) != 0) return error.Errno;

        if (have_st) {
            if (self.ino_to_id.get(inoKey(moved_st))) |nid| {
                if (self.inodes.getPtr(nid)) |inode| {
                    const duped = try self.alloc.dupe(u8, new_name);
                    if (inode.name.len > 0) self.alloc.free(inode.name);
                    inode.name = duped;
                    inode.parent_id = new_parent_id;
                }
            }
        }
        return 0;
    }

    fn opLink(self: *VirtioFsServer, new_parent_id: u64, body: []const u8, out: []u8) Error!usize {
        if (body.len <= @sizeOf(FuseLinkIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseEntryOut)) return error.NoSpace;
        const lin = std.mem.bytesToValue(FuseLinkIn, body[0..@sizeOf(FuseLinkIn)]);
        const new_name = parseCString(body[@sizeOf(FuseLinkIn)..]) orelse return error.Invalid;
        if (!validName(new_name)) return error.Access;
        if (lin.oldnodeid == FUSE_ROOT_ID) return error.Access;

        var old_name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const old_resolved = try self.resolveNodeParent(lin.oldnodeid, &old_name_buf);
        defer old_resolved.dir.close();
        const new_dir = try self.borrowOrOpenDirFd(new_parent_id);
        defer new_dir.close();
        var new_buf: [std.fs.max_path_bytes]u8 = undefined;
        const new_z = try nameZInto(new_name, &new_buf);

        if (linkat(old_resolved.dir.fd, old_resolved.name_z.ptr, new_dir.fd, new_z.ptr, 0) != 0) {
            return error.Errno;
        }
        var st: HostStat = undefined;
        if (c.fstatat(new_dir.fd, new_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Errno;
        }
        const entry_out = try self.registerLookup(new_parent_id, new_name, st);
        @memcpy(out[0..@sizeOf(FuseEntryOut)], std.mem.asBytes(&entry_out));
        return @sizeOf(FuseEntryOut);
    }

    fn opOpen(self: *VirtioFsServer, nodeid: u64, body: []const u8, out: []u8) Error!usize {
        if (body.len < @sizeOf(FuseOpenIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseOpenOut)) return error.NoSpace;
        const oin = std.mem.bytesToValue(FuseOpenIn, body[0..@sizeOf(FuseOpenIn)]);
        if (self.read_only and
            (oin.flags & (L_O_WRONLY | L_O_RDWR | L_O_TRUNC | L_O_CREAT)) != 0)
        {
            return error.ReadOnly;
        }
        const oflags = linuxFlagsToHost(oin.flags);
        const fd = if (nodeid == FUSE_ROOT_ID) blk: {
            const root_fd = try self.ensureRoot();
            break :blk std.c.openat(root_fd, ".", oflags);
        } else blk: {
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const resolved = try self.resolveNodeParent(nodeid, &name_buf);
            defer resolved.dir.close();
            break :blk std.c.openat(resolved.dir.fd, resolved.name_z.ptr, oflags);
        };
        if (fd < 0) return error.Errno;

        const fh = self.allocFh();
        self.handles.put(fh, .{ .fd = fd, .is_dir = false }) catch |err| {
            _ = std.c.close(fd);
            return err;
        };
        const reply = FuseOpenOut{ .fh = fh, .open_flags = 0, .padding = 0 };
        @memcpy(out[0..@sizeOf(FuseOpenOut)], std.mem.asBytes(&reply));
        return @sizeOf(FuseOpenOut);
    }

    fn opCreate(self: *VirtioFsServer, parent_id: u64, body: []const u8, out: []u8) Error!usize {
        const reply_len = @sizeOf(FuseEntryOut) + @sizeOf(FuseOpenOut);
        if (body.len <= @sizeOf(FuseCreateIn)) return error.Invalid;
        if (out.len < reply_len) return error.NoSpace;
        const cin = std.mem.bytesToValue(FuseCreateIn, body[0..@sizeOf(FuseCreateIn)]);
        const name = parseCString(body[@sizeOf(FuseCreateIn)..]) orelse return error.Invalid;
        if (!validName(name)) return error.Access;

        const parent_dir = try self.borrowOrOpenDirFd(parent_id);
        defer parent_dir.close();
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name_z = try nameZInto(name, &name_buf);

        var oflags = linuxFlagsToHost(cin.flags);
        oflags.CREAT = true;
        const perms: std.c.mode_t = @intCast((cin.mode & ~cin.umask) & 0o7777);
        const fd = std.c.openat(parent_dir.fd, name_z.ptr, oflags, perms);
        if (fd < 0) return error.Errno;
        errdefer _ = std.c.close(fd);

        var st: HostStat = undefined;
        if (c.fstat(fd, &st) != 0) return error.Errno;
        const entry_out = try self.registerLookup(parent_id, name, st);
        const fh = self.allocFh();
        try self.handles.put(fh, .{ .fd = fd, .is_dir = false });
        const open_out = FuseOpenOut{ .fh = fh, .open_flags = 0, .padding = 0 };

        @memcpy(out[0..@sizeOf(FuseEntryOut)], std.mem.asBytes(&entry_out));
        @memcpy(out[@sizeOf(FuseEntryOut)..reply_len], std.mem.asBytes(&open_out));
        return reply_len;
    }

    fn opReadBuffered(self: *VirtioFsServer, body: []const u8, out: []u8) Error!usize {
        if (body.len < @sizeOf(FuseReadIn)) return error.Invalid;
        const rin = std.mem.bytesToValue(FuseReadIn, body[0..@sizeOf(FuseReadIn)]);
        const h = self.handles.get(rin.fh) orelse return error.BadFd;
        if (h.is_dir) return error.IsDir;
        const to_read = @min(@as(usize, rin.size), out.len);
        if (to_read == 0) return 0;
        const off = std.math.cast(std.c.off_t, rin.offset) orelse return error.Invalid;
        const n = std.c.pread(h.fd, out.ptr, to_read, off);
        if (n < 0) return error.Errno;
        return @intCast(n);
    }

    fn opWriteBuffered(self: *VirtioFsServer, body: []const u8, out: []u8) Error!usize {
        if (body.len < @sizeOf(FuseWriteIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseWriteOut)) return error.NoSpace;
        const win = std.mem.bytesToValue(FuseWriteIn, body[0..@sizeOf(FuseWriteIn)]);
        const payload = body[@sizeOf(FuseWriteIn)..];
        if (win.size > payload.len) return error.Invalid;
        const h = self.handles.get(win.fh) orelse return error.BadFd;
        if (h.is_dir) return error.IsDir;
        const off = std.math.cast(std.c.off_t, win.offset) orelse return error.Invalid;
        const n = std.c.pwrite(h.fd, payload.ptr, win.size, off);
        if (n < 0) return error.Errno;
        const reply = FuseWriteOut{ .size = @intCast(n), .padding = 0 };
        @memcpy(out[0..@sizeOf(FuseWriteOut)], std.mem.asBytes(&reply));
        return @sizeOf(FuseWriteOut);
    }

    fn opRelease(self: *VirtioFsServer, body: []const u8) Error!usize {
        if (body.len < @sizeOf(FuseReleaseIn)) return error.Invalid;
        const rin = std.mem.bytesToValue(FuseReleaseIn, body[0..@sizeOf(FuseReleaseIn)]);
        if (self.handles.fetchRemove(rin.fh)) |entry| {
            var h = entry.value;
            closeOpenHandle(&h);
        }
        return 0;
    }

    fn opFlush(self: *VirtioFsServer, body: []const u8) Error!usize {
        if (body.len < @sizeOf(FuseFlushIn)) return error.Invalid;
        const fin = std.mem.bytesToValue(FuseFlushIn, body[0..@sizeOf(FuseFlushIn)]);
        if (!self.handles.contains(fin.fh)) return error.BadFd;
        return 0;
    }

    fn opFsync(self: *VirtioFsServer, body: []const u8) Error!usize {
        if (body.len < @sizeOf(FuseFsyncIn)) return error.Invalid;
        const fin = std.mem.bytesToValue(FuseFsyncIn, body[0..@sizeOf(FuseFsyncIn)]);
        const h = self.handles.get(fin.fh) orelse return error.BadFd;
        if (h.fd >= 0 and std.c.fsync(h.fd) != 0) return error.Errno;
        return 0;
    }

    fn opOpendir(self: *VirtioFsServer, nodeid: u64, out: []u8) Error!usize {
        if (out.len < @sizeOf(FuseOpenOut)) return error.NoSpace;
        const dir_handle = try self.borrowOrOpenDirFd(nodeid);
        defer dir_handle.close();
        var st: HostStat = undefined;
        if (c.fstat(dir_handle.fd, &st) != 0 or st.st_nlink == 0) return error.NoEnt;

        const dup_fd = std.c.openat(dir_handle.fd, ".", dirNoFollowFlags());
        if (dup_fd < 0) return error.Errno;
        const dir = fdopendir(dup_fd) orelse {
            _ = std.c.close(dup_fd);
            return error.Errno;
        };
        const fh = self.allocFh();
        self.handles.put(fh, .{ .fd = dup_fd, .dir = dir, .is_dir = true }) catch |err| {
            _ = std.c.closedir(dir);
            return err;
        };
        const reply = FuseOpenOut{ .fh = fh, .open_flags = 0, .padding = 0 };
        @memcpy(out[0..@sizeOf(FuseOpenOut)], std.mem.asBytes(&reply));
        return @sizeOf(FuseOpenOut);
    }

    fn opReaddir(
        self: *VirtioFsServer,
        nodeid: u64,
        body: []const u8,
        out: []u8,
        plus: bool,
    ) Error!usize {
        if (body.len < @sizeOf(FuseReadIn)) return error.Invalid;
        const rin = std.mem.bytesToValue(FuseReadIn, body[0..@sizeOf(FuseReadIn)]);
        const h = self.handles.getPtr(rin.fh) orelse return error.BadFd;
        const dir = h.dir orelse return error.NotDir;

        if (rin.offset == 0 or rin.offset < h.dir_index) {
            rewinddir(dir);
            h.dir_index = 0;
        }
        const limit = @min(@as(usize, rin.size), out.len);
        const parent_dir = if (plus) try self.borrowOrOpenDirFd(nodeid) else DirHandle{
            .fd = -1,
            .owned = false,
        };
        defer parent_dir.close();

        var off: usize = 0;
        while (std.c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
            if (h.dir_index < rin.offset) {
                h.dir_index += 1;
                continue;
            }
            const prefix: usize = if (plus) @sizeOf(FuseEntryOut) else 0;
            const raw_len = prefix + @sizeOf(FuseDirent) + name.len;
            const aligned_len = std.mem.alignForward(usize, raw_len, 8);
            if (off + aligned_len > limit) {
                // Rewind next call to `h.dir_index` so this entry is not skipped.
                rewinddir(dir);
                h.dir_index = 0;
                break;
            }
            h.dir_index += 1;

            if (plus) {
                var entry_out = std.mem.zeroes(FuseEntryOut);
                if (validName(name)) {
                    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                    if (nameZInto(name, &name_buf)) |name_z| {
                        var st: HostStat = undefined;
                        if (c.fstatat(parent_dir.fd, name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) == 0) {
                            entry_out = try self.registerLookup(nodeid, name, st);
                        }
                    } else |_| {}
                }
                @memcpy(out[off..][0..@sizeOf(FuseEntryOut)], std.mem.asBytes(&entry_out));
            }
            const de = FuseDirent{
                .ino = ent.ino,
                .off = h.dir_index,
                .namelen = @intCast(name.len),
                .type = ent.type,
            };
            const de_off = off + prefix;
            @memcpy(out[de_off..][0..@sizeOf(FuseDirent)], std.mem.asBytes(&de));
            @memcpy(out[de_off + @sizeOf(FuseDirent) ..][0..name.len], name);
            @memset(out[off + raw_len .. off + aligned_len], 0);
            off += aligned_len;
        }
        return off;
    }

    fn opStatfs(_: *VirtioFsServer, out: []u8) Error!usize {
        if (out.len < @sizeOf(FuseKstatfs)) return error.NoSpace;
        const stfs = FuseKstatfs{
            .blocks = 1 << 28,
            .bfree = 1 << 27,
            .bavail = 1 << 27,
            .files = 1 << 20,
            .ffree = 1 << 19,
            .bsize = 4096,
            .namelen = 255,
            .frsize = 4096,
            .padding = 0,
            .spare = @splat(0),
        };
        @memcpy(out[0..@sizeOf(FuseKstatfs)], std.mem.asBytes(&stfs));
        return @sizeOf(FuseKstatfs);
    }

    fn opAccess(self: *VirtioFsServer, nodeid: u64, body: []const u8) Error!usize {
        if (body.len < @sizeOf(FuseAccessIn)) return error.Invalid;
        const ain = std.mem.bytesToValue(FuseAccessIn, body[0..@sizeOf(FuseAccessIn)]);
        if (self.read_only and (ain.mask & 2) != 0) return error.ReadOnly; // W_OK
        _ = try self.statNode(nodeid);
        return 0;
    }

    fn opFallocate(self: *VirtioFsServer, body: []const u8) Error!usize {
        if (body.len < @sizeOf(FuseFallocateIn)) return error.Invalid;
        const fin = std.mem.bytesToValue(FuseFallocateIn, body[0..@sizeOf(FuseFallocateIn)]);
        if (fin.mode != 0) return error.NotSupported;
        const h = self.handles.get(fin.fh) orelse return error.BadFd;
        if (h.is_dir) return error.IsDir;
        const target = std.math.add(u64, fin.offset, fin.length) catch return error.Invalid;
        var st: HostStat = undefined;
        if (c.fstat(h.fd, &st) != 0) return error.Errno;
        if (target > @as(u64, @intCast(st.st_size))) {
            const new_size = std.math.cast(std.c.off_t, target) orelse return error.Invalid;
            if (std.c.ftruncate(h.fd, new_size) != 0) return error.Errno;
        }
        return 0;
    }

    fn opLseek(self: *VirtioFsServer, body: []const u8, out: []u8) Error!usize {
        if (body.len < @sizeOf(FuseLseekIn)) return error.Invalid;
        if (out.len < @sizeOf(FuseLseekOut)) return error.NoSpace;
        const lin = std.mem.bytesToValue(FuseLseekIn, body[0..@sizeOf(FuseLseekIn)]);
        const h = self.handles.get(lin.fh) orelse return error.BadFd;
        if (h.is_dir) return error.IsDir;
        const off = std.math.cast(std.c.off_t, lin.offset) orelse return error.Invalid;
        // Linux SEEK_DATA=3, SEEK_HOLE=4; Darwin inverts them (SEEK_HOLE=3, SEEK_DATA=4).
        const host_whence: c_int = switch (lin.whence) {
            0 => std.c.SEEK.SET,
            1 => std.c.SEEK.CUR,
            2 => std.c.SEEK.END,
            3 => if (comptime builtin.os.tag == .macos) 4 else 3,
            4 => if (comptime builtin.os.tag == .macos) 3 else 4,
            else => return error.Invalid,
        };
        const rc = std.c.lseek(h.fd, off, host_whence);
        if (rc < 0) return error.Errno;
        const reply = FuseLseekOut{ .offset = @intCast(rc) };
        @memcpy(out[0..@sizeOf(FuseLseekOut)], std.mem.asBytes(&reply));
        return @sizeOf(FuseLseekOut);
    }

    fn handleBatchForget(self: *VirtioFsServer, body: []const u8) void {
        if (body.len < @sizeOf(FuseBatchForgetIn)) return;
        const bfin = std.mem.bytesToValue(FuseBatchForgetIn, body[0..@sizeOf(FuseBatchForgetIn)]);
        const entries = body[@sizeOf(FuseBatchForgetIn)..];
        const max_entries = entries.len / @sizeOf(FuseForgetOne);
        const count = @min(@as(usize, bfin.count), max_entries);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const off = i * @sizeOf(FuseForgetOne);
            const one = std.mem.bytesToValue(
                FuseForgetOne,
                entries[off..][0..@sizeOf(FuseForgetOne)],
            );
            self.forgetInode(one.nodeid, one.nlookup);
        }
    }

    fn forgetInode(self: *VirtioFsServer, nodeid: u64, nlookup: u64) void {
        if (nodeid == FUSE_ROOT_ID) return;
        const inode = self.inodes.getPtr(nodeid) orelse return;
        inode.nlookup -|= nlookup;
        if (inode.nlookup == 0) {
            const key = inode.key;
            var owned = self.inodes.fetchRemove(nodeid).?.value;
            self.dropInodeResources(&owned);
            if (self.ino_to_id.get(key)) |mapped| {
                if (mapped == nodeid) _ = self.ino_to_id.remove(key);
            }
        }
    }

    // =========================================================================
    // Inode & fd helpers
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

    fn registerLookup(
        self: *VirtioFsServer,
        parent_id: u64,
        name: []const u8,
        st: HostStat,
    ) Error!FuseEntryOut {
        const key = inoKey(st);
        const mode = statMode(st);
        const is_dir = std.c.S.ISDIR(mode);
        const is_symlink = std.c.S.ISLNK(mode);

        const nodeid = if (self.ino_to_id.get(key)) |existing_id| blk: {
            if (self.inodes.getPtr(existing_id)) |inode| {
                inode.nlookup += 1;
                inode.is_dir = is_dir;
                inode.is_symlink = is_symlink;
                break :blk existing_id;
            }
            break :blk try self.insertInode(parent_id, name, key, is_dir, is_symlink);
        } else try self.insertInode(parent_id, name, key, is_dir, is_symlink);

        return .{
            .nodeid = nodeid,
            .generation = 0,
            .entry_valid = 1,
            .attr_valid = 1,
            .entry_valid_nsec = 0,
            .attr_valid_nsec = 0,
            .attr = statToFuseAttr(st),
        };
    }

    fn insertInode(
        self: *VirtioFsServer,
        parent_id: u64,
        name: []const u8,
        key: InoKey,
        is_dir: bool,
        is_symlink: bool,
    ) Error!u64 {
        const nodeid = self.next_nodeid;
        self.next_nodeid += 1;
        const owned_name = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(owned_name);
        try self.inodes.put(nodeid, .{
            .nodeid = nodeid,
            .key = key,
            .parent_id = parent_id,
            .name = owned_name,
            .nlookup = 1,
            .is_dir = is_dir,
            .is_symlink = is_symlink,
        });
        errdefer _ = self.inodes.remove(nodeid);
        try self.ino_to_id.put(key, nodeid);
        return nodeid;
    }

    fn borrowOrOpenDirFd(self: *VirtioFsServer, nodeid: u64) Error!DirHandle {
        if (nodeid == FUSE_ROOT_ID) {
            const root_fd = try self.ensureRoot();
            return .{ .fd = root_fd, .owned = false };
        }
        const inode = self.inodes.getPtr(nodeid) orelse return error.NoEnt;
        if (inode.is_symlink) return error.NotDir;
        if (inode.dir_fd) |fd| return .{ .fd = fd, .owned = false };

        // Walk ancestor chain iteratively (bounded depth to avoid recursion).
        var chain: [128]u64 = undefined;
        var depth: usize = 0;
        var cur_id = nodeid;
        var base_fd: std.c.fd_t = -1;
        while (depth < chain.len) {
            if (cur_id == FUSE_ROOT_ID) {
                base_fd = try self.ensureRoot();
                break;
            }
            const cur = self.inodes.get(cur_id) orelse return error.NoEnt;
            if (cur.is_symlink) return error.NotDir;
            if (cur.dir_fd) |fd| {
                base_fd = fd;
                break;
            }
            chain[depth] = cur_id;
            depth += 1;
            cur_id = cur.parent_id;
        }
        if (base_fd < 0) return error.Invalid;

        var cur_handle = DirHandle{ .fd = base_fd, .owned = false };
        errdefer cur_handle.close();
        var i = depth;
        while (i > 0) {
            i -= 1;
            const step = self.inodes.get(chain[i]) orelse return error.NoEnt;
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const name_z = try nameZInto(step.name, &name_buf);
            const next_fd = openDirChild(cur_handle.fd, name_z.ptr);
            if (next_fd < 0) return error.Errno;
            cur_handle.close();
            cur_handle = .{ .fd = next_fd, .owned = true };
        }

        const target = self.inodes.getPtr(nodeid) orelse {
            cur_handle.close();
            return error.NoEnt;
        };
        if (cur_handle.owned and self.cached_dir_fds < MAX_CACHED_DIR_FDS) {
            target.dir_fd = cur_handle.fd;
            target.dir_fd_owned = true;
            self.cached_dir_fds += 1;
            return .{ .fd = cur_handle.fd, .owned = false };
        }
        return cur_handle;
    }

    fn resolveNodeParent(
        self: *VirtioFsServer,
        nodeid: u64,
        name_storage: []u8,
    ) Error!ResolvedParent {
        const inode = self.inodes.get(nodeid) orelse return error.NoEnt;
        const name_z = try nameZInto(inode.name, name_storage);
        const parent_dir = try self.borrowOrOpenDirFd(inode.parent_id);
        return .{ .dir = parent_dir, .name_z = name_z };
    }

    fn statNode(self: *VirtioFsServer, nodeid: u64) Error!HostStat {
        var st: HostStat = undefined;
        if (nodeid == FUSE_ROOT_ID) {
            const root_fd = try self.ensureRoot();
            if (c.fstat(root_fd, &st) != 0) return error.Errno;
            return st;
        }
        const inode = self.inodes.get(nodeid) orelse return error.NoEnt;
        if (inode.dir_fd) |dfd| {
            if (c.fstat(dfd, &st) != 0 or st.st_nlink == 0) return error.NoEnt;
            return st;
        }
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = try self.resolveNodeParent(nodeid, &name_buf);
        defer resolved.dir.close();
        if (c.fstatat(resolved.dir.fd, resolved.name_z.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0) {
            return error.Errno;
        }
        return st;
    }

    fn allocFh(self: *VirtioFsServer) u64 {
        const fh = self.next_fh;
        self.next_fh += 1;
        return fh;
    }

    fn writeErrorHdr(resp_hdr: []u8, unique: u64, ecode: i32) usize {
        const out = FuseOutHeader{
            .len = @sizeOf(FuseOutHeader),
            .err = -ecode,
            .unique = unique,
        };
        @memcpy(resp_hdr[0..@sizeOf(FuseOutHeader)], std.mem.asBytes(&out));
        return @sizeOf(FuseOutHeader);
    }

    fn inoKey(st: HostStat) InoKey {
        return .{ .dev = @intCast(st.st_dev), .ino = @intCast(st.st_ino) };
    }

    fn statMode(st: HostStat) u32 {
        return @intCast(st.st_mode);
    }

    fn statToFuseAttr(st: HostStat) FuseAttr {
        const atime_s: i64 = if (comptime @hasField(HostStat, "st_atimespec"))
            @intCast(st.st_atimespec.tv_sec)
        else
            @intCast(st.st_atim.tv_sec);
        const atime_ns: u32 = if (comptime @hasField(HostStat, "st_atimespec"))
            @intCast(st.st_atimespec.tv_nsec)
        else
            @intCast(st.st_atim.tv_nsec);
        const mtime_s: i64 = if (comptime @hasField(HostStat, "st_mtimespec"))
            @intCast(st.st_mtimespec.tv_sec)
        else
            @intCast(st.st_mtim.tv_sec);
        const mtime_ns: u32 = if (comptime @hasField(HostStat, "st_mtimespec"))
            @intCast(st.st_mtimespec.tv_nsec)
        else
            @intCast(st.st_mtim.tv_nsec);
        const ctime_s: i64 = if (comptime @hasField(HostStat, "st_ctimespec"))
            @intCast(st.st_ctimespec.tv_sec)
        else
            @intCast(st.st_ctim.tv_sec);
        const ctime_ns: u32 = if (comptime @hasField(HostStat, "st_ctimespec"))
            @intCast(st.st_ctimespec.tv_nsec)
        else
            @intCast(st.st_ctim.tv_nsec);
        return .{
            .ino = @intCast(st.st_ino),
            .size = @bitCast(@as(i64, @intCast(st.st_size))),
            .blocks = @bitCast(@as(i64, @intCast(st.st_blocks))),
            .atime = @bitCast(atime_s),
            .mtime = @bitCast(mtime_s),
            .ctime = @bitCast(ctime_s),
            .atimensec = atime_ns,
            .mtimensec = mtime_ns,
            .ctimensec = ctime_ns,
            .mode = statMode(st),
            .nlink = @intCast(st.st_nlink),
            .uid = @intCast(st.st_uid),
            .gid = @intCast(st.st_gid),
            .rdev = @intCast(st.st_rdev),
            .blksize = 4096,
            .flags = 0,
        };
    }

    fn dirNoFollowFlags() std.c.O {
        var oflags = std.c.O{};
        oflags.ACCMODE = .RDONLY;
        oflags.DIRECTORY = true;
        oflags.NOFOLLOW = true;
        oflags.CLOEXEC = true;
        return oflags;
    }

    fn openDirChild(parent_fd: std.c.fd_t, name_z: [*:0]const u8) std.c.fd_t {
        const oflags = dirNoFollowFlags();
        const fd = std.c.openat(parent_fd, name_z, oflags);
        if (fd >= 0) return fd;
        if (comptime builtin.os.tag == .macos) {
            if (std.c.errno(@as(c_int, -1)) == .ACCES) {
                const raw: u32 = (@as(u32, @bitCast(oflags)) & ~@as(u32, 0x3)) | 0x4000_0000;
                return std.c.openat(parent_fd, name_z, @bitCast(raw));
            }
        }
        return fd;
    }

    fn linuxFlagsToHost(flags: u32) std.c.O {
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
        o.NOFOLLOW = true;
        o.CLOEXEC = true;
        return o;
    }

    fn parseCString(buf: []const u8) ?[]const u8 {
        const nul = std.mem.indexOfScalar(u8, buf, 0) orelse return null;
        return buf[0..nul];
    }

    fn validName(name: []const u8) bool {
        if (name.len == 0) return false;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
        if (std.mem.indexOfScalar(u8, name, 0) != null) return false;
        return true;
    }

    fn nameZInto(name: []const u8, storage: []u8) Error![:0]const u8 {
        if (!validName(name)) return error.Access;
        if (name.len >= storage.len) return error.Invalid;
        @memcpy(storage[0..name.len], name);
        storage[name.len] = 0;
        return storage[0..name.len :0];
    }

    fn errnoToLinux() i32 {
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
            .ROFS => L_EROFS,
            .NOTEMPTY => L_ENOTEMPTY,
            .LOOP => L_ELOOP,
            .BADF => L_EBADF,
            .OPNOTSUPP => L_EOPNOTSUPP,
            else => L_EIO,
        };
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
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn buildFuseReq(
    buf: []u8,
    opcode: u32,
    unique: u64,
    nodeid: u64,
    body: []const u8,
) []const u8 {
    const total = @sizeOf(FuseInHeader) + body.len;
    const hdr = FuseInHeader{
        .len = @intCast(total),
        .opcode = opcode,
        .unique = unique,
        .nodeid = nodeid,
        .uid = 0,
        .gid = 0,
        .pid = 1,
        .padding = 0,
    };
    @memcpy(buf[0..@sizeOf(FuseInHeader)], std.mem.asBytes(&hdr));
    @memcpy(buf[@sizeOf(FuseInHeader)..total], body);
    return buf[0..total];
}

test "virtio_fs: full FUSE 7.x lifecycle (init, mkdir, create, write, read, readdir, rename, symlink, unlink)" {
    const io = @import("../global.zig").io();
    const root = ".zig-cache/virtiofs-srv-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDir(io, root, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var srv = try VirtioFsServer.init(testing.allocator, root);
    defer srv.deinit();

    var req_buf: [4096]u8 = undefined;
    var resp_buf: [4096]u8 = undefined;

    // 1. FUSE_INIT
    {
        const init_in = FuseInitIn{
            .major = 7,
            .minor = 38,
            .max_readahead = 128 * 1024,
            .flags = FUSE_BIG_WRITES | FUSE_DO_READDIRPLUS | FUSE_MAX_PAGES,
        };
        const req = buildFuseReq(&req_buf, FUSE_INIT, 1, 0, std.mem.asBytes(&init_in));
        const n = srv.handle(req, &resp_buf);
        try testing.expectEqual(@as(usize, 16 + 64), n);
        const ohdr = std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]);
        try testing.expectEqual(@as(i32, 0), ohdr.err);
        const iout = std.mem.bytesToValue(FuseInitOut, resp_buf[16..80]);
        try testing.expectEqual(FUSE_KERNEL_VERSION, iout.major);
        try testing.expectEqual(FUSE_KERNEL_MINOR_VERSION, iout.minor);
    }

    // 2. FUSE_MKDIR "sub"
    var sub_id: u64 = 0;
    {
        var body: [64]u8 = undefined;
        const min = FuseMkdirIn{ .mode = 0o755, .umask = 0 };
        @memcpy(body[0..8], std.mem.asBytes(&min));
        @memcpy(body[8..12], "sub\x00");
        const req = buildFuseReq(&req_buf, FUSE_MKDIR, 2, FUSE_ROOT_ID, body[0..12]);
        const n = srv.handle(req, &resp_buf);
        try testing.expectEqual(@as(usize, 16 + 128), n);
        const ohdr = std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]);
        try testing.expectEqual(@as(i32, 0), ohdr.err);
        const eout = std.mem.bytesToValue(FuseEntryOut, resp_buf[16..144]);
        sub_id = eout.nodeid;
        try testing.expect(sub_id > FUSE_ROOT_ID);
    }

    // 3. FUSE_CREATE "sub/file.txt" + FUSE_WRITE + FUSE_READ
    var file_id: u64 = 0;
    var fh: u64 = 0;
    {
        var body: [64]u8 = undefined;
        const cin = FuseCreateIn{
            .flags = L_O_RDWR | L_O_CREAT,
            .mode = 0o644,
            .umask = 0,
            .open_flags = 0,
        };
        @memcpy(body[0..16], std.mem.asBytes(&cin));
        @memcpy(body[16..25], "file.txt\x00");
        const req = buildFuseReq(&req_buf, FUSE_CREATE, 3, sub_id, body[0..25]);
        const n = srv.handle(req, &resp_buf);
        try testing.expectEqual(@as(usize, 16 + 128 + 16), n);
        const ohdr = std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]);
        try testing.expectEqual(@as(i32, 0), ohdr.err);
        const eout = std.mem.bytesToValue(FuseEntryOut, resp_buf[16..144]);
        const oout = std.mem.bytesToValue(FuseOpenOut, resp_buf[144..160]);
        file_id = eout.nodeid;
        fh = oout.fh;
    }
    {
        var body: [128]u8 = undefined;
        const payload = "hello virtio-fs!";
        const win = FuseWriteIn{
            .fh = fh,
            .offset = 0,
            .size = payload.len,
            .write_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        @memcpy(body[0..40], std.mem.asBytes(&win));
        @memcpy(body[40 .. 40 + payload.len], payload);
        const req = buildFuseReq(&req_buf, FUSE_WRITE, 4, file_id, body[0 .. 40 + payload.len]);
        const n = srv.handle(req, &resp_buf);
        try testing.expectEqual(@as(usize, 24), n);
        const wout = std.mem.bytesToValue(FuseWriteOut, resp_buf[16..24]);
        try testing.expectEqual(@as(u32, payload.len), wout.size);
    }
    {
        const rin = FuseReadIn{
            .fh = fh,
            .offset = 0,
            .size = 64,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        const req = buildFuseReq(&req_buf, FUSE_READ, 5, file_id, std.mem.asBytes(&rin));
        const n = srv.handle(req, &resp_buf);
        try testing.expectEqualStrings("hello virtio-fs!", resp_buf[16..n]);
    }

    // 4. FUSE_SYMLINK + FUSE_READLINK
    {
        const sym_body = "link.txt\x00file.txt\x00";
        const req = buildFuseReq(&req_buf, FUSE_SYMLINK, 6, sub_id, sym_body);
        const n = srv.handle(req, &resp_buf);
        try testing.expectEqual(@as(usize, 16 + 128), n);
        const eout = std.mem.bytesToValue(FuseEntryOut, resp_buf[16..144]);
        const rl_req = buildFuseReq(&req_buf, FUSE_READLINK, 7, eout.nodeid, &.{});
        const rl_n = srv.handle(rl_req, &resp_buf);
        try testing.expectEqualStrings("file.txt", resp_buf[16..rl_n]);
    }

    // 5. FUSE_RENAME "sub/file.txt" -> "moved.txt" at root
    {
        var body: [64]u8 = undefined;
        const rin = FuseRenameIn{ .newdir = FUSE_ROOT_ID };
        @memcpy(body[0..8], std.mem.asBytes(&rin));
        const names = "file.txt\x00moved.txt\x00";
        @memcpy(body[8 .. 8 + names.len], names);
        const req = buildFuseReq(&req_buf, FUSE_RENAME, 8, sub_id, body[0 .. 8 + names.len]);
        const n = srv.handle(req, &resp_buf);
        try testing.expectEqual(@as(usize, 16), n);
        try testing.expectEqual(@as(i32, 0), std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]).err);
        try std.Io.Dir.cwd().access(io, root ++ "/moved.txt", .{});
    }

    // 6. Path escape and read-only checks.
    {
        const bad = buildFuseReq(&req_buf, FUSE_LOOKUP, 9, FUSE_ROOT_ID, "..\x00");
        const n = srv.handle(bad, &resp_buf);
        try testing.expectEqual(@as(usize, 16), n);
        try testing.expectEqual(-L_EACCES, std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]).err);

        srv.read_only = true;
        const ro = buildFuseReq(&req_buf, FUSE_UNLINK, 10, FUSE_ROOT_ID, "moved.txt\x00");
        const rn = srv.handle(ro, &resp_buf);
        try testing.expectEqual(@as(usize, 16), rn);
        try testing.expectEqual(-L_EROFS, std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]).err);
        srv.read_only = false;
    }

    // 7. FUSE_LSEEK Linux SEEK_DATA (3) vs SEEK_HOLE (4) translation and invalid whence rejection.
    {
        // Re-open moved.txt via resolveNodeParent + opOpen, setattr size, and test lseek.
        const open_in = FuseOpenIn{ .flags = L_O_RDWR, .open_flags = 0 };
        const open_req = buildFuseReq(&req_buf, FUSE_OPEN, 11, file_id, std.mem.asBytes(&open_in));
        const open_n = srv.handle(open_req, &resp_buf);
        try testing.expectEqual(@as(usize, 32), open_n);
        try testing.expectEqual(@as(i32, 0), std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]).err);
        const seek_fh = std.mem.bytesToValue(FuseOpenOut, resp_buf[16..32]).fh;

        // Linux SEEK_DATA (3) at offset 0 on non-empty file returns 0 (start of data).
        const data_in = FuseLseekIn{ .fh = seek_fh, .offset = 0, .whence = 3, .padding = 0 };
        const data_req = buildFuseReq(&req_buf, FUSE_LSEEK, 12, file_id, std.mem.asBytes(&data_in));
        const data_n = srv.handle(data_req, &resp_buf);
        try testing.expectEqual(@as(usize, 24), data_n);
        try testing.expectEqual(@as(i32, 0), std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]).err);
        try testing.expectEqual(@as(u64, 0), std.mem.bytesToValue(FuseLseekOut, resp_buf[16..24]).offset);

        // Linux SEEK_HOLE (4) at offset 0 returns EOF (16 = len("hello virtio-fs!")).
        const hole_in = FuseLseekIn{ .fh = seek_fh, .offset = 0, .whence = 4, .padding = 0 };
        const hole_req = buildFuseReq(&req_buf, FUSE_LSEEK, 13, file_id, std.mem.asBytes(&hole_in));
        const hole_n = srv.handle(hole_req, &resp_buf);
        try testing.expectEqual(@as(usize, 24), hole_n);
        try testing.expectEqual(@as(i32, 0), std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]).err);
        try testing.expectEqual(@as(u64, 16), std.mem.bytesToValue(FuseLseekOut, resp_buf[16..24]).offset);

        // Invalid whence must return -EINVAL.
        const bad_in = FuseLseekIn{ .fh = seek_fh, .offset = 0, .whence = 99, .padding = 0 };
        const bad_req = buildFuseReq(&req_buf, FUSE_LSEEK, 14, file_id, std.mem.asBytes(&bad_in));
        const bad_n = srv.handle(bad_req, &resp_buf);
        try testing.expectEqual(@as(usize, 16), bad_n);
        try testing.expectEqual(-L_EINVAL, std.mem.bytesToValue(FuseOutHeader, resp_buf[0..16]).err);
    }
}

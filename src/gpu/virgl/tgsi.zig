//! TGSI (text) → Metal Shading Language translator.
//!
//! The guest mesa virgl driver serializes shaders as TGSI *text* (via
//! tgsi_dump) and ships that string in the create_object SHADER command.
//! This module parses that text and emits MSL, so guest OpenGL shaders run
//! as real Metal functions instead of the fixed-function passthrough
//! stand-in.
//!
//! Scope grows opcode-by-opcode. The first slice handles the passthrough
//! shape (DCL IN/OUT with semantics, full-register MOV, END) which is what
//! trivial vertex/fragment programs reduce to; it is validated by compiling
//! the emitted MSL on a real Metal device. More opcodes (MUL/ADD/MAD/DP4,
//! swizzles, CONST/TEMP/IMM, samplers) land in later passes.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Stage = enum { vertex, fragment, geometry, tess_ctrl, tess_eval, compute };

pub const RegFile = enum { in, out, temp, constant, immediate, sampler, system, unknown };

pub const Semantic = enum { position, color, generic, psize, fog, instanceid, vertexid, other };

pub const Operand = struct {
    file: RegFile,
    index: u32,
    /// For CONST 2D addressing CONST[dim][index]: dim is the uniform-buffer
    /// binding (0 = the default/inline block at buffer(1)); index is the
    /// element. Non-CONST operands leave dim = 0.
    dim: u32 = 0,
    /// Swizzle (src) or writemask (dst) as up to 4 component chars.
    swz: [4]u8 = .{ 'x', 'y', 'z', 'w' },
    swz_len: u8 = 4,
    negate: bool = false,
    abs_val: bool = false,

    /// The swizzle padded to 4 chars (TGSI replicates the last component).
    pub fn swz4(self: Operand) [4]u8 {
        var out = self.swz;
        var i: usize = self.swz_len;
        const last = if (self.swz_len > 0) self.swz[self.swz_len - 1] else 'x';
        while (i < 4) : (i += 1) out[i] = last;
        return out;
    }
};

pub const Decl = struct {
    file: RegFile,
    index: u32,
    semantic: Semantic = .other,
    semantic_index: u32 = 0,
};

pub const Op = enum(u8) {
    end,
    ret,
    if_op,
    uif,
    else_op,
    endif,
    kill,
    kill_if,
    mov,
    add,
    sub,
    mul,
    div,
    mad,
    dp2,
    dp3,
    dp4,
    max,
    min,
    rcp,
    rsq,
    frc,
    flr,
    abs,
    sqrt,
    tex,
    txb,
    txl,
    txf,
    cmp,
    ucmp,
    lrp,
    slt,
    sge,
    seq,
    sne,
    fslt,
    fsge,
    fseq,
    fsne,
    pow,
    ex2,
    lg2,
    sin,
    cos,
    trunc,
    round,
    ssg,
    ddx,
    ddy,
    ceil,
    xpd,
    nrm,
    dst,
    lit,
    i2f,
    u2f,
    f2i,
    f2u,
    ineg,
    iabs,
    uadd,
    umul,
    umad,
    ishr,
    ushr,
    shl,
    and_op,
    or_op,
    xor_op,
    not_op,
    islt,
    isge,
    uslt,
    usge,
    useq,
    usne,
    imax,
    imin,
    umax,
    umin,
    unsupported,
};

const op_map = std.StaticStringMap(Op).initComptime(.{
    .{ "END", .end },
    .{ "RET", .ret },
    .{ "IF", .if_op },
    .{ "UIF", .uif },
    .{ "ELSE", .else_op },
    .{ "ENDIF", .endif },
    .{ "KILL", .kill },
    .{ "KILL_IF", .kill_if },
    .{ "MOV", .mov },
    .{ "ADD", .add },
    .{ "SUB", .sub },
    .{ "MUL", .mul },
    .{ "DIV", .div },
    .{ "MAD", .mad },
    .{ "DP2", .dp2 },
    .{ "DP3", .dp3 },
    .{ "DP4", .dp4 },
    .{ "MAX", .max },
    .{ "MIN", .min },
    .{ "RCP", .rcp },
    .{ "RSQ", .rsq },
    .{ "FRC", .frc },
    .{ "FLR", .flr },
    .{ "ABS", .abs },
    .{ "SQRT", .sqrt },
    .{ "TEX", .tex },
    .{ "TXB", .txb },
    .{ "TXL", .txl },
    .{ "TXF", .txf },
    .{ "CMP", .cmp },
    .{ "UCMP", .ucmp },
    .{ "LRP", .lrp },
    .{ "SLT", .slt },
    .{ "SGE", .sge },
    .{ "SEQ", .seq },
    .{ "SNE", .sne },
    .{ "FSLT", .fslt },
    .{ "FSGE", .fsge },
    .{ "FSEQ", .fseq },
    .{ "FSNE", .fsne },
    .{ "POW", .pow },
    .{ "EX2", .ex2 },
    .{ "LG2", .lg2 },
    .{ "SIN", .sin },
    .{ "COS", .cos },
    .{ "TRUNC", .trunc },
    .{ "ROUND", .round },
    .{ "SSG", .ssg },
    .{ "DDX", .ddx },
    .{ "DDY", .ddy },
    .{ "CEIL", .ceil },
    .{ "XPD", .xpd },
    .{ "NRM", .nrm },
    .{ "DST", .dst },
    .{ "LIT", .lit },
    .{ "I2F", .i2f },
    .{ "U2F", .u2f },
    .{ "F2I", .f2i },
    .{ "F2U", .f2u },
    .{ "INEG", .ineg },
    .{ "IABS", .iabs },
    .{ "UADD", .uadd },
    .{ "UMUL", .umul },
    .{ "UMAD", .umad },
    .{ "ISHR", .ishr },
    .{ "USHR", .ushr },
    .{ "SHL", .shl },
    .{ "AND", .and_op },
    .{ "OR", .or_op },
    .{ "XOR", .xor_op },
    .{ "NOT", .not_op },
    .{ "ISLT", .islt },
    .{ "ISGE", .isge },
    .{ "USLT", .uslt },
    .{ "USGE", .usge },
    .{ "USEQ", .useq },
    .{ "USNE", .usne },
    .{ "IMAX", .imax },
    .{ "IMIN", .imin },
    .{ "UMAX", .umax },
    .{ "UMIN", .umin },
});

pub const Instr = struct {
    op: [16]u8 = @as([16]u8, @splat(0)),
    op_len: usize = 0,
    tag: Op = .unsupported,
    saturate: bool = false,
    dst: ?Operand = null,
    srcs: [4]Operand = undefined,
    nsrc: usize = 0,

    pub fn opName(self: *const Instr) []const u8 {
        return self.op[0..self.op_len];
    }
};

pub const Error = error{
    NoHeader,
    TooManyDecls,
    TooManyInstrs,
    Malformed,
} || Allocator.Error;

pub const MAX_DECLS = 32;
pub const MAX_INSTRS = 256;

/// Parsed TGSI program.
pub const Program = struct {
    stage: Stage,
    in_decls: [MAX_DECLS]Decl = undefined,
    n_in: usize = 0,
    out_decls: [MAX_DECLS]Decl = undefined,
    n_out: usize = 0,
    instrs: [MAX_INSTRS]Instr = undefined,
    n_instr: usize = 0,
    /// Highest TEMP index referenced (-1 = none); temps are emitted as
    /// local float4 t0..tN.
    max_temp: i64 = -1,
    /// Parsed IMM immediates, held as RAW 32-BIT PATTERNS (emitted as
    /// float4 immK via as_type). TGSI immediates come in FLT32/UINT32/INT32
    /// flavours and an integer-typed one routinely carries a float bit
    /// pattern (e.g. `IMM[0] UINT32 {1065353216}` is 1.0f); keeping bits
    /// makes every flavour exact and survives round-tripping.
    imms: [MAX_IMM][4]u32 = undefined,
    imm_present: [MAX_IMM]bool = @as([MAX_IMM]bool, @splat(false)),
    /// Whether any CONST[] was referenced (needs a uniform buffer binding).
    uses_const: bool = false,
    uses_sampler: bool = false,
    uses_instance_id: bool = false,
    uses_vertex_id: bool = false,
    /// Bitmask of referenced UBO dims (bit d => CONST[d][..] used, d>=1).
    /// Dim 0 is the default inline block (uses_const).
    ubo_used: u16 = 0,
    /// Semantic of each declared SV[n] system-value register.
    sv_semantic: [MAX_DECLS]Semantic = @splat(.other),
    /// Index of the OUT[n] register with POSITION semantic (O(1) lookup).
    pos_out_index: ?u32 = null,
};

pub const MAX_IMM = 64;
const emit_scratch_bytes = 4 * 1024;

fn parseFile(s: []const u8) RegFile {
    if (std.mem.eql(u8, s, "IN")) return .in;
    if (std.mem.eql(u8, s, "OUT")) return .out;
    if (std.mem.eql(u8, s, "TEMP")) return .temp;
    if (std.mem.eql(u8, s, "CONST")) return .constant;
    if (std.mem.eql(u8, s, "IMM")) return .immediate;
    if (std.mem.eql(u8, s, "SAMP")) return .sampler;
    if (std.mem.eql(u8, s, "SV")) return .system;
    return .unknown;
}

fn parseSemantic(s: []const u8) Semantic {
    if (std.mem.startsWith(u8, s, "POSITION")) return .position;
    if (std.mem.startsWith(u8, s, "COLOR")) return .color;
    if (std.mem.startsWith(u8, s, "GENERIC")) return .generic;
    if (std.mem.startsWith(u8, s, "PSIZE")) return .psize;
    if (std.mem.startsWith(u8, s, "FOG")) return .fog;
    if (std.mem.startsWith(u8, s, "INSTANCEID")) return .instanceid;
    if (std.mem.startsWith(u8, s, "VERTEXID")) return .vertexid;
    return .other;
}

/// Parse a register reference "[-|]FILE[idx][.swz][|]" into an Operand,
/// capturing negate/abs modifiers and the swizzle/writemask. Returns null
/// if it does not look like a register reference.
fn parseOperand(token_in: []const u8) ?Operand {
    var token = std.mem.trim(u8, token_in, " \t");
    var negate = false;
    var abs_val = false;
    if (token.len > 0 and token[0] == '-') {
        negate = true;
        token = token[1..];
    }
    if (token.len >= 2 and token[0] == '|' and token[token.len - 1] == '|') {
        abs_val = true;
        token = token[1 .. token.len - 1];
    }

    const lb = std.mem.indexOfScalar(u8, token, '[') orelse return null;
    const rb = std.mem.indexOfScalar(u8, token, ']') orelse return null;
    if (rb <= lb + 1) return null;
    const file = parseFile(token[0..lb]);
    const first = std.fmt.parseInt(u32, token[lb + 1 .. rb], 10) catch return null;

    var op = Operand{ .file = file, .index = first, .negate = negate, .abs_val = abs_val };

    // Second bracket => 2D CONST[dim][index]: first is the buffer dim.
    var after = rb + 1;
    if (after < token.len and token[after] == '[') {
        if (std.mem.indexOfScalarPos(u8, token, after, ']')) |rb2| {
            if (rb2 > after + 1) {
                const second = std.fmt.parseInt(u32, token[after + 1 .. rb2], 10) catch return null;
                op.dim = first;
                op.index = second;
                after = rb2 + 1;
            }
        }
    }

    // Optional ".swz" after the (last) closing bracket.
    if (after < token.len and token[after] == '.') {
        const swz = token[after + 1 ..];
        var n: u8 = 0;
        for (swz) |c| {
            const norm: u8 = switch (c) {
                'x', 'r' => 'x',
                'y', 'g' => 'y',
                'z', 'b' => 'z',
                'w', 'a' => 'w',
                else => break,
            };
            if (n >= 4) break;
            op.swz[n] = norm;
            n += 1;
        }
        if (n > 0) op.swz_len = n;
    }
    return op;
}

/// Strip a leading "N:" instruction number and surrounding whitespace.
fn stripLeadingNumber(line: []const u8) []const u8 {
    var s = std.mem.trim(u8, line, " \t");
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        const head = s[0..colon];
        var all_digit = head.len > 0;
        for (head) |c| {
            if (c < '0' or c > '9') {
                all_digit = false;
                break;
            }
        }
        if (all_digit) s = std.mem.trim(u8, s[colon + 1 ..], " \t");
    }
    return s;
}

/// Parse TGSI text into a Program.
pub fn parse(text: []const u8) Error!Program {
    var prog: Program = undefined;
    try parseInto(&prog, text);
    return prog;
}

/// Parse TGSI directly into caller-provided storage.
pub fn parseInto(prog: *Program, text: []const u8) Error!void {
    if (!std.unicode.utf8ValidateSlice(text)) return Error.Malformed;

    // Field defaults apply (n_* = 0, uses_* = false); `undefined` would
    // leave the bool flags as garbage when never set by trackOperand.
    prog.* = .{ .stage = .vertex };

    var have_header = false;

    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;

        if (!have_header) {
            if (std.mem.eql(u8, line, "VERT")) {
                prog.stage = .vertex;
                have_header = true;
            } else if (std.mem.eql(u8, line, "FRAG")) {
                prog.stage = .fragment;
                have_header = true;
            } else if (std.mem.eql(u8, line, "GEOM")) {
                prog.stage = .geometry;
                have_header = true;
            } else if (std.mem.eql(u8, line, "COMP")) {
                prog.stage = .compute;
                have_header = true;
            } else {
                return Error.NoHeader;
            }
            continue;
        }

        if (std.mem.startsWith(u8, line, "DCL ")) {
            try parseDecl(prog, line[4..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "IMM")) {
            parseImm(prog, line);
            continue;
        }
        if (std.mem.startsWith(u8, line, "PROPERTY")) continue;

        try parseInstr(prog, stripLeadingNumber(line));
    }

    if (!have_header) return Error.NoHeader;
}

fn parseDecl(prog: *Program, rest: []const u8) Error!void {
    var parts = std.mem.tokenizeScalar(u8, rest, ',');
    const reg = std.mem.trim(u8, parts.next() orelse return Error.Malformed, " \t");
    const operand = parseOperand(reg) orelse return; // ignore non-register decls

    var decl = Decl{ .file = operand.file, .index = operand.index };
    if (parts.next()) |sem_raw| {
        const sem = std.mem.trim(u8, sem_raw, " \t");
        decl.semantic = parseSemantic(sem);
        if (std.mem.indexOfScalar(u8, sem, '[')) |lb| {
            if (std.mem.indexOfScalar(u8, sem, ']')) |rb| {
                if (rb > lb + 1) decl.semantic_index = std.fmt.parseInt(u32, sem[lb + 1 .. rb], 10) catch 0;
            }
        }
    }

    switch (operand.file) {
        .in => {
            if (prog.n_in >= MAX_DECLS) return Error.TooManyDecls;
            prog.in_decls[prog.n_in] = decl;
            prog.n_in += 1;
        },
        .out => {
            if (prog.n_out >= MAX_DECLS) return Error.TooManyDecls;
            prog.out_decls[prog.n_out] = decl;
            prog.n_out += 1;
            if (decl.semantic == .position) prog.pos_out_index = decl.index;
        },
        .system => {
            if (operand.index < MAX_DECLS) prog.sv_semantic[operand.index] = decl.semantic;
            if (decl.semantic == .instanceid) prog.uses_instance_id = true;
            if (decl.semantic == .vertexid) prog.uses_vertex_id = true;
        },
        else => {},
    }
}

/// Parse "IMM[k] FLT32 { a, b, c, d }" into prog.imms[k].
fn parseImm(prog: *Program, line: []const u8) void {
    const lb = std.mem.indexOfScalar(u8, line, '[') orelse return;
    const rb = std.mem.indexOfScalar(u8, line, ']') orelse return;
    if (rb <= lb + 1) return;
    const idx = std.fmt.parseInt(usize, line[lb + 1 .. rb], 10) catch return;
    if (idx >= MAX_IMM) return;

    const ob = std.mem.indexOfScalar(u8, line, '{') orelse return;
    const cb = std.mem.indexOfScalar(u8, line, '}') orelse return;
    if (cb <= ob + 1) return;

    // The type token sits between "IMM[k]" and "{": FLT32 | UINT32 | INT32.
    // Integer flavours are literal bit patterns; only FLT32 is a decimal.
    const type_tok = std.mem.trim(u8, line[rb + 1 .. ob], " \t");
    const is_float = std.mem.indexOf(u8, type_tok, "FLT") != null;

    var vals = [_]u32{ 0, 0, 0, 0 };
    var it = std.mem.tokenizeAny(u8, line[ob + 1 .. cb], ", \t");
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i >= 4) break;
        vals[i] = if (is_float)
            @bitCast(std.fmt.parseFloat(f32, tok) catch 0)
        else if (std.fmt.parseInt(u32, tok, 10)) |u|
            u
        else |_| if (std.fmt.parseInt(i32, tok, 10)) |sv|
            @bitCast(sv)
        else |_|
            0;
    }
    prog.imms[idx] = vals;
    prog.imm_present[idx] = true;
}

fn trackOperand(prog: *Program, o: Operand) void {
    switch (o.file) {
        .temp => if (@as(i64, o.index) > prog.max_temp) {
            prog.max_temp = @intCast(o.index);
        },
        .constant => if (o.dim == 0) {
            prog.uses_const = true;
        } else if (o.dim < 16) {
            prog.ubo_used |= (@as(u16, 1) << @intCast(o.dim));
        },
        .sampler => prog.uses_sampler = true,
        .system => if (o.index < MAX_DECLS) {
            switch (prog.sv_semantic[o.index]) {
                .instanceid => prog.uses_instance_id = true,
                .vertexid => prog.uses_vertex_id = true,
                else => {},
            }
        },
        else => {},
    }
}

fn supportsSaturate(tag: Op) bool {
    return switch (tag) {
        .end,
        .ret,
        .if_op,
        .uif,
        .else_op,
        .endif,
        .kill,
        .kill_if,
        .f2i,
        .f2u,
        .ineg,
        .iabs,
        .uadd,
        .umul,
        .umad,
        .ishr,
        .ushr,
        .shl,
        .and_op,
        .or_op,
        .xor_op,
        .not_op,
        .islt,
        .isge,
        .uslt,
        .usge,
        .useq,
        .usne,
        .fslt,
        .fsge,
        .fseq,
        .fsne,
        .ucmp,
        .imax,
        .imin,
        .umax,
        .umin,
        .unsupported,
        => false,
        else => true,
    };
}

fn parseInstr(prog: *Program, body: []const u8) Error!void {
    if (prog.n_instr >= MAX_INSTRS) return Error.TooManyInstrs;

    const sp = std.mem.indexOfScalar(u8, body, ' ') orelse body.len;
    const op = std.mem.trim(u8, body[0..sp], " \t");
    if (op.len == 0) return;

    var instr = Instr{};
    const n = @min(op.len, instr.op.len);
    @memcpy(instr.op[0..n], op[0..n]);
    instr.op_len = n;
    if (op_map.get(op)) |tag| {
        instr.tag = tag;
    } else if (std.mem.endsWith(u8, op, "_SAT")) {
        const stripped = op[0 .. op.len - 4];
        if (op_map.get(stripped)) |tag| {
            if (supportsSaturate(tag)) {
                instr.tag = tag;
                instr.saturate = true;
            }
        }
    }

    if (sp < body.len) {
        var operands = std.mem.tokenizeScalar(u8, body[sp..], ',');
        var first = true;
        while (operands.next()) |o_raw| {
            const o = std.mem.trim(u8, o_raw, " \t");
            const operand = parseOperand(o);
            if (first) {
                instr.dst = operand;
                first = false;
            } else if (operand) |op_val| {
                if (instr.nsrc < instr.srcs.len) {
                    instr.srcs[instr.nsrc] = op_val;
                    instr.nsrc += 1;
                }
            }
        }
    }

    if (instr.dst) |d| trackOperand(prog, d);
    for (instr.srcs[0..instr.nsrc]) |s| trackOperand(prog, s);

    prog.instrs[prog.n_instr] = instr;
    prog.n_instr += 1;
}

// =============================================================================
// MSL emission
// =============================================================================

/// A translated shader ready to hand to Metal.
pub const Msl = struct {
    source: [:0]u8, // owned by caller
    entry: []const u8, // static string
    stage: Stage,

    pub fn deinit(self: *Msl, alloc: Allocator) void {
        alloc.free(self.source);
    }
};

/// Append formatted text to the buffer.
fn app(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, comptime fmt: []const u8, args: anytype) !void {
    try w.print(alloc, fmt, args);
}

/// Append a literal slice directly without format-string overhead.
fn lit(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, s: []const u8) !void {
    try w.appendSlice(alloc, s);
}

/// Write the MSL base name (no swizzle/modifiers) for an operand.
fn appendBase(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program, o: Operand) !void {
    switch (o.file) {
        .in => try app(w, alloc, "in.a{d}", .{o.index}),
        .out => {
            if (prog.stage == .fragment) {
                try app(w, alloc, "out{d}", .{o.index});
            } else if (prog.pos_out_index != null and prog.pos_out_index.? == o.index) {
                try lit(w, alloc, "out.position");
            } else {
                try app(w, alloc, "out.g{d}", .{o.index});
            }
        },
        .temp => try app(w, alloc, "t{d}", .{o.index}),
        .immediate => try app(w, alloc, "imm{d}", .{o.index}),
        .constant => if (o.dim == 0) {
            try app(w, alloc, "c[{d}]", .{o.index});
        } else {
            try app(w, alloc, "c{d}[{d}]", .{ o.dim, o.index });
        },
        .system => {
            const sem = if (o.index < prog.sv_semantic.len) prog.sv_semantic[o.index] else Semantic.other;
            switch (sem) {
                .instanceid => try lit(w, alloc, "float4(float(vs_iid))"),
                .vertexid => try lit(w, alloc, "float4(float(vs_vid))"),
                else => try lit(w, alloc, "float4(0.0)"),
            }
        },
        else => try lit(w, alloc, "float4(0.0)"),
    }
}

/// Write a source operand as a float4 expression: base.swizzle with
/// optional abs()/negate applied.
fn appendSrc(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program, o: Operand) !void {
    if (o.negate) try lit(w, alloc, "(-");
    if (o.abs_val) try lit(w, alloc, "abs(");
    try appendBase(w, alloc, prog, o);
    const s = o.swz4();
    const dot_swz = [5]u8{ '.', s[0], s[1], s[2], s[3] };
    try lit(w, alloc, &dot_swz);
    if (o.abs_val) try lit(w, alloc, ")");
    if (o.negate) try lit(w, alloc, ")");
}

/// Write the dst writemask (its swz chars).
fn appendMask(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, o: Operand) !void {
    try lit(w, alloc, o.swz[0..o.swz_len]);
}

fn requiredSourceCount(tag: Op) u8 {
    return switch (tag) {
        .mov, .rcp, .rsq, .frc, .flr, .abs, .sqrt, .ex2, .lg2, .sin, .cos, .trunc, .round, .ssg, .ddx, .ddy, .ceil, .nrm, .lit, .i2f, .u2f, .f2i, .f2u, .ineg, .iabs, .not_op => 1,
        .mad, .cmp, .ucmp, .lrp, .umad => 3,
        else => 2,
    };
}

fn appendRhs(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program, instr: *const Instr) !void {
    const s = instr.srcs;
    switch (instr.tag) {
        // --- integer / bitwise ops (registers reinterpreted via as_type) ---
        .i2f => {
            try lit(w, alloc, "float4(as_type<int4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, "))");
        },
        .u2f => {
            try lit(w, alloc, "float4(as_type<uint4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, "))");
        },
        .f2i => {
            try lit(w, alloc, "as_type<float4>(int4(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, "))");
        },
        .f2u => {
            try lit(w, alloc, "as_type<float4>(uint4(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, "))");
        },
        .ineg => {
            try lit(w, alloc, "as_type<float4>(-as_type<int4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, "))");
        },
        .iabs => {
            try lit(w, alloc, "as_type<float4>(abs(as_type<int4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")))");
        },
        .not_op => {
            try lit(w, alloc, "as_type<float4>(~as_type<uint4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, "))");
        },
        .islt, .isge, .uslt, .usge, .useq, .usne => |tag| {
            const ty = if (tag == .islt or tag == .isge) "int4" else "uint4";
            const cmp = switch (tag) {
                .islt, .uslt => "<",
                .isge, .usge => ">=",
                .useq => "==",
                .usne => "!=",
                else => unreachable,
            };
            // true -> 0xFFFFFFFF (int -1), false -> 0, per TGSI integer set-ops.
            try app(w, alloc, "as_type<float4>(-int4(as_type<{s}>(", .{ty});
            try appendSrc(w, alloc, prog, s[0]);
            try app(w, alloc, ") {s} as_type<{s}>(", .{ cmp, ty });
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ")))");
        },
        .fslt, .fsge, .fseq, .fsne => |tag| {
            const cmp = switch (tag) {
                .fslt => "<",
                .fsge => ">=",
                .fseq => "==",
                .fsne => "!=",
                else => unreachable,
            };
            // Native-integer float comparison: true -> 0xFFFFFFFF, false -> 0.
            try lit(w, alloc, "as_type<float4>(-int4((");
            try appendSrc(w, alloc, prog, s[0]);
            try app(w, alloc, ") {s} (", .{cmp});
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ")))");
        },
        .umad => {
            try lit(w, alloc, "as_type<float4>(as_type<uint4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ") * as_type<uint4>(");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ") + as_type<uint4>(");
            try appendSrc(w, alloc, prog, s[2]);
            try lit(w, alloc, "))");
        },
        .uadd, .umul, .shl, .ishr, .ushr, .and_op, .or_op, .xor_op => |tag| {
            const ty = if (tag == .ishr) "int4" else "uint4";
            const mcop = switch (tag) {
                .uadd => "+",
                .umul => "*",
                .shl => "<<",
                .ishr, .ushr => ">>",
                .and_op => "&",
                .or_op => "|",
                .xor_op => "^",
                else => unreachable,
            };
            try app(w, alloc, "as_type<float4>(as_type<{s}>(", .{ty});
            try appendSrc(w, alloc, prog, s[0]);
            try app(w, alloc, ") {s} as_type<{s}>(", .{ mcop, ty });
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, "))");
        },
        .imax, .imin, .umax, .umin => |tag| {
            const ty = if (tag == .imax or tag == .imin) "int4" else "uint4";
            const mcop = if (tag == .imax or tag == .umax) "max" else "min";
            try app(w, alloc, "as_type<float4>({s}(as_type<{s}>(", .{ mcop, ty });
            try appendSrc(w, alloc, prog, s[0]);
            try app(w, alloc, "), as_type<{s}>(", .{ty});
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ")))");
        },
        .ceil => {
            try lit(w, alloc, "ceil(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .xpd => {
            try lit(w, alloc, "float4(cross((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xyz, (");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ").xyz), 1.0)");
        },
        .nrm => {
            try lit(w, alloc, "float4(normalize((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xyz), 1.0)");
        },
        .dst => {
            try lit(w, alloc, "float4(1.0, (");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").y * (");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ").y, (");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").z, (");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ").w)");
        },
        .lit => {
            try lit(w, alloc, "float4(1.0, max((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x, 0.0), ((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x > 0.0 ? pow(max((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").y, 0.0), clamp((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").w, -128.0, 128.0)) : 0.0), 1.0)");
        },
        .cmp => {
            try lit(w, alloc, "select(");
            try appendSrc(w, alloc, prog, s[2]);
            try lit(w, alloc, ", ");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ", (");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ") < 0.0f)");
        },
        .ucmp => {
            try lit(w, alloc, "select(");
            try appendSrc(w, alloc, prog, s[2]);
            try lit(w, alloc, ", ");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ", as_type<uint4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ") != uint4(0))");
        },
        .lrp => {
            try lit(w, alloc, "mix(");
            try appendSrc(w, alloc, prog, s[2]);
            try lit(w, alloc, ", ");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ", ");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .slt, .sge, .seq, .sne => |tag| {
            const cmp = switch (tag) {
                .slt => "<",
                .sge => ">=",
                .seq => "==",
                .sne => "!=",
                else => unreachable,
            };
            try lit(w, alloc, "float4((");
            try appendSrc(w, alloc, prog, s[0]);
            try app(w, alloc, ") {s} (", .{cmp});
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, "))");
        },
        .pow => {
            try lit(w, alloc, "float4(pow((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x, (");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ").x))");
        },
        .ex2 => {
            try lit(w, alloc, "float4(exp2((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x))");
        },
        .lg2 => {
            try lit(w, alloc, "float4(log2((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x))");
        },
        .sin => {
            try lit(w, alloc, "float4(sin((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x))");
        },
        .cos => {
            try lit(w, alloc, "float4(cos((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x))");
        },
        .trunc => {
            try lit(w, alloc, "trunc(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .round => {
            try lit(w, alloc, "rint(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .ssg => {
            try lit(w, alloc, "sign(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .ddx => {
            try lit(w, alloc, "dfdx(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .ddy => {
            try lit(w, alloc, "dfdy(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .tex => {
            try lit(w, alloc, "tex0.sample(smp0, (");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xy)");
        },
        .txb => {
            try lit(w, alloc, "tex0.sample(smp0, (");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xy, bias((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").w))");
        },
        .txl => {
            try lit(w, alloc, "tex0.sample(smp0, (");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xy, level((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").w))");
        },
        .txf => {
            try lit(w, alloc, "tex0.read(uint2(as_type<int4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xy), uint(as_type<int4>(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").w))");
        },
        .mov => try appendSrc(w, alloc, prog, s[0]),
        .add => {
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, " + ");
            try appendSrc(w, alloc, prog, s[1]);
        },
        .sub => {
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, " - ");
            try appendSrc(w, alloc, prog, s[1]);
        },
        .mul => {
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, " * ");
            try appendSrc(w, alloc, prog, s[1]);
        },
        .div => {
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, " / ");
            try appendSrc(w, alloc, prog, s[1]);
        },
        .mad => {
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, " * ");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, " + ");
            try appendSrc(w, alloc, prog, s[2]);
        },
        .max, .min => |tag| {
            try lit(w, alloc, if (tag == .max) "max(" else "min(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ", ");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ")");
        },
        .dp4 => {
            try lit(w, alloc, "float4(dot(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ", ");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, "))");
        },
        .dp3 => {
            try lit(w, alloc, "float4(dot((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xyz, (");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ").xyz))");
        },
        .dp2 => {
            try lit(w, alloc, "float4(dot((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").xy, (");
            try appendSrc(w, alloc, prog, s[1]);
            try lit(w, alloc, ").xy))");
        },
        .rcp => {
            try lit(w, alloc, "float4(1.0/(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x)");
        },
        .rsq => {
            try lit(w, alloc, "float4(rsqrt((");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ").x))");
        },
        .sqrt => {
            try lit(w, alloc, "sqrt(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .frc => {
            try lit(w, alloc, "fract(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .flr => {
            try lit(w, alloc, "floor(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        .abs => {
            try lit(w, alloc, "abs(");
            try appendSrc(w, alloc, prog, s[0]);
            try lit(w, alloc, ")");
        },
        else => {},
    }
}

/// Emit TEMP/IMM local declarations at the top of the function body.
fn emitLocals(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program) !void {
    var t: i64 = 0;
    while (t <= prog.max_temp) : (t += 1) {
        try app(w, alloc, "    float4 t{d} = float4(0.0);\n", .{t});
    }
    for (prog.imms[0..], 0..) |vals, k| {
        if (!prog.imm_present[k]) continue;
        // Bit-exact: printing a float32 as decimal loses the low bits (a
        // 1.0f pattern of 1065353216 came back as 1065353200, which put ~1e9
        // in a position's w and collapsed every vertex to a point).
        try app(
            w,
            alloc,
            "    float4 imm{d} = float4(as_type<float>(0x{x:0>8}u), as_type<float>(0x{x:0>8}u), as_type<float>(0x{x:0>8}u), as_type<float>(0x{x:0>8}u));\n",
            .{ k, vals[0], vals[1], vals[2], vals[3] },
        );
    }
}

/// Translate a parsed program to MSL. Only the MOV subset is emitted;
/// unsupported opcodes become comments so the shader still compiles.
pub fn emit(alloc: Allocator, prog: *const Program) Error!Msl {
    std.debug.assert(prog.n_instr <= MAX_INSTRS);
    std.debug.assert(prog.n_in <= MAX_DECLS and prog.n_out <= MAX_DECLS);
    var stack_allocator_buffer: [emit_scratch_bytes]u8 = undefined;
    var stack_allocator: std.heap.BufferFirstAllocator = .init(&stack_allocator_buffer, alloc);
    const temp_alloc = stack_allocator.allocator();
    var w: std.ArrayListUnmanaged(u8) = .empty;
    defer w.deinit(temp_alloc);

    try w.ensureTotalCapacity(temp_alloc, 512);
    try lit(&w, temp_alloc, "#include <metal_stdlib>\nusing namespace metal;\n");

    if (prog.stage == .vertex) {
        try emitVertex(&w, temp_alloc, prog);
        return .{ .source = try alloc.dupeSentinel(u8, w.items, 0), .entry = "vs_main", .stage = .vertex };
    } else if (prog.stage == .fragment) {
        try emitFragment(&w, temp_alloc, prog);
        return .{ .source = try alloc.dupeSentinel(u8, w.items, 0), .entry = "fs_main", .stage = .fragment };
    }
    return Error.Malformed;
}

/// Emit a `constant float4* cN [[buffer(1+N)]]` param for each referenced
/// UBO dim (CONST[N][..], N>=1). buffer(1) is reserved for the inline
/// default block, so UBO dim N maps to buffer(1+N).
fn emitUboParams(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program, need_comma: *bool) !void {
    var mask = prog.ubo_used >> 1;
    var d: u5 = 1;
    while (mask != 0) : (d += 1) {
        if ((mask & 1) != 0) {
            if (need_comma.*) try lit(w, alloc, ", ");
            try app(w, alloc, "constant float4* c{d} [[buffer({d})]]", .{ d, d + 1 });
            need_comma.* = true;
        }
        mask >>= 1;
    }
}

fn emitVertex(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program) !void {
    const has_in = prog.n_in > 0;
    if (has_in) {
        try lit(w, alloc, "struct VSIn {\n");
        for (prog.in_decls[0..prog.n_in]) |d| {
            try app(w, alloc, "    float4 a{d} [[attribute({d})]];\n", .{ d.index, d.index });
        }
        try lit(w, alloc, "};\n");
    }

    try lit(w, alloc, "struct VSOut {\n");
    var has_position = false;
    for (prog.out_decls[0..prog.n_out]) |d| {
        if (d.semantic == .position) {
            try lit(w, alloc, "    float4 position [[position]];\n");
            has_position = true;
        } else {
            // Varying linkage keys on the SEMANTIC index (GENERIC[n]),
            // not the register index — the FS declares its own registers.
            try app(w, alloc, "    float4 g{d} [[user(locn{d})]];\n", .{ d.index, d.semantic_index });
        }
    }
    if (!has_position) try lit(w, alloc, "    float4 position [[position]];\n");
    try lit(w, alloc, "};\n");

    try lit(w, alloc, "vertex VSOut vs_main(");
    var need_comma = false;
    if (has_in) {
        try lit(w, alloc, "VSIn in [[stage_in]]");
        need_comma = true;
    }
    if (prog.uses_const) {
        if (need_comma) try lit(w, alloc, ", ");
        try lit(w, alloc, "constant float4* c [[buffer(1)]]");
        need_comma = true;
    }
    try emitUboParams(w, alloc, prog, &need_comma);
    if (prog.uses_instance_id) {
        if (need_comma) try lit(w, alloc, ", ");
        try lit(w, alloc, "uint vs_iid [[instance_id]]");
        need_comma = true;
    }
    if (prog.uses_vertex_id) {
        if (need_comma) try lit(w, alloc, ", ");
        try lit(w, alloc, "uint vs_vid [[vertex_id]]");
        need_comma = true;
    }
    try lit(w, alloc, ") {\n    VSOut out;\n");
    if (!has_position) try lit(w, alloc, "    out.position = float4(0.0,0.0,0.0,1.0);\n");
    try emitLocals(w, alloc, prog);
    try emitBody(w, alloc, prog);
    // GL framebuffers have their origin at the BOTTOM-left; Metal's is at the
    // top-left. Without compensating, everything a guest renders arrives
    // vertically mirrored (a whole compositor upside down). Flipping clip-space
    // Y here — the standard fix for GL-on-Metal — keeps the guest's coordinate
    // system intact for every draw, including renders into FBOs that are later
    // sampled as textures.
    try lit(w, alloc, "    out.position.y = -out.position.y;\n");
    try lit(w, alloc, "    return out;\n}\n");
}

fn emitFragment(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program) !void {
    const has_in = prog.n_in > 0;
    if (has_in) {
        try lit(w, alloc, "struct FSIn {\n");
        for (prog.in_decls[0..prog.n_in]) |d| {
            try app(w, alloc, "    float4 a{d} [[user(locn{d})]];\n", .{ d.index, d.semantic_index });
        }
        try lit(w, alloc, "};\n");
    }

    // MRT output struct (>1 color output). Single-output keeps float4.
    const mrt = prog.n_out > 1;
    if (mrt) {
        try lit(w, alloc, "struct FSOut {\n");
        for (prog.out_decls[0..prog.n_out]) |d| {
            try app(w, alloc, "    float4 c{d} [[color({d})]];\n", .{ d.index, d.index });
        }
        try lit(w, alloc, "};\n");
    }

    // Build the parameter list (omit an empty [[stage_in]] — invalid MSL).
    if (mrt) {
        try lit(w, alloc, "fragment FSOut fs_main(");
    } else {
        try lit(w, alloc, "fragment float4 fs_main(");
    }
    var need_comma = false;
    if (has_in) {
        try lit(w, alloc, "FSIn in [[stage_in]]");
        need_comma = true;
    }
    if (prog.uses_const) {
        if (need_comma) try lit(w, alloc, ", ");
        try lit(w, alloc, "constant float4* c [[buffer(1)]]");
        need_comma = true;
    }
    try emitUboParams(w, alloc, prog, &need_comma);
    if (prog.uses_sampler) {
        if (need_comma) try lit(w, alloc, ", ");
        try lit(w, alloc, "texture2d<float> tex0 [[texture(0)]], sampler smp0 [[sampler(0)]]");
    }
    // Count fragment color outputs (OUT[n]); >1 => MRT, emit a struct
    // with [[color(n)]] members. ==1 keeps the plain float4 return so the
    // mesa-validated single-target path is byte-identical.
    const n_color = prog.n_out;
    if (n_color > 1) {
        try lit(w, alloc, ") {\n");
        var ci: usize = 0;
        while (ci < n_color) : (ci += 1) {
            try app(w, alloc, "    float4 out{d} = float4(0.0,0.0,0.0,1.0);\n", .{prog.out_decls[ci].index});
        }
        try emitLocals(w, alloc, prog);
        try emitBody(w, alloc, prog);
        try lit(w, alloc, "    FSOut fso;\n");
        ci = 0;
        while (ci < n_color) : (ci += 1) {
            const idx = prog.out_decls[ci].index;
            try app(w, alloc, "    fso.c{d} = out{d};\n", .{ idx, idx });
        }
        try lit(w, alloc, "    return fso;\n}\n");
    } else {
        try lit(w, alloc, ") {\n    float4 out0 = float4(0.0,0.0,0.0,1.0);\n");
        try emitLocals(w, alloc, prog);
        try emitBody(w, alloc, prog);
        try lit(w, alloc, "    return out0;\n}\n");
    }
}

fn emitBody(w: *std.ArrayListUnmanaged(u8), alloc: Allocator, prog: *const Program) !void {
    for (prog.instrs[0..prog.n_instr]) |*instr| {
        switch (instr.tag) {
            .end, .ret => continue,
            .if_op, .uif => {
                // The condition is the instruction's first (only) operand,
                // which the generic parser stores in `dst`.
                const cond = instr.dst orelse continue;
                try lit(w, alloc, "    if ((");
                try appendSrc(w, alloc, prog, cond);
                try lit(w, alloc, ").x != 0.0f) {\n");
                continue;
            },
            .else_op => {
                try lit(w, alloc, "    } else {\n");
                continue;
            },
            .endif => {
                try lit(w, alloc, "    }\n");
                continue;
            },
            .kill => {
                try lit(w, alloc, "    discard_fragment();\n");
                continue;
            },
            .kill_if => {
                // Kill when ANY component of the (first-operand) src is
                // negative. That operand is stored in `dst` by the parser.
                const cond = instr.dst orelse continue;
                try lit(w, alloc, "    if (any((");
                try appendSrc(w, alloc, prog, cond);
                try lit(w, alloc, ") < 0.0f)) discard_fragment();\n");
                continue;
            },
            else => {},
        }

        const op = instr.opName();
        const base_op = if (instr.saturate and std.mem.endsWith(u8, op, "_SAT"))
            op[0 .. op.len - 4]
        else
            op;
        const dst = instr.dst orelse {
            try app(w, alloc, "    // no-dst: {s}\n", .{base_op});
            continue;
        };
        if (instr.tag == .unsupported) {
            try app(w, alloc, "    // unsupported: {s}\n", .{base_op});
            continue;
        }
        if (instr.nsrc < requiredSourceCount(instr.tag)) return Error.Malformed;
        // dst.<mask> = (<rhs>).<mask>;
        try lit(w, alloc, "    ");
        try appendBase(w, alloc, prog, dst);
        try lit(w, alloc, ".");
        try appendMask(w, alloc, dst);
        if (instr.saturate) {
            try lit(w, alloc, " = saturate(");
        } else {
            try lit(w, alloc, " = (");
        }
        try appendRhs(w, alloc, prog, instr);
        try lit(w, alloc, ").");
        try appendMask(w, alloc, dst);
        try lit(w, alloc, ";\n");
    }
}

// =============================================================================
// Tests
// =============================================================================

test "parse passthrough vertex shader" {
    const src =
        \\VERT
        \\DCL IN[0]
        \\DCL IN[1]
        \\DCL OUT[0], POSITION
        \\DCL OUT[1], GENERIC[0]
        \\  0: MOV OUT[0], IN[0]
        \\  1: MOV OUT[1], IN[1]
        \\  2: END
    ;
    const prog = try parse(src);
    try std.testing.expectEqual(Stage.vertex, prog.stage);
    try std.testing.expectEqual(@as(usize, 2), prog.n_in);
    try std.testing.expectEqual(@as(usize, 2), prog.n_out);
    try std.testing.expectEqual(Semantic.position, prog.out_decls[0].semantic);
    try std.testing.expectEqual(Semantic.generic, prog.out_decls[1].semantic);
    try std.testing.expectEqual(@as(usize, 3), prog.n_instr);
    try std.testing.expectEqualStrings("MOV", prog.instrs[0].opName());
}

test "emit MSL for passthrough vertex shader" {
    const src =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], POSITION
        \\  0: MOV OUT[0], IN[0]
        \\  1: END
    ;
    const prog = try parse(src);
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var msl = try emit(counted.allocator(), &prog);
    defer msl.deinit(counted.allocator());
    try std.testing.expectEqual(@as(usize, 1), counted.allocations);
    try std.testing.expectEqual(@as(usize, 308), counted.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 0), counted.resize_index);
    try std.testing.expectEqual(@as(usize, 307), msl.source.len);

    try std.testing.expectEqual(Stage.vertex, msl.stage);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "vertex VSOut vs_main") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "out.position.xyzw = (in.a0.xyzw).xyzw;") != null);
}

test "MSL emission spills beyond bounded stack scratch" {
    const src =
        \\VERT
        \\DCL OUT[0], POSITION
        \\DCL TEMP[255]
        \\  0: MOV OUT[0], TEMP[255]
        \\  1: END
    ;
    const prog = try parse(src);
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var msl = try emit(counted.allocator(), &prog);
    defer msl.deinit(counted.allocator());

    try std.testing.expect(msl.source.len > emit_scratch_bytes);
    try std.testing.expect(counted.allocations > 1);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "float4 t255") != null);
}

test "IMM UINT32 carrying a float bit pattern survives as that float" {
    // Real niri/smithay vertex shader: `IMM[0] UINT32 {1065353216, ...}` is
    // 0x3f800000 == 1.0f, used for the position's w. Parsing it as a decimal
    // put ~1.07e9 in w and collapsed every vertex to a point (nothing drew).
    const src =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], POSITION
        \\IMM[0] UINT32 {1065353216, 0, 0, 0}
        \\  0: MOV OUT[0], IN[0]
        \\  1: MOV OUT[0].w, IMM[0].xxxx
        \\  2: END
    ;
    const prog = try parse(src);
    try std.testing.expectEqual(@as(u32, 0x3f800000), prog.imms[0][0]);
    try std.testing.expectEqual(@as(f32, 1.0), @as(f32, @bitCast(prog.imms[0][0])));

    var msl = try emit(std.testing.allocator, &prog);
    defer msl.deinit(std.testing.allocator);
    // Emitted bit-exactly, not as a lossy decimal.
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "as_type<float>(0x3f800000u)") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "1065353") == null);
}

test "parse and emit arithmetic shader (MAD, DP4, swizzle, IMM, TEMP)" {
    const src =
        \\VERT
        \\DCL IN[0]
        \\DCL IN[1]
        \\DCL OUT[0], POSITION
        \\DCL OUT[1], GENERIC[0]
        \\DCL TEMP[0]
        \\IMM[0] FLT32 { 0.5000, 0.5000, 0.0000, 1.0000}
        \\  0: MAD TEMP[0], IN[0], IMM[0].xxxx, IMM[0]
        \\  1: DP4 OUT[0].x, TEMP[0], IN[0]
        \\  2: MOV OUT[1].xy, IN[1].yx
        \\  3: END
    ;
    const prog = try parse(src);
    try std.testing.expectEqual(@as(i64, 0), prog.max_temp);
    try std.testing.expect(prog.imm_present[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), @as(f32, @bitCast(prog.imms[0][0])), 0.001);

    var msl = try emit(std.testing.allocator, &prog);
    defer msl.deinit(std.testing.allocator);
    // MAD lowered to a*b+c; DP4 as dot; writemask + swizzle preserved.
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "float4 t0 = float4(0.0);") != null);
    // 0.5f == 0x3f000000
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "imm0 = float4(as_type<float>(0x3f000000u)") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "out.position.x = (float4(dot(") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "out.g1.xy = (in.a1.yxxx).xy;") != null);
}

test "emit rejects instructions with missing operands" {
    const prog = try parse(
        \\VERT
        \\MOV TEMP[0]
    );
    try std.testing.expectError(error.Malformed, emit(std.testing.allocator, &prog));
}

test "parse rejects non-UTF-8 shader text" {
    try std.testing.expectError(error.Malformed, parse("VERT\n\xFF"));
}

test "parse populates StaticStringMap opcode tags, saturate flag, and pos_out_index" {
    const src =
        \\VERT
        \\DCL IN[0]
        \\DCL OUT[0], GENERIC[0]
        \\DCL OUT[1], POSITION
        \\  0: MOV_SAT OUT[0], IN[0]
        \\  1: ADD OUT[1], IN[0], IN[0]
        \\  2: FOOBAR OUT[0], IN[0]
        \\  3: END
    ;
    const prog = try parse(src);
    try std.testing.expectEqual(@as(?u32, 1), prog.pos_out_index);
    try std.testing.expectEqual(Op.mov, prog.instrs[0].tag);
    try std.testing.expect(prog.instrs[0].saturate);
    try std.testing.expectEqual(Op.add, prog.instrs[1].tag);
    try std.testing.expect(!prog.instrs[1].saturate);
    try std.testing.expectEqual(Op.unsupported, prog.instrs[2].tag);
    try std.testing.expectEqual(Op.end, prog.instrs[3].tag);

    var msl = try emit(std.testing.allocator, &prog);
    defer msl.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "out.g0.xyzw = saturate(in.a0.xyzw).xyzw;") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "out.position.xyzw = (in.a0.xyzw + in.a0.xyzw).xyzw;") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "// unsupported: FOOBAR") != null);
}

test "parse rejects _SAT on non-arithmetic opcodes and guards long unknown opcodes" {
    const src =
        \\FRAG
        \\DCL IN[0], GENERIC[0]
        \\DCL OUT[0], COLOR
        \\DCL TEMP[0]
        \\  0: MOV_SAT OUT[0], IN[0]
        \\  1: KILL_SAT
        \\  2: END_SAT
        \\  3: UADD_SAT TEMP[0], IN[0], IN[0]
        \\  4: VERY_LONG_UNKNOWN_OP_SAT TEMP[0], IN[0]
        \\  5: END
    ;
    const prog = try parse(src);
    try std.testing.expectEqual(Op.mov, prog.instrs[0].tag);
    try std.testing.expect(prog.instrs[0].saturate);
    try std.testing.expectEqual(Op.unsupported, prog.instrs[1].tag);
    try std.testing.expect(!prog.instrs[1].saturate);
    try std.testing.expectEqual(Op.unsupported, prog.instrs[2].tag);
    try std.testing.expect(!prog.instrs[2].saturate);
    try std.testing.expectEqual(Op.unsupported, prog.instrs[3].tag);
    try std.testing.expect(!prog.instrs[3].saturate);
    try std.testing.expectEqual(Op.unsupported, prog.instrs[4].tag);
    try std.testing.expect(!prog.instrs[4].saturate);
    try std.testing.expectEqual(Op.end, prog.instrs[5].tag);

    var msl = try emit(std.testing.allocator, &prog);
    defer msl.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "out0.xyzw = saturate(in.a0.xyzw).xyzw;") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "discard_fragment") == null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "// no-dst: KILL_SAT") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "// no-dst: END_SAT") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "// unsupported: UADD_SAT") != null);
    // Truncated at 16 chars ("VERY_LONG_UNKNOW") must not strip 4 extra bytes.
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "// unsupported: VERY_LONG_UNKNOW\n") != null);
}

test "emit conditional-select and float/uint comparison TGSI ops" {
    const src =
        \\FRAG
        \\DCL OUT[0], COLOR
        \\DCL TEMP[0..5]
        \\IMM[0] UINT32 {1065353216, 0, 0, 0}
        \\  0: DIV TEMP[0], IMM[0], IMM[0].xxxx
        \\  1: FSLT TEMP[1], IMM[0].yyyy, TEMP[0]
        \\  2: FSGE TEMP[2], TEMP[0], IMM[0]
        \\  3: USEQ TEMP[3], TEMP[1], TEMP[2]
        \\  4: UCMP TEMP[4], TEMP[3], TEMP[1], TEMP[2]
        \\  5: UMAD TEMP[5], TEMP[4], IMM[0], TEMP[0]
        \\  6: MOV OUT[0], TEMP[5]
        \\  7: END
    ;
    const prog = try parse(src);
    var msl = try emit(std.testing.allocator, &prog);
    defer msl.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, msl.source, " / ") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "as_type<float4>(-int4") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "select(") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl.source, "unsupported:") == null);
}

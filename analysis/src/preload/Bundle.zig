// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 单个预编译索引文件的解析与结构校验。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const file_state_mod = @import("../db/FileState.zig");
const chain_mod = @import("Chain.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");

const Format = @import("Format.zig").Format;

/// `DefFlags` 中 `_pad` 位的掩码；由位布局推导，结构体字段调整后不会与实际格式失配。
const def_flags_pad_mask: u16 = blk: {
    var flags: DefFlags = .{};
    flags._pad = 1;
    break :blk @bitCast(flags);
};

const AnnotationMeta = pkg_state_mod.AnnotationMeta;
const BuiltinExtendTarget = pkg_state_mod.BuiltinExtendTarget;
const CallableHeaderSig = pkg_state_mod.CallableHeaderSig;
const CallableParamSig = pkg_state_mod.CallableParamSig;
const CallingConvention = pkg_state_mod.CallingConvention;
const Chain = chain_mod.Chain;
const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefFlags = pkg_state_mod.DefFlags;
const DefId = ids.DefId;
const DeprecatedInfo = pkg_state_mod.DeprecatedInfo;
const ExportEntry = pkg_state_mod.ExportEntry;
const ExtendEntry = pkg_state_mod.ExtendEntry;
const ExtendMemberIface = pkg_state_mod.ExtendMemberIface;
const ExtendTargetKind = pkg_state_mod.ExtendTargetKind;
const GenericBoundSig = pkg_state_mod.GenericBoundSig;
const InternedId = ids.InternedId;
const NominalHeader = pkg_state_mod.NominalHeader;
const OverflowStrategy = pkg_state_mod.OverflowStrategy;
const PackageId = ids.PackageId;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = file_state_mod.PlatformError;
const PrimKind = ids.PrimKind;
const SymbolKind = ids.SymbolKind;
const TypeAliasHeader = pkg_state_mod.TypeAliasHeader;
const TypeData = type_interner_mod.TypeData;
const TypeId = ids.TypeId;
const TypeParamRef = ids.TypeParamRef;
const Visibility = ids.Visibility;

/// 空字符串 id 保留值，表示“无”。
pub const null_string_id: u32 = 0xFFFFFFFF;

/// 单个预编译索引文件。`bytes` 借用自宿主，必须存活到 `Database.deinit`；
/// 解析期分配的包表、路径表、标签表由 `deinit` 释放。
pub const Bundle = struct {
    /// 文件原始字节，借用自宿主。
    bytes: []const u8,
    /// 文件有效字节数。
    total_size: u32,
    /// 已校验的固定文件头。
    header: Format.Header,
    /// 段原始切片。
    sections: []const SectionView,
    /// 包表。
    packages: []const PackageRecord,
    /// 包路径表。
    paths: []const PackagePathView,
    /// 字符串表。
    strings: StringTableView,
    /// 标签表。
    labels: []const LabelView,
    /// 每条 `DefEntry` 记录起始位置，相对 `defs` 段 payload 起点。
    def_offsets: []const u32,
    /// 声明总数，即 `def_offsets.len`。
    def_count: u32,

    /// 解析并校验文件头、段表、字符串表、包路径表、包表、声明表与标签表；不访问 `Database`。
    pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) Format.Result!Bundle {
        if (bytes.len < Format.header_size) return error.TruncatedBundle;
        if (!std.mem.eql(u8, bytes[0..Format.magic.len], &Format.magic)) return error.InvalidMagic;

        const format_version = std.mem.readInt(u16, bytes[8..10], .little);
        if (format_version != Format.format_version) return error.UnsupportedFormatVersion;

        const header_size = std.mem.readInt(u16, bytes[10..12], .little);
        if (header_size != Format.header_size) return error.InvalidHeader;

        const flags = std.mem.readInt(u32, bytes[12..16], .little);
        if (flags & ~Format.flags_little_endian != 0) return error.InvalidHeader;

        const total_size = std.mem.readInt(u32, bytes[16..20], .little);
        if (total_size < @as(u32, Format.header_size) + 4) return error.InvalidTotalSize;
        if (total_size > bytes.len) return error.InvalidTotalSize;

        var expected_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[Format.header_size..total_size], &expected_hash, .{});
        if (!std.mem.eql(u8, &expected_hash, bytes[24..56])) return error.ChecksumMismatch;

        const header = Format.Header{
            .flags = flags,
            .total_size = total_size,
            .content_hash = bytes[24..56].*,
        };

        const body = bytes[Format.header_size..total_size];
        var cursor = Format.Cursor{ .bytes = body };
        const section_count = try cursor.readU32();
        if (section_count > (total_size - Format.header_size - 4) / 20) return error.InvalidSectionTable;
        if (body.len < 4 + 20 * section_count) return error.InvalidSectionTable;

        var sections = try alloc.alloc(SectionView, section_count);
        errdefer alloc.free(sections);
        const table_end: u64 = @as(u64, Format.header_size) + 4 + 20 * @as(u64, section_count);

        for (0..section_count) |i| {
            const id = try cursor.readU16();
            const entry_flags = try cursor.readU16();
            if (entry_flags != 0) return error.InvalidSectionTable;
            const offset = try cursor.readU64();
            const size = try cursor.readU64();
            if (offset < table_end) return error.SectionOutOfBounds;
            if (offset + size < offset) return error.SectionOutOfBounds;
            if (offset + size > total_size) return error.SectionOutOfBounds;
            const start = std.math.cast(usize, offset) orelse return error.SectionOutOfBounds;
            const end = std.math.cast(usize, offset + size) orelse return error.SectionOutOfBounds;
            for (sections[0..i]) |existing| {
                if (existing.id == id) return error.DuplicateSection;
            }
            sections[i] = .{
                .id = id,
                .payload = bytes[start..end],
            };
        }
        for (sections, 0..) |a, i| {
            for (sections[i + 1 ..]) |b| {
                if (overlaps(a, b)) return error.InvalidSectionTable;
            }
        }
        for (required_section_ids) |required| {
            if (findSection(sections, @backingInt(required)) == null) return error.MissingSection;
        }

        const strings = try StringTableView.parse(alloc, try sectionPayload(sections, .strings));
        errdefer alloc.free(strings.entries);
        const paths = try parsePackagePaths(alloc, try sectionPayload(sections, .package_paths), &strings);
        errdefer {
            for (paths) |path| alloc.free(path.segments);
            alloc.free(paths);
        }

        const defs_payload = try sectionPayload(sections, .defs);
        const def_offsets = try scanDefRecords(alloc, defs_payload, &strings);
        errdefer alloc.free(def_offsets);
        const def_count: u32 = @intCast(def_offsets.len);

        const packages = try parsePackages(
            alloc,
            try sectionPayload(sections, .packages),
            paths,
            def_count,
        );
        errdefer alloc.free(packages);

        const labels = if (findSection(sections, @backingInt(Format.SectionId.labels))) |payload|
            try parseLabels(alloc, payload, &strings)
        else
            try alloc.alloc(LabelView, 0);
        errdefer alloc.free(labels);

        return .{
            .bytes = bytes,
            .total_size = total_size,
            .header = header,
            .sections = sections,
            .packages = packages,
            .paths = paths,
            .strings = strings,
            .labels = labels,
            .def_offsets = def_offsets,
            .def_count = def_count,
        };
    }

    /// 释放解析期分配的表；不释放 `bytes`。
    pub fn deinit(self: *Bundle, alloc: std.mem.Allocator) void {
        alloc.free(self.sections);
        for (self.paths) |path| alloc.free(path.segments);
        alloc.free(self.paths);
        alloc.free(self.packages);
        alloc.free(self.strings.entries);
        alloc.free(self.labels);
        alloc.free(self.def_offsets);
        self.* = undefined;
    }

    /// 按字节比较读取标签值；不存在返回 `null`。返回值借用自 `bytes`。
    pub fn label(self: *const Bundle, key: []const u8) ?[]const u8 {
        for (self.labels) |entry| {
            const text = self.strings.get(entry.key_string_id) catch continue;
            if (std.mem.eql(u8, text, key)) return entry.value;
        }
        return null;
    }

    /// 返回包 ordinal 的完整路径视图；字符串借用自 `bytes`。
    pub fn packagePath(self: *const Bundle, ordinal: u16) PackagePathView {
        return self.paths[self.packages[ordinal].path_index];
    }

    /// 按字符串 id 取只读切片；`id == 0xFFFFFFFF` 返回 `null`。
    pub fn stringOpt(self: *const Bundle, id: u32) Format.Error!?[]const u8 {
        if (id == null_string_id) return null;
        return try self.strings.get(id);
    }

    /// 按符号 id 取只读切片；`id` 不得为 `0xFFFFFFFF`。
    pub fn string(self: *const Bundle, id: u32) Format.Error![]const u8 {
        return try self.strings.get(id);
    }

    /// 返回段原始切片；段不存在时返回 `null`。
    pub fn section(self: *const Bundle, id: Format.SectionId) ?[]const u8 {
        return findSection(self.sections, @backingInt(id));
    }

    /// 返回第 `ordinal` 个包的声明记录在 `bytes` 中的起点。
    pub fn defRecordOffset(self: *const Bundle, ordinal: u16, local_idx: u32) Format.Error!usize {
        const record = self.packages[ordinal];
        if (local_idx >= record.def_count) return error.InvalidDefRecord;
        const defs_payload_start = self.defsPayloadOffset();
        return defs_payload_start + self.def_offsets[record.def_start + local_idx];
    }

    /// 返回 `defs` 段 payload 在 `bytes` 中的起点。
    pub fn defsPayloadOffset(self: *const Bundle) usize {
        const payload = self.section(.defs) orelse @panic("defs 段必存在");
        return @intFromPtr(payload.ptr) - @intFromPtr(self.bytes.ptr);
    }

    /// 把文件级声明下标映射到包 ordinal 与包内下标。
    pub fn defPackageOfIndex(self: *const Bundle, global_index: u32) Format.Error!struct { ordinal: u16, local: u32 } {
        if (global_index >= self.def_count) return error.InvalidDefRecord;
        for (self.packages, 0..) |record, ordinal| {
            if (global_index < record.def_start) continue;
            if (global_index >= record.def_start + record.def_count) continue;
            return .{ .ordinal = @intCast(ordinal), .local = global_index - record.def_start };
        }
        return error.InvalidDefRecord;
    }

    /// 读取文件级声明下标对应记录的类型形参个数。
    pub fn typeParamCountOf(self: *const Bundle, global_index: u32) Format.Error!u16 {
        if (global_index >= self.def_count) return error.InvalidDefRecord;
        const absolute = self.defsPayloadOffset() + self.def_offsets[global_index] + 6;
        if (absolute + 2 > self.bytes.len) return error.InvalidDefRecord;
        return std.mem.readInt(u16, self.bytes[absolute..][0..2], .little);
    }

    /// 把第 `ordinal` 个包反序列化为新 `*PackageState`；所有权移交 `Database`。
    pub fn loadPackage(
        self: *const Bundle,
        db: *Database,
        chain: *Chain,
        ordinal: u16,
    ) PlatformError!*PackageState {
        const record = self.packages[ordinal];
        const pkg = try internPackagePath(db, self.packagePath(ordinal));

        const state = try db.gpa.create(PackageState);
        errdefer db.gpa.destroy(state);
        state.* = .{
            .pkg_id = pkg,
            .module_id = db.pkg_interner.getPackage(pkg).module_id,
            .pkg_vis = record.pkg_vis,
            .is_macro_pkg = record.is_macro_pkg,
            .is_preloaded = true,
            .is_bootstrap = false,
            .generation = 1,
            .arena = std.heap.ArenaAllocator.init(db.gpa),
        };
        errdefer state.deinit();
        const a = state.arena.allocator();

        // 声明表必须先于其它段解码：头部与扩展记录的类型形参校验依赖 `defs`。
        const defs = try a.alloc(DefEntry, record.def_count);
        for (0..record.def_count) |i| {
            const offset = self.def_offsets[record.def_start + i];
            var cursor = Format.Cursor{ .bytes = self.section(.defs).?, .at = offset };
            defs[i] = try decodeDef(self, db, &cursor, pkg, ordinal, @intCast(i), a);
        }
        state.defs = defs;

        const external_refs = try decodeExternalRefs(self, db.gpa);
        defer db.gpa.free(external_refs);

        const type_ids = try decodeTypePool(self, db, chain, pkg, record, state, external_refs);
        defer db.gpa.free(type_ids);

        var ctx = LoadCtx{
            .bundle = self,
            .db = db,
            .chain = chain,
            .pkg = pkg,
            .ordinal = ordinal,
            .record = record,
            .state = state,
            .arena = a,
            .type_ids = type_ids,
            .external_refs = external_refs,
        };

        try decodeNominalHeaders(&ctx);
        try decodeTypeAliasHeaders(&ctx);
        try decodeCallableHeaders(&ctx);
        try decodePropTypes(&ctx, .prop_types);
        try decodePropTypes(&ctx, .explicit_var_types);
        try decodeTopExports(&ctx);
        try decodeEnumCtors(&ctx);
        try decodeExtends(&ctx);
        try decodeDirectDeps(&ctx);
        try buildMemberToOwners(state, a);
        return state;
    }
};

/// 把包路径视图驻留为 `PackageId`；组织名与段名通过 `internStatic` 借用文件字节。
pub fn internPackagePath(db: *Database, path: PackagePathView) std.mem.Allocator.Error!PackageId {
    const segs = try db.gpa.alloc(InternedId, path.segments.len);
    defer db.gpa.free(segs);
    for (path.segments, 0..) |segment, i| {
        segs[i] = try db.strings.internStatic(segment);
    }
    const org: ?InternedId = if (path.org) |text| try db.strings.internStatic(text) else null;
    return db.pkg_interner.internPackage(org, segs);
}

/// 外部符号路径的只读视图；字符串借用自当前文件。
const ExternalRef = struct {
    pkg_path_idx: u32,
    name_string_id: u32,
    kind: u8,
    ordinal: u16,
};

/// 单包反序列化期间的共享状态。
const LoadCtx = struct {
    bundle: *const Bundle,
    db: *Database,
    chain: *Chain,
    pkg: PackageId,
    ordinal: u16,
    record: PackageRecord,
    state: *PackageState,
    arena: std.mem.Allocator,
    type_ids: []const TypeId,
    external_refs: []const ExternalRef,
};

/// 读取单字节枚举并给出指定错误。
fn readEnum(comptime T: type, cursor: *Format.Cursor, comptime err: Format.Error) Format.Error!T {
    return std.enums.fromInt(T, try cursor.readU8()) orelse err;
}

/// 解析并校验单条声明记录。
fn decodeDef(
    bundle: *const Bundle,
    db: *Database,
    cursor: *Format.Cursor,
    pkg: PackageId,
    ordinal: u16,
    idx: u32,
    arena: std.mem.Allocator,
) PlatformError!DefEntry {
    const kind = try readEnum(SymbolKind, cursor, error.InvalidDefRecord);
    if (kind == .builtin_type) return error.InvalidDefRecord;
    const declared_vis = try readEnum(Visibility, cursor, error.InvalidDefRecord);
    const effective_vis = try readEnum(Visibility, cursor, error.InvalidDefRecord);
    const macro_params = try cursor.readU8();
    const flags_bits = try cursor.readU16();
    if (flags_bits & def_flags_pad_mask != 0) return error.InvalidDefRecord;
    const type_param_count = try cursor.readU16();
    const name_id = try cursor.readU32();
    const name = try db.strings.internStatic(try bundle.string(name_id));
    const owner_id = try cursor.readU32();
    var owner: ?DefId = null;
    if (owner_id != null_string_id) {
        const located = try bundle.defPackageOfIndex(owner_id);
        if (located.ordinal != ordinal or located.local == idx) return error.InvalidDefRecord;
        owner = .{ .pkg = pkg, .pkg_gen = 1, .idx = located.local };
    }
    const doc_id = try cursor.readU32();
    const doc: ?InternedId = if (doc_id == null_string_id) null else try db.strings.internStatic(try bundle.string(doc_id));
    const member_count = try cursor.readU32();

    const type_param_names = try arena.alloc(InternedId, type_param_count);
    for (type_param_names) |*slot| {
        slot.* = try db.strings.internStatic(try bundle.string(try cursor.readU32()));
    }
    const members = try arena.alloc(DefId, member_count);
    for (members, 0..) |*slot, member_index| {
        const member_ref = try cursor.readU32();
        const located = try bundle.defPackageOfIndex(member_ref);
        if (located.ordinal != ordinal or located.local == idx) return error.InvalidDefRecord;
        for (members[0..member_index]) |existing| {
            if (existing.idx == located.local) return error.InvalidDefRecord;
        }
        slot.* = .{ .pkg = pkg, .pkg_gen = 1, .idx = located.local };
    }

    const meta = try cursor.readU8();
    const calling_conv = try readEnum(CallingConvention, cursor, error.InvalidDefRecord);
    const overflow = try readEnum(OverflowStrategy, cursor, error.InvalidDefRecord);
    const has_deprecated = try cursor.readU8();
    if (has_deprecated > 1) return error.InvalidDefRecord;
    const annotation_targets = try cursor.readU16();
    const attr_count = try cursor.readU16();
    var deprecated: ?DeprecatedInfo = null;
    if (has_deprecated == 1) {
        const message_id = try cursor.readU32();
        const since_id = try cursor.readU32();
        const strict = try cursor.readU8();
        if (strict > 1) return error.InvalidDefRecord;
        deprecated = .{
            .message = if (message_id == null_string_id) null else try db.strings.internStatic(try bundle.string(message_id)),
            .since = if (since_id == null_string_id) null else try db.strings.internStatic(try bundle.string(since_id)),
            .strict = strict == 1,
        };
    }
    const attrs = try arena.alloc(InternedId, attr_count);
    for (attrs) |*slot| {
        slot.* = try db.strings.internStatic(try bundle.string(try cursor.readU32()));
    }

    return .{
        .id = .{ .pkg = pkg, .pkg_gen = 1, .idx = idx },
        .kind = kind,
        .name = name,
        .origin = null,
        .source_file = null,
        .declared_vis = declared_vis,
        .effective_vis = effective_vis,
        .owner = owner,
        .doc = doc,
        .flags = @bitCast(flags_bits),
        .type_param_names = type_param_names,
        .members = members,
        .is_header_decl = true,
        .macro_params = macro_params,
        .builtin = null,
        .annotation = .{
            .is_intrinsic = meta & 0x01 != 0,
            .is_fast_native = meta & 0x02 != 0,
            .is_frozen = meta & 0x04 != 0,
            .is_const_safe = meta & 0x08 != 0,
            .is_annotation_class = meta & 0x10 != 0,
            .calling_conv = calling_conv,
            .overflow = overflow,
            .deprecated = deprecated,
            .annotation_targets = annotation_targets,
            .attrs = attrs,
        },
    };
}

/// 解析外部符号路径表。
fn decodeExternalRefs(
    bundle: *const Bundle,
    alloc: std.mem.Allocator,
) PlatformError![]ExternalRef {
    const payload = bundle.section(.external_refs) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    if (count > (payload.len -| 4) / 12) return error.InvalidSymbolPath;
    const refs = try alloc.alloc(ExternalRef, count);
    errdefer alloc.free(refs);
    for (refs) |*ref| {
        const pkg_path_idx = try cursor.readU32();
        if (pkg_path_idx >= bundle.paths.len) return error.InvalidSymbolPath;
        const name_string_id = try cursor.readU32();
        _ = try bundle.string(name_string_id);
        const kind = try cursor.readU8();
        if (std.enums.fromInt(SymbolKind, kind)) |symbol_kind| {
            if (symbol_kind == .builtin_type) return error.InvalidSymbolPath;
        } else {
            return error.InvalidSymbolPath;
        }
        const reserved = try cursor.readU8();
        if (reserved != 0) return error.InvalidSymbolPath;
        ref.* = .{
            .pkg_path_idx = pkg_path_idx,
            .name_string_id = name_string_id,
            .kind = kind,
            .ordinal = try cursor.readU16(),
        };
    }
    if (cursor.at != payload.len) return error.InvalidSymbolPath;
    return refs;
}

/// 解析类型池段并返回按拓扑序排列的 `TypeId` 表。
fn decodeTypePool(
    bundle: *const Bundle,
    db: *Database,
    chain: *Chain,
    pkg: PackageId,
    record: PackageRecord,
    state: *PackageState,
    external_refs: []const ExternalRef,
) PlatformError![]TypeId {
    const pool_payload = bundle.section(.type_pool) orelse return error.MissingSection;
    const offsets_payload = bundle.section(.type_pool_offsets) orelse return error.MissingSection;

    var offsets_cursor = Format.Cursor{ .bytes = offsets_payload };
    const count = try offsets_cursor.readU32();
    var pool_cursor = Format.Cursor{ .bytes = pool_payload };
    const pool_count = try pool_cursor.readU32();
    if (count != pool_count) return error.InvalidTypeRecord;
    if (@as(u64, count) + 1 > @as(u64, @intCast((offsets_payload.len -| 4) / 4))) return error.InvalidTypeRecord;

    const offsets = try db.gpa.alloc(u32, count + 1);
    defer db.gpa.free(offsets);
    for (offsets) |*offset| offset.* = try offsets_cursor.readU32();
    if (offsets_cursor.at != offsets_payload.len) return error.InvalidTypeRecord;

    if (offsets[0] != 0) return error.InvalidTypeRecord;
    const data_len: u32 = @intCast(pool_payload.len - 4);
    if (offsets[count] != data_len) return error.InvalidTypeRecord;
    for (0..count) |i| {
        if (offsets[i] > offsets[i + 1]) return error.InvalidTypeRecord;
    }

    const type_ids = try db.gpa.alloc(TypeId, count);
    errdefer db.gpa.free(type_ids);
    var ctx = TypePoolCtx{
        .bundle = bundle,
        .db = db,
        .chain = chain,
        .pkg = pkg,
        .def_count = record.def_count,
        .defs = state.defs,
        .external_refs = external_refs,
        .type_ids = type_ids,
    };
    for (0..count) |i| {
        var cursor = Format.Cursor{ .bytes = pool_payload, .at = 4 + offsets[i] };
        const end = 4 + offsets[i + 1];
        type_ids[i] = try decodeTypeRecord(&ctx, &cursor, @intCast(i));
        if (cursor.at != end) return error.InvalidTypeRecord;
    }
    return type_ids;
}

/// 类型池解码期间的共享状态。
const TypePoolCtx = struct {
    bundle: *const Bundle,
    db: *Database,
    chain: *Chain,
    pkg: PackageId,
    def_count: u32,
    defs: []const DefEntry,
    external_refs: []const ExternalRef,
    type_ids: []const TypeId,
};

/// 读取类型池下标并校验引用已解码的子类型。
fn readTypeRef(ctx: *const TypePoolCtx, cursor: *Format.Cursor, self_index: u32) Format.Error!TypeId {
    const index = try cursor.readU32();
    if (index >= self_index) return error.TypeDependencyOrder;
    return ctx.type_ids[index];
}

/// 解析单条类型池记录。
fn decodeTypeRecord(ctx: *TypePoolCtx, cursor: *Format.Cursor, self_index: u32) PlatformError!TypeId {
    const tag = try cursor.readU8();
    const aux = try cursor.readU8();
    if (aux != 0) return error.InvalidTypeRecord;
    const reserved = try cursor.readU16();
    if (reserved != 0) return error.InvalidTypeRecord;

    switch (tag) {
        1 => {
            const prim = try readEnum(PrimKind, cursor, error.InvalidTypeRecord);
            const padding = try cursor.take(3);
            if (padding[0] != 0 or padding[1] != 0 or padding[2] != 0) return error.InvalidTypeRecord;
            return ctx.db.types.intern(.{ .prim = prim });
        },
        2 => {
            const def = try resolveDefRef(ctx, cursor);
            const arg_count = try cursor.readU32();
            const args = try ctx.db.gpa.alloc(TypeId, arg_count);
            defer ctx.db.gpa.free(args);
            for (args) |*arg| arg.* = try readTypeRef(ctx, cursor, self_index);
            const list = try ctx.db.types.internList(args);
            return ctx.db.types.intern(.{ .nominal = .{ .def = def, .args = list } });
        },
        3 => {
            const elem = try readTypeRef(ctx, cursor, self_index);
            return ctx.db.types.intern(.{ .cpointer = elem });
        },
        4 => {
            const elem = try readTypeRef(ctx, cursor, self_index);
            return ctx.db.types.intern(.{ .raw_array = elem });
        },
        5 => {
            const elem = try readTypeRef(ctx, cursor, self_index);
            const len = try cursor.readU64();
            return ctx.db.types.intern(.{ .varray = .{ .elem = elem, .len = len } });
        },
        6 => {
            const elem_count = try cursor.readU32();
            const elems = try ctx.db.gpa.alloc(TypeId, elem_count);
            defer ctx.db.gpa.free(elems);
            for (elems) |*elem| elem.* = try readTypeRef(ctx, cursor, self_index);
            const list = try ctx.db.types.internList(elems);
            return ctx.db.types.intern(.{ .tuple = list });
        },
        7 => {
            const is_cfunc = try cursor.readU8();
            if (is_cfunc > 1) return error.InvalidTypeRecord;
            const padding = try cursor.take(3);
            if (padding[0] != 0 or padding[1] != 0 or padding[2] != 0) return error.InvalidTypeRecord;
            const param_count = try cursor.readU32();
            const params = try ctx.db.gpa.alloc(TypeId, param_count);
            defer ctx.db.gpa.free(params);
            for (params) |*param| param.* = try readTypeRef(ctx, cursor, self_index);
            const ret = try readTypeRef(ctx, cursor, self_index);
            const list = try ctx.db.types.internList(params);
            return ctx.db.types.intern(.{ .func = .{ .params = list, .ret = ret, .is_cfunc = is_cfunc == 1 } });
        },
        8 => {
            const owner_idx = try cursor.readU32();
            const param_index = try cursor.readU16();
            const padding = try cursor.readU16();
            if (padding != 0) return error.InvalidTypeRecord;
            const located = try ctx.bundle.defPackageOfIndex(owner_idx);
            const type_param_count = try ctx.bundle.typeParamCountOf(owner_idx);
            if (param_index >= type_param_count) return error.InvalidTypeRecord;
            const owner_pkg = try internPackagePath(ctx.db, ctx.bundle.packagePath(located.ordinal));
            return ctx.db.types.intern(.{ .type_param = .{
                .owner = .{ .def = .{ .pkg = owner_pkg, .pkg_gen = 1, .idx = located.local } },
                .index = param_index,
            } });
        },
        9 => {
            const def = try resolveDefRef(ctx, cursor);
            const kind = try declKindOf(ctx.db, ctx.chain, ctx.pkg, ctx.defs, def);
            if (!isNominalContainer(kind)) return error.InvalidTypeRecord;
            return ctx.db.types.intern(.{ .class_this = def });
        },
        else => return error.InvalidTypeRecord,
    }
}

/// 在已加载或未加载的声明间读取种类；未加载目标只读文件声明表。
fn declKindOf(
    db: *Database,
    chain: *Chain,
    self_pkg: PackageId,
    defs: []const DefEntry,
    def: DefId,
) PlatformError!SymbolKind {
    if (def.pkg == self_pkg) {
        if (def.pkg_gen != 1 or def.idx >= defs.len) return error.InvalidDefRecord;
        return defs[def.idx].kind;
    }
    if (def.pkg_gen != 1) return error.InvalidDefRecord;
    return try chain.defKind(db, def);
}

/// 判定声明种类是否为名义容器（类、结构、枚举、接口）。
fn isNominalContainer(kind: SymbolKind) bool {
    return switch (kind) {
        .class_, .struct_, .enum_, .interface_ => true,
        else => false,
    };
}

/// 解析 `DefRef` 三路标签。
fn resolveDefRef(ctx: *const TypePoolCtx, cursor: *Format.Cursor) PlatformError!DefId {
    const tag = try cursor.readU8();
    switch (tag) {
        0 => {
            const local_idx = try cursor.readU32();
            if (local_idx >= ctx.def_count) return error.InvalidDefRecord;
            return .{ .pkg = ctx.pkg, .pkg_gen = 1, .idx = local_idx };
        },
        1 => {
            const ordinal = try cursor.readU16();
            const reserved = try cursor.readU16();
            if (reserved != 0) return error.InvalidSymbolPath;
            const local_idx = try cursor.readU32();
            if (ordinal >= ctx.bundle.packages.len) return error.InvalidSymbolPath;
            if (local_idx >= ctx.bundle.packages[ordinal].def_count) return error.InvalidSymbolPath;
            const target_pkg = try internPackagePath(ctx.db, ctx.bundle.packagePath(ordinal));
            return .{ .pkg = target_pkg, .pkg_gen = 1, .idx = local_idx };
        },
        2 => {
            const ref_idx = try cursor.readU32();
            if (ref_idx >= ctx.external_refs.len) return error.InvalidSymbolPath;
            return resolveSymbolPath(ctx.bundle, ctx.db, ctx.chain, ctx.external_refs[ref_idx]);
        },
        else => return error.InvalidSymbolPath,
    }
}

/// 跳过一条 `DefRef` 记录。
pub fn skipDefRef(cursor: *Format.Cursor) Format.Error!void {
    const tag = try cursor.readU8();
    switch (tag) {
        0, 2 => try cursor.skip(4),
        1 => try cursor.skip(8),
        else => return error.InvalidSymbolPath,
    }
}

/// 把外部符号路径解析为目标 `DefId`。
fn resolveSymbolPath(
    bundle: *const Bundle,
    db: *Database,
    chain: *Chain,
    ref: ExternalRef,
) PlatformError!DefId {
    const pkg = try internPackagePath(db, bundle.paths[ref.pkg_path_idx]);
    if (!chain.owns(db, pkg)) {
        const loaded = db.packages.get(pkg) orelse return error.UnknownPackage;
        if (!loaded.is_bootstrap) return error.UnknownPackage;
    }

    const name = try db.strings.internStatic(try bundle.string(ref.name_string_id));
    var kind_cursor = Format.Cursor{ .bytes = &.{ref.kind} };
    const kind = try readEnum(SymbolKind, &kind_cursor, error.InvalidSymbolPath);

    const ps = try db.packageState(pkg);
    var ordinal: u16 = 0;
    var found: ?DefId = null;
    for (ps.lookupTop(name)) |entry| {
        const entry_kind = try defKindOf(db, chain, entry.def);
        if (entry_kind != kind) continue;
        if (ordinal == ref.ordinal) {
            found = entry.def;
            break;
        }
        ordinal += 1;
    }
    return found orelse error.UnknownSymbol;
}

/// 读取声明种类：预编译文件覆盖的包读文件声明表，已加载的引导包读包状态。
fn defKindOf(db: *Database, chain: *Chain, def: DefId) PlatformError!SymbolKind {
    if (chain.owns(db, def.pkg)) return try chain.defKind(db, def);
    const ps = db.packages.get(def.pkg) orelse return error.UnknownPackage;
    if (def.pkg_gen != ps.generation) return error.InvalidDefRecord;
    const entry = ps.getDef(def.idx) orelse return error.InvalidDefRecord;
    return entry.kind;
}

/// 读取泛型形参；每项所有者必须是当前包的文件级声明下标。
fn readTypeParams(
    ctx: *const LoadCtx,
    cursor: *Format.Cursor,
    count: u32,
) PlatformError![]const TypeParamRef {
    const refs = try ctx.arena.alloc(TypeParamRef, count);
    for (refs) |*ref| {
        const owner_idx = try cursor.readU32();
        const index = try cursor.readU16();
        const reserved = try cursor.readU16();
        if (reserved != 0) return error.InvalidDefRecord;
        const located = try ctx.bundle.defPackageOfIndex(owner_idx);
        if (located.ordinal != ctx.ordinal) return error.InvalidDefRecord;
        const owner_def = ctx.state.defs[located.local];
        if (index >= owner_def.type_param_names.len) return error.InvalidDefRecord;
        ref.* = .{ .owner = .{ .def = owner_def.id }, .index = index };
    }
    return refs;
}

/// 读取 `where` 约束列表。
fn readWhereBounds(ctx: *const LoadCtx, cursor: *Format.Cursor, count: u32) PlatformError![]const GenericBoundSig {
    const bounds = try ctx.arena.alloc(GenericBoundSig, count);
    for (bounds) |*bound| {
        const subject_idx = try cursor.readU32();
        if (subject_idx >= ctx.type_ids.len) return error.InvalidTypeRecord;
        const upper_count = try cursor.readU32();
        const uppers = try ctx.arena.alloc(TypeId, upper_count);
        for (uppers) |*upper| {
            const upper_idx = try cursor.readU32();
            if (upper_idx >= ctx.type_ids.len) return error.InvalidTypeRecord;
            upper.* = ctx.type_ids[upper_idx];
        }
        bound.* = .{ .subject = ctx.type_ids[subject_idx], .upper_bounds = uppers };
    }
    return bounds;
}

/// 读取类型池下标。
fn readTypeIndex(ctx: *const LoadCtx, cursor: *Format.Cursor) Format.Error!TypeId {
    const index = try cursor.readU32();
    if (index >= ctx.type_ids.len) return error.InvalidTypeRecord;
    return ctx.type_ids[index];
}

/// 跳过类型形参列表。
fn skipTypeParams(cursor: *Format.Cursor, count: u32) Format.Error!void {
    try cursor.skip(8 * @as(usize, count));
}

/// 跳过 `where` 约束列表。
fn skipWhereBounds(cursor: *Format.Cursor, count: u32) Format.Error!void {
    for (0..count) |_| {
        try cursor.skip(4);
        const upper_count = try cursor.readU32();
        try cursor.skip(4 * @as(usize, upper_count));
    }
}

/// 解析名义类型头。
fn decodeNominalHeaders(ctx: *const LoadCtx) PlatformError!void {
    const payload = ctx.bundle.section(.nominal_headers) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    for (0..count) |_| {
        const def_ref = try cursor.readU32();
        const tp_count = try cursor.readU32();
        const super_count = try cursor.readU32();
        const where_count = try cursor.readU32();
        const is_c_type = try cursor.readU8();
        if (is_c_type > 1) return error.InvalidDefRecord;
        const padding = try cursor.take(3);
        if (padding[0] != 0 or padding[1] != 0 or padding[2] != 0) return error.InvalidDefRecord;

        const located = try ctx.bundle.defPackageOfIndex(def_ref);
        if (located.ordinal != ctx.ordinal) {
            try skipTypeParams(&cursor, tp_count);
            try cursor.skip(4 * @as(usize, super_count));
            try skipWhereBounds(&cursor, where_count);
            continue;
        }
        const def_idx = located.local;
        if (!isNominalContainer(ctx.state.defs[def_idx].kind)) return error.InvalidDefRecord;
        const type_params = try readTypeParams(ctx, &cursor, tp_count);
        const supertypes = try ctx.arena.alloc(TypeId, super_count);
        for (supertypes) |*super| super.* = try readTypeIndex(ctx, &cursor);
        const where_bounds = try readWhereBounds(ctx, &cursor, where_count);
        if (ctx.state.nominal_headers.contains(def_idx)) return error.InvalidDefRecord;
        const header = try ctx.arena.create(NominalHeader);
        header.* = .{
            .def = ctx.state.defs[def_idx].id,
            .type_params = type_params,
            .supertypes = supertypes,
            .where_bounds = where_bounds,
            .doc = ctx.state.defs[def_idx].doc,
            .is_c_type = is_c_type == 1,
        };
        try ctx.state.nominal_headers.put(ctx.arena, def_idx, header);
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
}

/// 解析类型别名头。
fn decodeTypeAliasHeaders(ctx: *const LoadCtx) PlatformError!void {
    const payload = ctx.bundle.section(.type_alias_headers) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    for (0..count) |_| {
        const def_ref = try cursor.readU32();
        const tp_count = try cursor.readU32();
        const target_idx = try cursor.readU32();
        const located = try ctx.bundle.defPackageOfIndex(def_ref);
        if (located.ordinal != ctx.ordinal) {
            try skipTypeParams(&cursor, tp_count);
            continue;
        }
        const def_idx = located.local;
        if (ctx.state.defs[def_idx].kind != .type_alias) return error.InvalidDefRecord;
        if (target_idx >= ctx.type_ids.len) return error.InvalidTypeRecord;
        const type_params = try readTypeParams(ctx, &cursor, tp_count);
        if (ctx.state.type_alias_headers.contains(def_idx)) return error.InvalidDefRecord;
        const header = try ctx.arena.create(TypeAliasHeader);
        header.* = .{
            .def = ctx.state.defs[def_idx].id,
            .type_params = type_params,
            .target = ctx.type_ids[target_idx],
            .doc = ctx.state.defs[def_idx].doc,
        };
        try ctx.state.type_alias_headers.put(ctx.arena, def_idx, header);
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
}

/// 判定声明种类是否携带可调用头。
fn isCallableKind(kind: SymbolKind) bool {
    return switch (kind) {
        .func_, .method, .constructor, .primary_ctor, .finalizer, .enum_variant, .macro_ => true,
        else => false,
    };
}

/// 解析可调用头。
fn decodeCallableHeaders(ctx: *const LoadCtx) PlatformError!void {
    const payload = ctx.bundle.section(.callable_headers) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    for (0..count) |_| {
        const def_ref = try cursor.readU32();
        const tp_count = try cursor.readU32();
        const where_count = try cursor.readU32();
        const param_count = try cursor.readU32();
        const ret_idx = try cursor.readU32();
        const is_variadic = try cursor.readU8();
        const is_ctor = try cursor.readU8();
        const is_enum_ctor = try cursor.readU8();
        const reserved = try cursor.readU8();
        if (reserved != 0 or is_variadic > 1 or is_ctor > 1 or is_enum_ctor > 1) return error.InvalidDefRecord;

        const located = try ctx.bundle.defPackageOfIndex(def_ref);
        if (located.ordinal != ctx.ordinal) {
            try skipTypeParams(&cursor, tp_count);
            try skipWhereBounds(&cursor, where_count);
            try cursor.skip(12 * @as(usize, param_count));
            continue;
        }
        const def_idx = located.local;
        if (!isCallableKind(ctx.state.defs[def_idx].kind)) return error.InvalidDefRecord;
        if (ret_idx == null_string_id or ret_idx >= ctx.type_ids.len) return error.InvalidTypeRecord;
        const type_params = try readTypeParams(ctx, &cursor, tp_count);
        const where_bounds = try readWhereBounds(ctx, &cursor, where_count);
        const params = try ctx.arena.alloc(CallableParamSig, param_count);
        for (params) |*param| {
            const name_id = try cursor.readU32();
            const ty_idx = try cursor.readU32();
            const is_named = try cursor.readU8();
            const has_default = try cursor.readU8();
            const param_reserved = try cursor.readU16();
            if (param_reserved != 0 or is_named > 1 or has_default > 1) return error.InvalidDefRecord;
            if (ty_idx >= ctx.type_ids.len) return error.InvalidTypeRecord;
            param.* = .{
                .name = if (name_id == null_string_id) null else try ctx.db.strings.internStatic(try ctx.bundle.string(name_id)),
                .ty = ctx.type_ids[ty_idx],
                .is_named = is_named == 1,
                .has_default = has_default == 1,
            };
        }
        if (ctx.state.callable_headers.contains(def_idx)) return error.InvalidDefRecord;
        const sig = try ctx.arena.create(CallableHeaderSig);
        sig.* = .{
            .owner = .{ .def = ctx.state.defs[def_idx].id },
            .type_params = type_params,
            .where_bounds = where_bounds,
            .params = params,
            .is_variadic = is_variadic == 1,
            .explicit_ret = ctx.type_ids[ret_idx],
            .is_ctor = is_ctor == 1,
            .is_enum_ctor = is_enum_ctor == 1,
        };
        try ctx.state.callable_headers.put(ctx.arena, def_idx, sig);
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
}

/// 解析属性或变量类型表。
fn decodePropTypes(ctx: *const LoadCtx, which: Format.SectionId) PlatformError!void {
    const payload = ctx.bundle.section(which) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    for (0..count) |_| {
        const def_ref = try cursor.readU32();
        const type_idx = try cursor.readU32();
        const located = try ctx.bundle.defPackageOfIndex(def_ref);
        if (located.ordinal != ctx.ordinal) continue;
        const def_idx = located.local;
        const entry = ctx.state.defs[def_idx];
        switch (which) {
            .prop_types => {
                if (entry.kind != .prop) return error.InvalidDefRecord;
            },
            .explicit_var_types => switch (entry.kind) {
                .field, .variable, .constant, .enum_variant => {},
                else => return error.InvalidDefRecord,
            },
            else => return error.InvalidDefRecord,
        }
        if (type_idx >= ctx.type_ids.len) return error.InvalidTypeRecord;
        switch (which) {
            .prop_types => {
                if (ctx.state.prop_types.contains(def_idx)) return error.InvalidDefRecord;
                try ctx.state.prop_types.put(ctx.arena, def_idx, ctx.type_ids[type_idx]);
            },
            .explicit_var_types => {
                if (ctx.state.explicit_var_types.contains(def_idx)) return error.InvalidDefRecord;
                try ctx.state.explicit_var_types.put(ctx.arena, def_idx, ctx.type_ids[type_idx]);
            },
            else => unreachable,
        }
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
}

/// 解析顶层导出表。
fn decodeTopExports(ctx: *const LoadCtx) PlatformError!void {
    const payload = ctx.bundle.section(.top_exports) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const name_count = try cursor.readU32();
    for (0..name_count) |_| {
        const pkg_ordinal = try cursor.readU16();
        const entry_count = try cursor.readU16();
        const name_id = try cursor.readU32();
        const name = try ctx.db.strings.internStatic(try ctx.bundle.string(name_id));
        if (pkg_ordinal != ctx.ordinal) {
            for (0..entry_count) |_| {
                try skipDefRef(&cursor);
                const vis = try cursor.readU8();
                _ = std.enums.fromInt(Visibility, vis) orelse return error.InvalidDefRecord;
                const is_reexport = try cursor.readU8();
                if (is_reexport > 1) return error.InvalidDefRecord;
                const reserved = try cursor.readU16();
                if (reserved != 0) return error.InvalidDefRecord;
            }
            continue;
        }
        const entries = try ctx.arena.alloc(ExportEntry, entry_count);
        for (entries) |*entry| {
            const def = try resolveDefRefFor(ctx, &cursor);
            const vis = try readEnum(Visibility, &cursor, error.InvalidDefRecord);
            const is_reexport = try cursor.readU8();
            if (is_reexport > 1) return error.InvalidDefRecord;
            const reserved = try cursor.readU16();
            if (reserved != 0) return error.InvalidDefRecord;
            if (is_reexport == 1 and def.pkg == ctx.pkg) return error.InvalidDefRecord;
            entry.* = .{
                .def = def,
                .exported_name = name,
                .vis = vis,
                .is_reexport = is_reexport == 1,
                .source_file = null,
            };
        }
        if (ctx.state.top_exports.contains(name)) return error.InvalidDefRecord;
        try ctx.state.top_exports.put(ctx.arena, name, entries);
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
}

/// 解析枚举构造器表。
fn decodeEnumCtors(ctx: *const LoadCtx) PlatformError!void {
    const payload = ctx.bundle.section(.enum_ctors) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const name_count = try cursor.readU32();
    for (0..name_count) |_| {
        const pkg_ordinal = try cursor.readU16();
        const def_count = try cursor.readU16();
        const name_id = try cursor.readU32();
        const name = try ctx.db.strings.internStatic(try ctx.bundle.string(name_id));
        if (pkg_ordinal != ctx.ordinal) {
            try cursor.skip(4 * @as(usize, def_count));
            continue;
        }
        const ctors = try ctx.arena.alloc(DefId, def_count);
        for (ctors) |*ctor| {
            const local_idx = try cursor.readU32();
            if (local_idx >= ctx.record.def_count) return error.InvalidDefRecord;
            const entry = ctx.state.defs[local_idx];
            if (entry.kind != .enum_variant) return error.InvalidDefRecord;
            const owner = entry.owner orelse return error.InvalidDefRecord;
            if (owner.pkg != ctx.pkg or owner.idx >= ctx.record.def_count) return error.InvalidDefRecord;
            if (ctx.state.defs[owner.idx].kind != .enum_) return error.InvalidDefRecord;
            ctor.* = entry.id;
        }
        if (ctx.state.enum_ctors.contains(name)) return error.InvalidDefRecord;
        try ctx.state.enum_ctors.put(ctx.arena, name, ctors);
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
}

/// 解析扩展表。
fn decodeExtends(ctx: *const LoadCtx) PlatformError!void {
    const payload = ctx.bundle.section(.extends) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    var extends: std.ArrayListUnmanaged(ExtendEntry) = .empty;
    for (0..count) |_| {
        const pkg_ordinal = try cursor.readU16();
        const reserved = try cursor.readU16();
        if (reserved != 0) return error.InvalidDefRecord;
        const def_idx = try cursor.readU32();
        const target_kind_tag = try cursor.readU8();
        const target_prim = try cursor.readU8();
        const target_builtin = try cursor.readU8();
        const export_vis_int = try cursor.readU8();
        const is_direct = try cursor.readU8();
        const is_exported = try cursor.readU8();
        const reserved2 = try cursor.readU16();
        if (reserved2 != 0 or is_direct > 1 or is_exported > 1) return error.InvalidDefRecord;
        const export_vis = std.enums.fromInt(Visibility, export_vis_int) orelse return error.InvalidDefRecord;
        if (target_kind_tag > 2) return error.InvalidDefRecord;

        const local = pkg_ordinal == ctx.ordinal;
        // 非本包记录的 `DefRef` 按该包下标编码，只跳读，不用当前包上下文解析。
        var target_def: ?DefId = null;
        if (target_kind_tag == 0) {
            if (local) {
                target_def = try resolveDefRefFor(ctx, &cursor);
            } else {
                try skipDefRef(&cursor);
            }
        }
        const target_type_idx = try cursor.readU32();
        const tp_count = try cursor.readU32();
        const where_count = try cursor.readU32();
        const implemented_count = try cursor.readU32();
        const member_iface_count = try cursor.readU32();
        const constraint_count = try cursor.readU32();
        const doc_id = try cursor.readU32();

        if (local and def_idx >= ctx.record.def_count) return error.InvalidDefRecord;
        if (local and ctx.state.defs[def_idx].kind != .extend_) return error.InvalidDefRecord;
        if (local) {
            const target_kind: ExtendTargetKind = switch (target_kind_tag) {
                0 => blk: {
                    const def = target_def.?;
                    const def_kind = try declKindOf(ctx.db, ctx.chain, ctx.pkg, ctx.state.defs, def);
                    if (!isNominalContainer(def_kind)) return error.InvalidDefRecord;
                    break :blk .{ .nominal = def };
                },
                1 => .{ .prim = std.enums.fromInt(PrimKind, target_prim) orelse return error.InvalidDefRecord },
                2 => .{ .builtin = std.enums.fromInt(BuiltinExtendTarget, target_builtin) orelse return error.InvalidDefRecord },
                else => return error.InvalidDefRecord,
            };
            if (target_type_idx >= ctx.type_ids.len) return error.InvalidTypeRecord;
            const type_params = try readTypeParams(ctx, &cursor, tp_count);
            const where_bounds = try readWhereBounds(ctx, &cursor, where_count);
            const implemented = try ctx.arena.alloc(TypeId, implemented_count);
            for (implemented) |*iface| {
                iface.* = try readTypeIndex(ctx, &cursor);
                const nominal = switch (ctx.db.types.get(iface.*)) {
                    .nominal => |n| n,
                    else => return error.InvalidTypeRecord,
                };
                const iface_kind = try declKindOf(ctx.db, ctx.chain, ctx.pkg, ctx.state.defs, nominal.def);
                if (iface_kind != .interface_) return error.InvalidTypeRecord;
            }
            const member_ifaces = try ctx.arena.alloc(ExtendMemberIface, member_iface_count);
            for (member_ifaces) |*member_iface| {
                const member_idx = try cursor.readU32();
                const has_iface = try cursor.readU8();
                if (has_iface > 1) return error.InvalidDefRecord;
                const padding = try cursor.take(3);
                if (padding[0] != 0 or padding[1] != 0 or padding[2] != 0) return error.InvalidDefRecord;
                if (member_idx >= ctx.record.def_count) return error.InvalidDefRecord;
                const member = ctx.state.defs[member_idx];
                if (member.owner == null or !DefId.eql(member.owner.?, ctx.state.defs[def_idx].id)) {
                    return error.InvalidDefRecord;
                }
                if (has_iface == 1) {
                    const iface_def = try resolveDefRefFor(ctx, &cursor);
                    const kind = try declKindOf(ctx.db, ctx.chain, ctx.pkg, ctx.state.defs, iface_def);
                    if (kind != .interface_) return error.InvalidDefRecord;
                    member_iface.* = .{ .member = member.id, .implemented_iface = iface_def };
                } else {
                    member_iface.* = .{ .member = member.id, .implemented_iface = null };
                }
            }
            const constraints = try ctx.arena.alloc(DefId, constraint_count);
            for (constraints) |*constraint| {
                constraint.* = try resolveDefRefFor(ctx, &cursor);
                const kind = try declKindOf(ctx.db, ctx.chain, ctx.pkg, ctx.state.defs, constraint.*);
                if (!isNominalContainer(kind)) return error.InvalidDefRecord;
            }
            try extends.append(ctx.arena, .{
                .def = ctx.state.defs[def_idx].id,
                .target_kind = target_kind,
                .target_ty = ctx.type_ids[target_type_idx],
                .type_params = type_params,
                .where_bounds = where_bounds,
                .implemented_interfaces = implemented,
                .member_ifaces = member_ifaces,
                .export_vis = export_vis,
                .is_direct = is_direct == 1,
                .is_exported = is_exported == 1,
                .constraint_types = constraints,
                .doc = if (doc_id == null_string_id) null else try ctx.db.strings.internStatic(try ctx.bundle.string(doc_id)),
            });
        } else {
            try skipExtendRest(&cursor, tp_count, where_count, implemented_count, member_iface_count, constraint_count);
        }
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
    ctx.state.extends = try extends.toOwnedSlice(ctx.arena);
}

/// 跳过非本包扩展记录的变长字段。
fn skipExtendRest(
    cursor: *Format.Cursor,
    tp_count: u32,
    where_count: u32,
    implemented_count: u32,
    member_iface_count: u32,
    constraint_count: u32,
) Format.Error!void {
    try cursor.skip(8 * @as(usize, tp_count));
    for (0..where_count) |_| {
        try cursor.skip(4);
        const upper_count = try cursor.readU32();
        try cursor.skip(4 * @as(usize, upper_count));
    }
    try cursor.skip(4 * @as(usize, implemented_count));
    for (0..member_iface_count) |_| {
        try cursor.skip(4);
        const has_iface = try cursor.readU8();
        if (has_iface > 1) return error.InvalidDefRecord;
        try cursor.skip(3);
        if (has_iface == 1) try skipDefRef(cursor);
    }
    for (0..constraint_count) |_| try skipDefRef(cursor);
}

/// 解析直接依赖表。
fn decodeDirectDeps(ctx: *const LoadCtx) PlatformError!void {
    const payload = ctx.bundle.section(.direct_deps) orelse return error.MissingSection;
    var cursor = Format.Cursor{ .bytes = payload };
    const pkg_count = try cursor.readU32();
    var deps: []const PackageId = &.{};
    for (0..pkg_count) |_| {
        const pkg_ordinal = try cursor.readU16();
        const dep_count = try cursor.readU16();
        if (pkg_ordinal != ctx.ordinal) {
            try cursor.skip(4 * @as(usize, dep_count));
            continue;
        }
        const list = try ctx.arena.alloc(PackageId, dep_count);
        for (list) |*dep| {
            const path_idx = try cursor.readU32();
            if (path_idx >= ctx.bundle.paths.len) return error.InvalidPackagePath;
            dep.* = try internPackagePath(ctx.db, ctx.bundle.paths[path_idx]);
        }
        deps = list;
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
    ctx.state.direct_deps = deps;
}

/// 在加载上下文中解析 `DefRef`。
fn resolveDefRefFor(ctx: *const LoadCtx, cursor: *Format.Cursor) PlatformError!DefId {
    var type_ctx = TypePoolCtx{
        .bundle = ctx.bundle,
        .db = ctx.db,
        .chain = ctx.chain,
        .pkg = ctx.pkg,
        .def_count = ctx.record.def_count,
        .defs = ctx.state.defs,
        .external_refs = ctx.external_refs,
        .type_ids = ctx.type_ids,
    };
    return resolveDefRef(&type_ctx, cursor);
}

/// 由声明表派生成员名到宿主的反向索引；只收录源码构建会登记的成员种类。
fn buildMemberToOwners(ps: *PackageState, a: std.mem.Allocator) std.mem.Allocator.Error!void {
    var acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
    defer {
        var it = acc.valueIterator();
        while (it.next()) |list| list.deinit(a);
        acc.deinit(a);
    }
    for (ps.defs) |entry| {
        const owner = entry.owner orelse continue;
        switch (entry.kind) {
            .method, .prop, .field => {},
            else => continue,
        }
        const gop = try acc.getOrPut(a, entry.name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        var known = false;
        for (gop.value_ptr.items) |existing| {
            if (DefId.eql(existing, owner)) {
                known = true;
                break;
            }
        }
        if (!known) try gop.value_ptr.append(a, owner);
    }
    var it = acc.iterator();
    while (it.next()) |kv| {
        try ps.member_to_owners.put(a, kv.key_ptr.*, try a.dupe(DefId, kv.value_ptr.items));
    }
}

/// 段原始切片；`payload` 借用自 `bytes`。
pub const SectionView = struct {
    /// 段标识。
    id: u16,
    /// 段负载字节。
    payload: []const u8,
};

/// 包表中单个包的静态记录。
pub const PackageRecord = struct {
    /// 包路径在路径表中的下标。
    path_index: u32,
    /// 本包首个声明在声明表中的全局下标。
    def_start: u32,
    /// 本包声明数。
    def_count: u32,
    /// 包可见性。
    pkg_vis: Visibility,
    /// 是否为宏包。
    is_macro_pkg: bool,
};

/// 包完整路径视图；`org` 与 `segments` 的元素借用自文件字符串表。
pub const PackagePathView = struct {
    /// 组织名；无组织名为 `null`。
    org: ?[]const u8,
    /// 包路径段。
    segments: []const []const u8,
};

/// 字符串表视图；`entries[i]` 对应字符串 id `i`。
pub const StringTableView = struct {
    /// 全部字符串拼接后的字节。
    blob: []const u8,
    /// 每条字符串相对 `blob` 的起点与长度。
    entries: []const Entry,

    /// 字符串表条目。
    pub const Entry = struct {
        /// 相对 `blob` 起点的字节偏移。
        offset: u32,
        /// 字节长度。
        len: u32,
    };

    /// 解析字符串表段负载。
    fn parse(alloc: std.mem.Allocator, payload: []const u8) Format.Result!StringTableView {
        var cursor = Format.Cursor{ .bytes = payload };
        const count = try cursor.readU32();
        if (count > 0xFFFFFFFE) return error.InvalidStringId;
        const table_bytes = 8 * @as(u64, count);
        if (4 + table_bytes > payload.len) return error.InvalidStringId;

        const blob = payload[4 + @as(usize, @intCast(table_bytes)) ..];
        var entries = try alloc.alloc(Entry, count);
        errdefer alloc.free(entries);
        for (0..count) |i| {
            const offset = try cursor.readU32();
            const len = try cursor.readU32();
            if (@as(u64, offset) + len > blob.len) return error.InvalidStringId;
            entries[i] = .{ .offset = offset, .len = len };
        }
        return .{ .blob = blob, .entries = entries };
    }

    /// 按字符串 id 取只读切片；越界返回 `error.InvalidStringId`。
    pub fn get(self: *const StringTableView, id: u32) Format.Error![]const u8 {
        if (id >= self.entries.len) return error.InvalidStringId;
        const entry = self.entries[id];
        return self.blob[entry.offset..][0..entry.len];
    }
};

/// 标签视图；键与值借用自文件字节。
pub const LabelView = struct {
    /// 键的字符串 id。
    key_string_id: u32,
    /// 值原始字节。
    value: []const u8,
};

/// 必须存在的段标识，`labels` 为可选段。
const required_section_ids = [_]Format.SectionId{
    .strings,
    .package_paths,
    .packages,
    .defs,
    .nominal_headers,
    .type_alias_headers,
    .callable_headers,
    .prop_types,
    .explicit_var_types,
    .type_pool,
    .type_pool_offsets,
    .top_exports,
    .enum_ctors,
    .extends,
    .direct_deps,
    .external_refs,
};

/// 判定两个段区间是否重叠；空区间不参与重叠判定。
fn overlaps(a: SectionView, b: SectionView) bool {
    if (a.payload.len == 0 or b.payload.len == 0) return false;
    const a_start = @intFromPtr(a.payload.ptr);
    const b_start = @intFromPtr(b.payload.ptr);
    return a_start < b_start + b.payload.len and b_start < a_start + a.payload.len;
}

/// 按段标识查找段负载。
fn findSection(sections: []const SectionView, id: u16) ?[]const u8 {
    for (sections) |section| {
        if (section.id == id) return section.payload;
    }
    return null;
}

/// 取必需段负载。
fn sectionPayload(sections: []const SectionView, id: Format.SectionId) Format.Error![]const u8 {
    return findSection(sections, @backingInt(id)) orelse error.MissingSection;
}

/// 解析包路径表段负载。
fn parsePackagePaths(
    alloc: std.mem.Allocator,
    payload: []const u8,
    strings: *const StringTableView,
) Format.Result![]PackagePathView {
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();

    var paths = try alloc.alloc(PackagePathView, count);
    var filled: usize = 0;
    errdefer {
        for (paths[0..filled]) |path| alloc.free(path.segments);
        alloc.free(paths);
    }
    for (0..count) |i| {
        const org_id = try cursor.readU32();
        const segment_count = try cursor.readU16();
        if (segment_count == 0) return error.InvalidPackagePath;
        const reserved = try cursor.readU16();
        if (reserved != 0) return error.InvalidPackagePath;

        const org: ?[]const u8 = if (org_id == null_string_id) null else try strings.get(org_id);
        const segments = try alloc.alloc([]const u8, segment_count);
        errdefer alloc.free(segments);
        for (segments) |*segment| {
            const segment_id = try cursor.readU32();
            segment.* = try strings.get(segment_id);
            if (segment.len == 0) return error.InvalidPackagePath;
        }
        paths[i] = .{ .org = org, .segments = segments };
        filled = i + 1;
    }
    return paths;
}

/// 解析包表段负载。
fn parsePackages(
    alloc: std.mem.Allocator,
    payload: []const u8,
    paths: []const PackagePathView,
    def_count: u32,
) Format.Result![]PackageRecord {
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    if (count == 0) return error.InvalidPackagePath;
    if (count > Format.max_packages) return error.InvalidPackagePath;

    var packages = try alloc.alloc(PackageRecord, count);
    errdefer alloc.free(packages);
    for (0..count) |i| {
        const path_index = try cursor.readU32();
        if (path_index >= paths.len) return error.InvalidPackagePath;
        const def_start = try cursor.readU32();
        const record_def_count = try cursor.readU32();
        const pkg_vis_int = try cursor.readU8();
        const is_macro_int = try cursor.readU8();
        const reserved = try cursor.readU16();
        if (reserved != 0) return error.InvalidPackagePath;
        if (is_macro_int > 1) return error.InvalidPackagePath;
        const pkg_vis = std.enums.fromInt(Visibility, pkg_vis_int) orelse return error.InvalidPackagePath;
        if (@as(u64, def_start) + record_def_count > def_count) return error.InvalidDefRecord;
        if (isBuiltinPath(paths[path_index])) return error.InvalidPackagePath;
        for (packages[0..i]) |existing| {
            if (samePath(paths[existing.path_index], paths[path_index])) {
                return error.DuplicatePackageInBundle;
            }
        }
        packages[i] = .{
            .path_index = path_index,
            .def_start = def_start,
            .def_count = record_def_count,
            .pkg_vis = pkg_vis,
            .is_macro_pkg = is_macro_int == 1,
        };
    }
    return packages;
}

/// 判定两条包路径是否完全相同。
fn samePath(a: PackagePathView, b: PackagePathView) bool {
    if ((a.org == null) != (b.org == null)) return false;
    if (a.org) |org| {
        if (!std.mem.eql(u8, org, b.org.?)) return false;
    }
    if (a.segments.len != b.segments.len) return false;
    for (a.segments, b.segments) |sa, sb| {
        if (!std.mem.eql(u8, sa, sb)) return false;
    }
    return true;
}

/// 判定包路径是否为内置目录专用的 `$builtin`。
fn isBuiltinPath(path: PackagePathView) bool {
    return path.org == null and path.segments.len == 1 and std.mem.eql(u8, path.segments[0], "$builtin");
}

/// 顺序扫描声明表，记录每条记录起点并校验结构字段。
fn scanDefRecords(
    alloc: std.mem.Allocator,
    payload: []const u8,
    strings: *const StringTableView,
) Format.Result![]u32 {
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    const min_record_bytes: usize = 32;
    if (count > (payload.len -| 4) / min_record_bytes) return error.InvalidDefRecord;

    var offsets = try alloc.alloc(u32, count);
    errdefer alloc.free(offsets);

    for (0..count) |i| {
        offsets[i] = @intCast(cursor.at);
        const self_idx: u32 = @intCast(i);
        const kind_int = try cursor.readU8();
        const kind = std.enums.fromInt(SymbolKind, kind_int) orelse return error.InvalidDefRecord;
        if (kind == .builtin_type) return error.InvalidDefRecord;
        _ = std.enums.fromInt(Visibility, try cursor.readU8()) orelse return error.InvalidDefRecord;
        _ = std.enums.fromInt(Visibility, try cursor.readU8()) orelse return error.InvalidDefRecord;
        _ = try cursor.readU8();
        const flags = try cursor.readU16();
        if (flags & def_flags_pad_mask != 0) return error.InvalidDefRecord;
        const type_param_count = try cursor.readU16();
        const name_id = try cursor.readU32();
        _ = try strings.get(name_id);
        const owner = try cursor.readU32();
        if (owner != null_string_id) {
            if (owner >= count or owner == self_idx) return error.InvalidDefRecord;
        }
        const doc_id = try cursor.readU32();
        if (doc_id != null_string_id) _ = try strings.get(doc_id);
        const member_count = try cursor.readU32();
        for (0..type_param_count) |_| {
            _ = try strings.get(try cursor.readU32());
        }
        const members_start = cursor.at;
        var seen: u32 = 0;
        while (seen < member_count) : (seen += 1) {
            const member = try cursor.readU32();
            if (member >= count or member == self_idx) return error.InvalidDefRecord;
            var prev = Format.Cursor{ .bytes = cursor.bytes, .at = members_start };
            var checked: u32 = 0;
            while (checked < seen) : (checked += 1) {
                if (try prev.readU32() == member) return error.InvalidDefRecord;
            }
        }
        _ = try cursor.readU8();
        _ = try readEnum(CallingConvention, &cursor, error.InvalidDefRecord);
        _ = try readEnum(OverflowStrategy, &cursor, error.InvalidDefRecord);
        const has_deprecated = try cursor.readU8();
        if (has_deprecated > 1) return error.InvalidDefRecord;
        _ = try cursor.readU16();
        const attr_count = try cursor.readU16();
        if (has_deprecated == 1) {
            const message_id = try cursor.readU32();
            if (message_id != null_string_id) _ = try strings.get(message_id);
            const since_id = try cursor.readU32();
            if (since_id != null_string_id) _ = try strings.get(since_id);
            const strict = try cursor.readU8();
            if (strict > 1) return error.InvalidDefRecord;
        }
        for (0..attr_count) |_| {
            _ = try strings.get(try cursor.readU32());
        }
    }
    if (cursor.at != payload.len) return error.InvalidDefRecord;
    return offsets;
}

/// 解析标签表段负载。
fn parseLabels(
    alloc: std.mem.Allocator,
    payload: []const u8,
    strings: *const StringTableView,
) Format.Result![]LabelView {
    var cursor = Format.Cursor{ .bytes = payload };
    const count = try cursor.readU32();
    if (count > (payload.len -| 4) / 8) return error.InvalidLabelRecord;

    var labels = try alloc.alloc(LabelView, count);
    errdefer alloc.free(labels);
    for (0..count) |i| {
        const key_id = try cursor.readU32();
        const key_text = try strings.get(key_id);
        const value_len = try cursor.readU32();
        const value = try cursor.take(value_len);
        for (labels[0..i]) |existing| {
            const existing_key = strings.get(existing.key_string_id) catch continue;
            if (std.mem.eql(u8, existing_key, key_text)) return error.InvalidLabelRecord;
        }
        labels[i] = .{ .key_string_id = key_id, .value = value };
    }
    if (cursor.at != payload.len) return error.InvalidLabelRecord;
    return labels;
}

const MinstBundle = struct {
    bytes: []u8,

    fn build(alloc: std.mem.Allocator, strings: []const []const u8, labels: []const LabelSpec) !MinstBundle {
        return buildWithPackages(alloc, strings, labels, &.{0});
    }

    fn buildWithPackages(
        alloc: std.mem.Allocator,
        strings: []const []const u8,
        labels: []const LabelSpec,
        package_path_indices: []const u32,
    ) !MinstBundle {
        var sections: [17]Format.EncodedSection = undefined;
        var count: usize = 0;

        var string_writer = Format.Writer{ .alloc = alloc };
        defer string_writer.deinit();
        try string_writer.writeU32(@intCast(strings.len));
        var blob_len: u32 = 0;
        for (strings) |text| blob_len += @intCast(text.len);
        var blob_offset: u32 = 0;
        for (strings) |text| {
            try string_writer.writeU32(blob_offset);
            try string_writer.writeU32(@intCast(text.len));
            blob_offset += @intCast(text.len);
        }
        for (strings) |text| try string_writer.append(text);
        sections[count] = .{ .id = .strings, .bytes = string_writer.bytes.items };
        count += 1;

        var paths_writer = Format.Writer{ .alloc = alloc };
        defer paths_writer.deinit();
        try paths_writer.writeU32(1);
        try paths_writer.writeU32(null_string_id);
        try paths_writer.writeU16(1);
        try paths_writer.writeU16(0);
        try paths_writer.writeU32(0);
        sections[count] = .{ .id = .package_paths, .bytes = paths_writer.bytes.items };
        count += 1;

        var packages_writer = Format.Writer{ .alloc = alloc };
        defer packages_writer.deinit();
        try packages_writer.writeU32(@intCast(package_path_indices.len));
        for (package_path_indices) |path_index| {
            try packages_writer.writeU32(path_index);
            try packages_writer.writeU32(0);
            try packages_writer.writeU32(0);
            try packages_writer.writeU8(3);
            try packages_writer.writeU8(0);
            try packages_writer.writeU16(0);
        }
        sections[count] = .{ .id = .packages, .bytes = packages_writer.bytes.items };
        count += 1;

        var empty_writer = Format.Writer{ .alloc = alloc };
        defer empty_writer.deinit();
        try empty_writer.writeU32(0);

        const empty_ids = [_]Format.SectionId{
            .defs,
            .nominal_headers,
            .type_alias_headers,
            .callable_headers,
            .prop_types,
            .explicit_var_types,
            .type_pool,
            .type_pool_offsets,
            .top_exports,
            .enum_ctors,
            .extends,
            .direct_deps,
            .external_refs,
        };
        for (empty_ids) |id| {
            sections[count] = .{ .id = id, .bytes = empty_writer.bytes.items };
            count += 1;
        }

        var labels_writer = Format.Writer{ .alloc = alloc };
        defer labels_writer.deinit();
        if (labels.len != 0) {
            try labels_writer.writeU32(@intCast(labels.len));
            for (labels) |label| {
                try labels_writer.writeU32(label.key_id);
                try labels_writer.writeU32(@intCast(label.value.len));
                try labels_writer.append(label.value);
            }
            sections[count] = .{ .id = .labels, .bytes = labels_writer.bytes.items };
            count += 1;
        }

        std.mem.sort(Format.EncodedSection, sections[0..count], {}, struct {
            fn lessThan(_: void, a: Format.EncodedSection, b: Format.EncodedSection) bool {
                return @backingInt(a.id) < @backingInt(b.id);
            }
        }.lessThan);

        return .{ .bytes = try Format.assemble(alloc, sections[0..count]) };
    }
};

const LabelSpec = struct {
    key_id: u32,
    value: []const u8,
};

test "解析最小合法文件" {
    const alloc = std.testing.allocator;
    const minst = try MinstBundle.build(alloc, &.{"pkg"}, &.{});
    defer alloc.free(minst.bytes);

    var bundle = try Bundle.parse(alloc, minst.bytes);
    defer bundle.deinit(alloc);

    try std.testing.expectEqual(@as(u32, @intCast(minst.bytes.len)), bundle.total_size);
    try std.testing.expectEqual(@as(usize, 1), bundle.packages.len);
    try std.testing.expectEqual(Visibility.public, bundle.packages[0].pkg_vis);
    try std.testing.expect(!bundle.packages[0].is_macro_pkg);
    try std.testing.expectEqual(@as(u32, 0), bundle.def_count);
    const path = bundle.packagePath(0);
    try std.testing.expect(path.org == null);
    try std.testing.expectEqual(@as(usize, 1), path.segments.len);
    try std.testing.expectEqualStrings("pkg", path.segments[0]);
    try std.testing.expectEqualStrings("pkg", try bundle.string(0));
    try std.testing.expect(try bundle.stringOpt(null_string_id) == null);
    try std.testing.expect(bundle.label("generator") == null);
    try std.testing.expectError(error.InvalidStringId, bundle.string(1));
}

test "解析标签表" {
    const alloc = std.testing.allocator;
    const minst = try MinstBundle.build(alloc, &.{ "pkg", "generator" }, &.{
        .{ .key_id = 1, .value = "gen_preload" },
    });
    defer alloc.free(minst.bytes);

    var bundle = try Bundle.parse(alloc, minst.bytes);
    defer bundle.deinit(alloc);
    try std.testing.expectEqualStrings("gen_preload", bundle.label("generator").?);
    try std.testing.expect(bundle.label("missing") == null);
    try std.testing.expectEqual(@as(usize, 1), bundle.labels.len);

    const duplicated = try MinstBundle.build(alloc, &.{ "pkg", "generator" }, &.{
        .{ .key_id = 1, .value = "a" },
        .{ .key_id = 1, .value = "b" },
    });
    defer alloc.free(duplicated.bytes);
    try std.testing.expectError(error.InvalidLabelRecord, Bundle.parse(alloc, duplicated.bytes));
}

test "忽略尾部填充" {
    const alloc = std.testing.allocator;
    const minst = try MinstBundle.build(alloc, &.{"pkg"}, &.{});
    defer alloc.free(minst.bytes);

    const with_padding = try alloc.alloc(u8, minst.bytes.len + 3);
    defer alloc.free(with_padding);
    @memcpy(with_padding[0..minst.bytes.len], minst.bytes);
    @memset(with_padding[minst.bytes.len..], 0xAA);

    var bundle = try Bundle.parse(alloc, with_padding);
    defer bundle.deinit(alloc);
    try std.testing.expectEqual(@as(u32, @intCast(minst.bytes.len)), bundle.total_size);
    try std.testing.expectEqual(@as(usize, 1), bundle.packages.len);
}

test "解析拒绝损坏文件头" {
    const alloc = std.testing.allocator;
    const minst = try MinstBundle.build(alloc, &.{"pkg"}, &.{});
    defer alloc.free(minst.bytes);

    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        mutated[0] = 'X';
        try std.testing.expectError(error.InvalidMagic, Bundle.parse(alloc, mutated));
    }
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        std.mem.writeInt(u16, mutated[8..10], 2, .little);
        try std.testing.expectError(error.UnsupportedFormatVersion, Bundle.parse(alloc, mutated));
    }
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        std.mem.writeInt(u32, mutated[12..16], 3, .little);
        try std.testing.expectError(error.InvalidHeader, Bundle.parse(alloc, mutated));
    }
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        std.mem.writeInt(u32, mutated[16..20], @intCast(mutated.len + 1), .little);
        try std.testing.expectError(error.InvalidTotalSize, Bundle.parse(alloc, mutated));
    }
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        mutated[mutated.len - 1] ^= 0xFF;
        try std.testing.expectError(error.ChecksumMismatch, Bundle.parse(alloc, mutated));
    }
    try std.testing.expectError(error.TruncatedBundle, Bundle.parse(alloc, minst.bytes[0..40]));
    try std.testing.expectError(error.InvalidTotalSize, Bundle.parse(alloc, minst.bytes[0..50]));
}

test "解析拒绝段表损坏" {
    const alloc = std.testing.allocator;
    const minst = try MinstBundle.build(alloc, &.{"pkg"}, &.{});
    defer alloc.free(minst.bytes);

    // 段表起始于 56：section_count 与首个条目
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        std.mem.writeInt(u32, mutated[56..60], 0xFFFF, .little);
        try std.testing.expectError(error.InvalidSectionTable, Bundle.parse(alloc, mutated));
    }
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        std.mem.writeInt(u16, mutated[62..64], 1, .little);
        try std.testing.expectError(error.InvalidSectionTable, Bundle.parse(alloc, mutated));
    }
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        const first_id = std.mem.readInt(u16, mutated[60..62], .little);
        const second_id = std.mem.readInt(u16, mutated[80..82], .little);
        std.mem.writeInt(u16, mutated[80..82], first_id, .little);
        _ = second_id;
        try std.testing.expectError(error.DuplicateSection, Bundle.parse(alloc, mutated));
    }
    {
        const mutated = try alloc.dupe(u8, minst.bytes);
        defer alloc.free(mutated);
        std.mem.writeInt(u64, mutated[64..72], 10, .little);
        try std.testing.expectError(error.SectionOutOfBounds, Bundle.parse(alloc, mutated));
    }
}

test "解析拒绝越界字符串 id" {
    const alloc = std.testing.allocator;
    const minst = try MinstBundle.build(alloc, &.{"pkg"}, &.{});
    defer alloc.free(minst.bytes);

    var bundle = try Bundle.parse(alloc, minst.bytes);
    defer bundle.deinit(alloc);
    try std.testing.expectError(error.InvalidStringId, bundle.strings.get(5));
}

test "解析拒绝 $builtin 包路径与重复包" {
    const alloc = std.testing.allocator;
    {
        const minst = try MinstBundle.build(alloc, &.{"$builtin"}, &.{});
        defer alloc.free(minst.bytes);
        try std.testing.expectError(error.InvalidPackagePath, Bundle.parse(alloc, minst.bytes));
    }
    {
        const minst = try MinstBundle.buildWithPackages(alloc, &.{"pkg"}, &.{}, &.{ 0, 0 });
        defer alloc.free(minst.bytes);
        try std.testing.expectError(error.DuplicatePackageInBundle, Bundle.parse(alloc, minst.bytes));
    }
}

test "Chain 拒绝重复包提供者并允许空列表" {
    const alloc = std.testing.allocator;
    {
        var chain = try Chain.init(alloc, &.{});
        chain.deinit();
    }
    const minst = try MinstBundle.build(alloc, &.{"pkg"}, &.{});
    defer alloc.free(minst.bytes);
    try std.testing.expectError(
        error.DuplicatePackageProvider,
        Chain.init(alloc, &.{ minst.bytes, minst.bytes }),
    );
}

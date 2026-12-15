// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 单个 `.cjo` 文件的校验、声明表与语义类型视图解码。

const std = @import("std");
const flatbuffers = @import("flatbuffers");
const CjoFormat = @import("gen/CjoFormat.zig").PackageFormat;
const Attrs = @import("Attrs.zig");
const Format = @import("Format.zig").Format;
const PackagePath = @import("PackagePath.zig").PackagePath;

/// 声明引用：对应 cjo `FullId` 的归一化形式。
pub const DeclRef = union(enum) {
    invalid,
    current_package: u32,
    package_ref: []const u8,
    external: struct {
        package_name: []const u8,
        export_id: []const u8,
    },
};

/// 泛型约束条目；下标均已归一化为 0 起。
pub const GenericConstraint = struct {
    type_ref: ?u32,
    upper_bounds: []const u32,
    implicit: bool,
};

/// 声明上的泛型形参列表与约束。
pub const Generic = struct {
    type_params: []const u32,
    constraints: []const GenericConstraint,
};

/// 注解字面量值。
pub const Literal = union(enum) {
    none,
    integer: i64,
    unsigned: u64,
    float: f64,
    boolean: bool,
    string: []const u8,
};

/// 注解实参。
pub const AnnotationArg = struct {
    name: []const u8,
    value: Literal,
};

/// 声明上的注解记录。
pub const Annotation = struct {
    kind: Format.AnnoKind,
    identifier: []const u8,
    args: []const AnnotationArg,
    target: DeclRef,
};

/// 名义类型声明详情。
pub const NominalDetail = struct {
    inherited: []const u32,
    body: []const u32,
    annotation_targets: ?u16 = null,
    runtime_visible: ?bool = null,
    enum_has_arguments: ?bool = null,
    enum_non_exhaustive: ?bool = null,
};

/// `extend` 声明详情。
pub const ExtendDetail = struct {
    target: ?u32,
    implemented: []const u32,
    body: []const u32,
};

/// 可调用声明详情。
pub const FuncDetail = struct {
    params: []const u32,
    this_param: ?u32,
    ret_type: ?u32,
    /// cjo 中是否带有函数体表达式；普通导出函数可能未携带函数体。
    has_exported_body: bool,
    always: bool,
    is_const: bool,
    is_inline: bool,
    is_fast_native: bool,
    operator_kind: u8,
    overflow_policy: u8,
};

/// 属性声明详情。
pub const PropDetail = struct {
    is_const: bool,
    is_mutable: bool,
    getters: []const u32,
    setters: []const u32,
};

/// 变量声明详情。
pub const VarDetail = struct {
    is_var: bool,
    is_const: bool,
    is_member_param: bool,
    has_initializer: bool,
    demode: bool,
};

/// 形参声明详情。
pub const ParamDetail = struct {
    is_named: bool,
    is_member_param: bool,
    has_default: bool,
};

/// 类型别名声明详情。
pub const TypeAliasDetail = struct {
    target: ?u32,
};

/// 内置类型声明详情。
pub const BuiltinDetail = struct {
    builtin: Format.BuiltinType,
    body: []const u32,
};

/// 声明专属详情联合。
pub const DeclDetail = union(enum) {
    none,
    nominal: NominalDetail,
    extend_: ExtendDetail,
    func_: FuncDetail,
    prop: PropDetail,
    var_: VarDetail,
    param: ParamDetail,
    type_alias: TypeAliasDetail,
    generic_param: void,
    builtin: BuiltinDetail,
    this_param: void,
};

/// 声明元数据；由 `File.parse` 一次解码并分配于 `File.arena`。
pub const DeclMeta = struct {
    kind: Format.DeclKind,
    is_top_level: bool,
    name: []const u8,
    full_package_name: []const u8,
    export_id: []const u8,
    mangled_name: []const u8,
    type_index: ?u32,
    generic_decl: DeclRef,
    attrs: Attrs.Attributes,
    generic: ?Generic,
    annotations: []const Annotation,
    detail: DeclDetail,
    /// 封闭宿主声明下标；顶层声明为 `null`。
    owner_index: ?u32 = null,
};

/// 声明视图。
pub const Decl = struct {
    file: *const File,
    index: u32,
    meta: *const DeclMeta,

    /// 返回声明种类；未知取值保留原始数值。
    pub fn kind(self: Decl) Format.DeclKind {
        return self.meta.kind;
    }

    /// 返回声明标识符切片。
    pub fn name(self: Decl) []const u8 {
        return self.meta.name;
    }

    /// 返回声明完整包名。
    pub fn fullPackageName(self: Decl) []const u8 {
        return self.meta.full_package_name;
    }

    /// 返回导出标识；无导出标识时为空切片。
    pub fn exportId(self: Decl) []const u8 {
        return self.meta.export_id;
    }

    /// 返回 mangled name；无时为空切片。
    pub fn mangledName(self: Decl) []const u8 {
        return self.meta.mangled_name;
    }

    /// 判定是否为顶层声明。
    pub fn isTopLevel(self: Decl) bool {
        return self.meta.is_top_level;
    }

    /// 返回声明归一化属性集合。
    pub fn attributes(self: Decl) Attrs.Attributes {
        return self.meta.attrs;
    }

    /// 返回声明可见性。
    pub fn visibility(self: Decl) Format.Visibility {
        return self.meta.attrs.visibility;
    }

    /// 返回声明语义类型下标；无效类型返回 `null`。
    pub fn typeIndex(self: Decl) ?u32 {
        return self.meta.type_index;
    }

    /// 返回泛型形参列表与约束。
    pub fn generic(self: Decl) ?Generic {
        return self.meta.generic;
    }

    /// 返回声明上的注解列表。
    pub fn annotations(self: Decl) []const Annotation {
        return self.meta.annotations;
    }

    /// 返回声明详情。
    pub fn detail(self: Decl) DeclDetail {
        return self.meta.detail;
    }

    /// 返回声明所在泛型容器引用。
    pub fn genericDecl(self: Decl) DeclRef {
        return self.meta.generic_decl;
    }
};

/// 语义类型视图。
pub const Type = struct {
    file: *const File,
    index: u32,
    raw: CjoFormat.SemaTy,

    /// 返回类型种类；未知取值保留原始数值。
    pub fn kind(self: Type) Format.TypeKind {
        return Format.TypeKind.fromRaw(@intCast(@backingInt(self.raw.kind())));
    }

    /// 返回类型实参个数。
    pub fn argsCount(self: Type) u32 {
        const args = self.raw.typeArgs() orelse return 0;
        return @intCast(args.len());
    }

    /// 返回第 `i` 个类型实参的归一化下标。
    pub fn arg(self: Type, i: u32) Format.Result!u32 {
        const args = self.raw.typeArgs() orelse return error.UnknownTypeIndex;
        if (i >= args.len()) return error.UnknownTypeIndex;
        return normalizeTypeIndex(self.file, args.get(i));
    }

    /// 返回复合类型引用的声明。
    pub fn compositeDecl(self: Type) Format.Result!DeclRef {
        return switch (self.raw.info_type()) {
            .CompositeTyInfo => |info| self.file.decodeFullId(info.declPtr()),
            else => .invalid,
        };
    }

    /// 判定复合类型是否为 `This` 类型。
    pub fn isThis(self: Type) bool {
        return switch (self.raw.info_type()) {
            .CompositeTyInfo => |info| info.isThisTy(),
            else => false,
        };
    }

    /// 返回函数类型返回类型下标。
    pub fn funcRet(self: Type) Format.Result!?u32 {
        return switch (self.raw.info_type()) {
            .FuncTyInfo => |info| blk: {
                const raw = info.retType();
                if (raw == 0) break :blk null;
                break :blk try normalizeTypeIndex(self.file, raw);
            },
            else => null,
        };
    }

    /// 判定函数类型是否为 C 函数类型。
    pub fn funcIsC(self: Type) bool {
        return switch (self.raw.info_type()) {
            .FuncTyInfo => |info| info.isC(),
            else => false,
        };
    }

    /// 判定函数类型是否包含变长参数。
    pub fn funcHasVariableLenArg(self: Type) bool {
        return switch (self.raw.info_type()) {
            .FuncTyInfo => |info| info.hasVariableLenArg(),
            else => false,
        };
    }

    /// 返回数组类型维度或 VArray 长度。
    pub fn arrayDimsOrSize(self: Type) Format.Result!i64 {
        return switch (self.raw.info_type()) {
            .ArrayTyInfo => |info| info.dimsOrSize(),
            else => error.InvalidTypeRecord,
        };
    }

    /// 返回泛型类型形参声明引用。
    pub fn genericDecl(self: Type) Format.Result!DeclRef {
        return switch (self.raw.info_type()) {
            .GenericTyInfo => |info| self.file.decodeFullId(info.declPtr()),
            else => .invalid,
        };
    }

    /// 返回泛型类型上界个数。
    pub fn genericUpperBoundsCount(self: Type) u32 {
        return switch (self.raw.info_type()) {
            .GenericTyInfo => |info| blk: {
                const bounds = info.upperBounds() orelse break :blk 0;
                break :blk @intCast(bounds.len());
            },
            else => 0,
        };
    }

    /// 返回第 `i` 个泛型上界的归一化类型下标。
    pub fn genericUpperBound(self: Type, i: u32) Format.Result!u32 {
        return switch (self.raw.info_type()) {
            .GenericTyInfo => |info| blk: {
                const bounds = info.upperBounds() orelse return error.InvalidTypeRecord;
                if (i >= bounds.len()) return error.UnknownTypeIndex;
                break :blk try normalizeTypeIndex(self.file, bounds.get(i));
            },
            else => error.InvalidTypeRecord,
        };
    }
};

/// 导入条目。
pub const ImportSpec = struct {
    prefix_paths: []const []const u8,
    identifier: []const u8,
    alias: ?[]const u8,
    reexport: Format.Visibility,
    is_decl: bool,
    has_double_colon: bool,
    implicit_export: bool,
    implicit_add: bool,
};

/// 单个 `.cjo` 文件；`bytes` 借用自调用方，必须存活到 `File.deinit`。
pub const File = struct {
    bytes: []const u8,
    pkg: CjoFormat.Package,
    arena: std.heap.ArenaAllocator,
    version: Format.Version,
    compiler_version: []const u8,
    revision: *const Format.Revision,
    package_name: []const u8,
    package_path: PackagePath,
    module_name: []const u8,
    kind: Format.PackageKind,
    access: Format.PackageAccess,
    dependency_info: []const u8,
    imports: []const []const u8,
    dependent_std_pkgs: []const []const u8,
    files: []const []const u8,
    decl_count: u32,
    type_count: u32,
    decl_meta: []const DeclMeta,
    export_index: std.StringHashMapUnmanaged(u32),
    top_level_names: std.StringHashMapUnmanaged([]const u32),

    /// 解析单个 `.cjo` 文件；校验 FlatBuffers 缓冲区、文件标识与版本，并解码声明元数据。
    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) Format.Result!File {
        return parseWithOptions(gpa, bytes, .{});
    }

    /// 指定修订覆盖解析单个 `.cjo` 文件。
    pub fn parseWithOptions(gpa: std.mem.Allocator, bytes: []const u8, options: Options) Format.Result!File {
        if (bytes.len < 8) return error.TruncatedFile;
        if (!std.mem.eql(u8, bytes[4..8], &Format.file_identifier)) return error.InvalidFileIdentifier;

        const pkg = flatbuffers.decodeRoot(CjoFormat.Package, bytes) catch return error.InvalidFlatBuffer;
        const raw_version = pkg.cjoVersion() orelse return error.MissingCjoVersion;
        const version = Format.Version{
            .major = raw_version.major_num,
            .minor = raw_version.minor_num,
            .patch = raw_version.patch_num,
        };
        const compiler_version = pkg.version() orelse "";
        const revision = options.revision orelse try Format.revisionFor(version, compiler_version);

        const package_name = pkg.fullPkgName() orelse return error.InvalidPackageHeader;
        if (package_name.len == 0) return error.InvalidPackageHeader;

        var file = File{
            .bytes = bytes,
            .pkg = pkg,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .version = version,
            .compiler_version = compiler_version,
            .revision = revision,
            .package_name = package_name,
            .package_path = undefined,
            .module_name = pkg.moduleName() orelse "",
            .kind = Format.PackageKind.fromRaw(@intCast(@backingInt(pkg.kind()))),
            .access = switch (pkg.access()) {
                .Public => .public,
                .Protected => .protected,
                .Internal => .internal,
            },
            .dependency_info = pkg.pkgDepInfo() orelse "",
            .imports = &.{},
            .dependent_std_pkgs = &.{},
            .files = &.{},
            .decl_count = 0,
            .type_count = 0,
            .decl_meta = &.{},
            .export_index = .empty,
            .top_level_names = .empty,
        };
        errdefer file.deinit(gpa);
        const arena = file.arena.allocator();

        file.package_path = try PackagePath.parse(arena, package_name);
        file.imports = try decodeStringVector(arena, pkg.imports());
        file.dependent_std_pkgs = try decodeStringVector(arena, pkg.allDependentStdPkgs());
        file.files = try decodeStringVector(arena, pkg.allFiles());

        const all_decls = pkg.allDecls();
        const all_types = pkg.allTypes();
        file.decl_count = if (all_decls) |v| @intCast(v.len()) else 0;
        file.type_count = if (all_types) |v| @intCast(v.len()) else 0;

        const metas = try arena.alloc(DeclMeta, file.decl_count);
        var name_acc: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;
        defer {
            var it = name_acc.valueIterator();
            while (it.next()) |list| list.deinit(gpa);
            name_acc.deinit(gpa);
        }

        for (metas, 0..) |*meta, i| {
            meta.* = try decodeDeclMeta(&file, i);
            if (meta.export_id.len > 0) {
                const gop = try file.export_index.getOrPut(gpa, meta.export_id);
                if (gop.found_existing) return error.DuplicateExportId;
                gop.value_ptr.* = @intCast(i);
            }
            if (meta.is_top_level and meta.name.len > 0) {
                const gop = try name_acc.getOrPut(gpa, meta.name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(gpa, @intCast(i));
            }
        }
        file.decl_meta = metas;

        for (metas, 0..) |*meta, owner_idx| {
            const owner: u32 = @intCast(owner_idx);
            switch (meta.detail) {
                .nominal => |nominal| {
                    for (nominal.body) |member| {
                        if (member < metas.len and metas[member].owner_index == null)
                            metas[member].owner_index = owner;
                    }
                },
                .extend_ => |extend_| {
                    for (extend_.body) |member| {
                        if (member < metas.len and metas[member].owner_index == null)
                            metas[member].owner_index = owner;
                    }
                },
                .func_ => |func| {
                    for (func.params) |param| {
                        if (param < metas.len and metas[param].owner_index == null)
                            metas[param].owner_index = owner;
                    }
                    if (func.this_param) |param| {
                        if (param < metas.len and metas[param].owner_index == null)
                            metas[param].owner_index = owner;
                    }
                },
                .prop => |prop| {
                    for (prop.getters) |getter| {
                        if (getter < metas.len and metas[getter].owner_index == null)
                            metas[getter].owner_index = owner;
                    }
                    for (prop.setters) |setter| {
                        if (setter < metas.len and metas[setter].owner_index == null)
                            metas[setter].owner_index = owner;
                    }
                },
                else => {},
            }
            if (meta.generic) |generic| {
                for (generic.type_params) |param| {
                    if (param < metas.len and metas[param].owner_index == null)
                        metas[param].owner_index = owner;
                }
            }
        }

        var name_it = name_acc.iterator();
        while (name_it.next()) |kv| {
            const owned = try arena.dupe(u32, kv.value_ptr.items);
            try file.top_level_names.put(gpa, kv.key_ptr.*, owned);
        }
        return file;
    }

    /// 释放解析期索引与内存池；`bytes` 由调用方管理。
    pub fn deinit(self: *File, gpa: std.mem.Allocator) void {
        self.export_index.deinit(gpa);
        self.top_level_names.deinit(gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// 返回声明视图；下标越界返回 `UnknownDeclIndex`。
    pub fn decl(self: *const File, index: u32) Format.Result!Decl {
        if (index >= self.decl_count) return error.UnknownDeclIndex;
        return .{ .file = self, .index = index, .meta = &self.decl_meta[index] };
    }

    /// 返回语义类型视图；下标越界返回 `UnknownTypeIndex`。
    pub fn typeAt(self: *const File, index: u32) Format.Result!Type {
        if (index >= self.type_count) return error.UnknownTypeIndex;
        const all_types = self.pkg.allTypes() orelse return error.UnknownTypeIndex;
        return .{ .file = self, .index = index, .raw = all_types.get(index) };
    }

    /// 按 exportId 查找声明下标。
    pub fn declByExportId(self: *const File, export_id: []const u8) ?u32 {
        if (export_id.len == 0) return null;
        return self.export_index.get(export_id);
    }

    /// 返回指定名称的顶层声明下标切片；无命中返回空切片。
    pub fn topLevelDeclsNamed(self: *const File, name: []const u8) []const u32 {
        return self.top_level_names.get(name) orelse &.{};
    }

    /// 返回指定包名在 `imports` 表中的下标。
    pub fn importIndex(self: *const File, package_name: []const u8) ?u32 {
        for (self.imports, 0..) |name, i| {
            if (std.mem.eql(u8, name, package_name)) return @intCast(i);
        }
        return null;
    }

    /// 解码指定文件的导入条目列表；返回的切片与每条 `prefix_paths` 均由 `alloc` 分配，调用者须逐条释放后释放外层切片。
    pub fn fileImports(self: *const File, file_index: u32, alloc: std.mem.Allocator) Format.Result![]const ImportSpec {
        const all = self.pkg.allFileImports() orelse return error.InvalidPackageHeader;
        if (file_index >= all.len()) return error.InvalidPackageHeader;
        const imports = all.get(file_index);
        const specs = imports.importSpecs() orelse return &.{};
        const out = try alloc.alloc(ImportSpec, specs.len());
        errdefer alloc.free(out);
        for (out, 0..) |*slot, i| {
            const spec = specs.get(i);
            const prefix_paths = try decodeStringVector(alloc, spec.prefixPaths());
            slot.* = .{
                .prefix_paths = prefix_paths,
                .identifier = spec.identifier() orelse "",
                .alias = if (spec.asIdentifier()) |a| if (a.len > 0) a else null else null,
                .reexport = switch (spec.reExport()) {
                    .Private => .private,
                    .Internal => .internal,
                    .Protected => .protected,
                    .Public => .public,
                },
                .is_decl = spec.isDecl(),
                .has_double_colon = spec.hasDoubleColon(),
                .implicit_export = spec.withImplicitExport(),
                .implicit_add = spec.isImplicitAdd(),
            };
        }
        return out;
    }

    /// 解码 `FullId` 为归一化声明引用。
    pub fn decodeFullId(self: *const File, raw: ?CjoFormat.FullId) Format.Result!DeclRef {
        const id = raw orelse return .invalid;
        const pkg_id = id.pkgId();
        if (pkg_id == -1) return .invalid;
        if (pkg_id == -2) {
            const raw_index = id.index();
            if (raw_index == 0) return .invalid;
            const index = raw_index - 1;
            if (index >= self.decl_count) return error.InvalidDeclRef;
            return .{ .current_package = index };
        }
        if (pkg_id == -3) {
            const name = id.decl() orelse return error.InvalidDeclRef;
            return .{ .package_ref = name };
        }
        if (pkg_id < 0) return error.InvalidDeclRef;
        const import_index: usize = @intCast(pkg_id);
        if (import_index >= self.imports.len) return error.InvalidDeclRef;
        const export_id = id.decl() orelse "";
        return .{ .external = .{
            .package_name = self.imports[import_index],
            .export_id = export_id,
        } };
    }

    /// 解析选项。
    pub const Options = struct {
        /// 显式覆盖修订选择；为 `null` 时按版本与生产者版本自动匹配。
        revision: ?*const Format.Revision = null,
    };
};

/// 把 cjo 1 起类型下标归一化为 0 起并校验范围。
fn normalizeTypeIndex(file: *const File, raw: u32) Format.Result!u32 {
    if (raw == 0) return error.InvalidTypeRecord;
    const index = raw - 1;
    if (index >= file.type_count) return error.UnknownTypeIndex;
    return index;
}

/// 把 cjo 1 起声明下标归一化为 0 起并校验范围。
fn normalizeDeclIndex(file: *const File, raw: u32) Format.Result!u32 {
    if (raw == 0) return error.InvalidDeclRecord;
    const index = raw - 1;
    if (index >= file.decl_count) return error.UnknownDeclIndex;
    return index;
}

/// 归一化可选类型下标；0 表示无效并返回 `null`。
fn normalizeTypeIndexOptional(file: *const File, raw: u32) Format.Result!?u32 {
    if (raw == 0) return null;
    return try normalizeTypeIndex(file, raw);
}

/// 解码可选的 FlatBuffers 字符串向量。
fn decodeStringVector(alloc: std.mem.Allocator, raw: ?flatbuffers.Vector(flatbuffers.String)) Format.Result![]const []const u8 {
    const vector = raw orelse return &.{};
    const out = try alloc.alloc([]const u8, vector.len());
    for (out, 0..) |*slot, i| slot.* = vector.get(i);
    return out;
}

/// 解码 1 起下标向量并归一化为 0 起。
fn decodeIndexVector(
    file: *const File,
    alloc: std.mem.Allocator,
    raw: anytype,
    comptime is_type: bool,
) Format.Result![]const u32 {
    const vector = raw orelse return &.{};
    const out = try alloc.alloc(u32, vector.len());
    for (out, 0..) |*slot, i| {
        slot.* = if (is_type)
            try normalizeTypeIndex(file, vector.get(i))
        else
            try normalizeDeclIndex(file, vector.get(i));
    }
    return out;
}

/// 按当前修订的属性位布局解码原始位字。
fn decodeAttributes(file: *const File, raw: ?flatbuffers.Vector(u64)) Format.Result!Attrs.Attributes {
    var buffer = [_]u64{ 0, 0, 0, 0, 0, 0, 0, 0 };
    const vector = raw orelse return Attrs.decode(&file.revision.attrs, buffer[0..0]);
    if (vector.len() > buffer.len) return error.InvalidAttribute;
    for (0..vector.len()) |i| buffer[i] = vector.get(i);
    return Attrs.decode(&file.revision.attrs, buffer[0..vector.len()]);
}

/// 从表达式表读取注解实参的字面量值。
fn decodeLiteral(file: *const File, expr_raw: u32) Format.Result!Literal {
    if (expr_raw == 0) return .none;
    const exprs = file.pkg.allExprs() orelse return error.InvalidAnnotation;
    if (expr_raw > exprs.len()) return error.InvalidAnnotation;
    const expr = exprs.get(expr_raw - 1);
    if (@backingInt(expr.kind()) != @backingInt(CjoFormat.ExprKind.LitConstExpr)) return .none;
    return switch (expr.info_type()) {
        .LitConstInfo => |info| blk: {
            const text = info.strValue() orelse break :blk .none;
            switch (info.constKind()) {
                .Integer => {
                    if (text.len > 0 and text[0] == '-') {
                        break :blk .{ .integer = std.fmt.parseInt(i64, text, 10) catch return error.InvalidLiteral };
                    }
                    break :blk .{ .unsigned = std.fmt.parseInt(u64, text, 10) catch return error.InvalidLiteral };
                },
                .Float => break :blk .{ .float = std.fmt.parseFloat(f64, text) catch return error.InvalidLiteral },
                .Bool => break :blk .{ .boolean = std.mem.eql(u8, text, "true") },
                .String, .JString, .Rune, .RuneByte => break :blk .{ .string = text },
                .Unit => break :blk .none,
            }
        },
        else => .none,
    };
}

/// 解码声明上的注解列表与字面量实参。
fn decodeAnnotations(file: *const File, arena: std.mem.Allocator, raw: ?flatbuffers.Vector(CjoFormat.Anno)) Format.Result![]const Annotation {
    const vector = raw orelse return &.{};
    var list: std.ArrayListUnmanaged(Annotation) = .empty;
    for (0..vector.len()) |i| {
        const item = vector.get(i);
        const kind = Format.AnnoKind.fromRaw(@intCast(@backingInt(item.kind()))) orelse continue;
        const args_raw = item.args() orelse return error.InvalidAnnotation;
        const args = try arena.alloc(AnnotationArg, args_raw.len());
        for (args, 0..) |*slot, j| {
            const arg = args_raw.get(j);
            const name = arg.name() orelse return error.InvalidAnnotation;
            slot.* = .{ .name = name, .value = try decodeLiteral(file, arg.expr()) };
        }
        try list.append(arena, .{
            .kind = kind,
            .identifier = item.identifier() orelse return error.InvalidAnnotation,
            .args = args,
            .target = try file.decodeFullId(item.target()),
        });
    }
    return try list.toOwnedSlice(arena);
}

/// 解码声明上的泛型形参与约束列表。
fn decodeGeneric(file: *const File, arena: std.mem.Allocator, raw: ?CjoFormat.Generic) Format.Result!?Generic {
    const generic = raw orelse return null;
    const type_params = try decodeIndexVector(file, arena, generic.typeParameters(), false);
    const constraints_raw = generic.constraints();
    const constraints_len: usize = if (constraints_raw) |v| v.len() else 0;
    const constraints = try arena.alloc(GenericConstraint, constraints_len);
    if (constraints_raw) |raw_constraints| {
        for (constraints, 0..) |*slot, i| {
            const item = raw_constraints.get(i);
            slot.* = .{
                .type_ref = try normalizeTypeIndexOptional(file, item.type()),
                .upper_bounds = try decodeIndexVector(file, arena, item.uppers(), true),
                .implicit = item.isImplicitlyIntroduced(),
            };
        }
    }
    return .{ .type_params = type_params, .constraints = constraints };
}

/// 解码名义类型声明详情。
fn decodeNominal(
    file: *const File,
    arena: std.mem.Allocator,
    inherited: anytype,
    body: anytype,
    class_info: ?CjoFormat.ClassInfo,
    enum_info: ?CjoFormat.EnumInfo,
) Format.Result!DeclDetail {
    var detail = NominalDetail{
        .inherited = try decodeIndexVector(file, arena, inherited, true),
        .body = try decodeIndexVector(file, arena, body, false),
    };
    if (class_info) |info| {
        if (info.isAnno()) {
            const first = info.annoTargets();
            if (first == 0xFF) {
                detail.annotation_targets = 0xFFFF;
            } else {
                detail.annotation_targets = (@as(u16, info.annoTargets2()) << 7) | @as(u16, first);
            }
            detail.runtime_visible = info.runtimeVisible();
        }
    }
    if (enum_info) |info| {
        detail.enum_has_arguments = info.hasArguments();
        detail.enum_non_exhaustive = info.nonExhaustive();
    }
    return .{ .nominal = detail };
}

/// 按声明种类解码专属详情联合。
fn decodeDeclDetail(file: *const File, arena: std.mem.Allocator, raw: CjoFormat.Decl, kind: Format.DeclKind) Format.Result!DeclDetail {
    switch (kind) {
        .class_ => switch (raw.info_type()) {
            .ClassInfo => |info| return decodeNominal(
                file,
                arena,
                info.inheritedTypes(),
                info.body(),
                info,
                null,
            ),
            else => return error.InvalidDeclRecord,
        },
        .interface_ => switch (raw.info_type()) {
            .InterfaceInfo => |info| return decodeNominal(
                file,
                arena,
                info.inheritedTypes(),
                info.body(),
                null,
                null,
            ),
            else => return error.InvalidDeclRecord,
        },
        .struct_ => switch (raw.info_type()) {
            .StructInfo => |info| return decodeNominal(
                file,
                arena,
                info.inheritedTypes(),
                info.body(),
                null,
                null,
            ),
            else => return error.InvalidDeclRecord,
        },
        .enum_ => switch (raw.info_type()) {
            .EnumInfo => |info| return decodeNominal(
                file,
                arena,
                info.inheritedTypes(),
                info.body(),
                null,
                info,
            ),
            else => return error.InvalidDeclRecord,
        },
        .extend_ => switch (raw.info_type()) {
            .ExtendInfo => |info| return .{ .extend_ = .{
                .target = try normalizeTypeIndexOptional(file, raw.type()),
                .implemented = try decodeIndexVector(file, arena, info.inheritedTypes(), true),
                .body = try decodeIndexVector(file, arena, info.body(), false),
            } },
            else => return error.InvalidDeclRecord,
        },
        .func_ => switch (raw.info_type()) {
            .FuncInfo => |info| {
                const body = info.funcBody();
                var params: []const u32 = &.{};
                var this_param: ?u32 = null;
                var ret_type: ?u32 = null;
                var has_exported_body = false;
                var always = false;
                if (body) |func_body| {
                    ret_type = try normalizeTypeIndexOptional(file, func_body.retType());
                    has_exported_body = func_body.body() != 0;
                    always = func_body.always();
                    if (func_body.paramLists()) |lists| {
                        if (lists.len() > 0) {
                            const first = lists.get(0);
                            params = try decodeIndexVector(file, arena, first.params(), false);
                            this_param = try normalizeDeclIndexOptional(file, first.thisParam());
                        }
                    }
                }
                return .{ .func_ = .{
                    .params = params,
                    .this_param = this_param,
                    .ret_type = ret_type,
                    .has_exported_body = has_exported_body,
                    .always = always,
                    .is_const = info.isConst(),
                    .is_inline = info.isInline(),
                    .is_fast_native = info.isFastNative(),
                    .operator_kind = @intCast(@backingInt(info.op())),
                    .overflow_policy = @intCast(@backingInt(info.overflowPolicy())),
                } };
            },
            else => return error.InvalidDeclRecord,
        },
        .prop_ => switch (raw.info_type()) {
            .PropInfo => |info| return .{ .prop = .{
                .is_const = info.isConst(),
                .is_mutable = info.isMutable(),
                .getters = try decodeIndexVector(file, arena, info.getters(), false),
                .setters = try decodeIndexVector(file, arena, info.setters(), false),
            } },
            else => return error.InvalidDeclRecord,
        },
        .var_ => switch (raw.info_type()) {
            .VarInfo => |info| return .{ .var_ = .{
                .is_var = info.isVar(),
                .is_const = info.isConst(),
                .is_member_param = info.isMemberParam(),
                .has_initializer = info.initializer() != 0,
                .demode = info.demode(),
            } },
            else => return error.InvalidDeclRecord,
        },
        .var_with_pattern => switch (raw.info_type()) {
            .VarWithPatternInfo => |info| return .{ .var_ = .{
                .is_var = info.isVar(),
                .is_const = info.isConst(),
                .is_member_param = false,
                .has_initializer = info.initializer() != 0,
                .demode = false,
            } },
            else => return error.InvalidDeclRecord,
        },
        .func_param => switch (raw.info_type()) {
            .ParamInfo => |info| return .{ .param = .{
                .is_named = info.isNamedParam(),
                .is_member_param = info.isMemberParam(),
                .has_default = info.defaultVal() != 0,
            } },
            else => return error.InvalidDeclRecord,
        },
        .type_alias => switch (raw.info_type()) {
            .AliasInfo => |info| return .{ .type_alias = .{
                .target = try normalizeTypeIndexOptional(file, info.aliasedTy()),
            } },
            else => return error.InvalidDeclRecord,
        },
        .generic_param => return .{ .generic_param = {} },
        .this_param => return .{ .this_param = {} },
        .built_in => switch (raw.info_type()) {
            .BuiltInInfo => |info| {
                const builtin: Format.BuiltinType = switch (info.builtInType()) {
                    .Array => .raw_array,
                    .VArray => .varray,
                    .CPointer => .cpointer,
                    .CString => .cstring,
                    .CFunc => .cfunc,
                    .Copy => .copy,
                };
                const body_slice = if (file.revision.capabilities.builtin_body)
                    try decodeIndexVector(file, arena, info.body(), false)
                else
                    &.{};
                return .{ .builtin = .{ .builtin = builtin, .body = body_slice } };
            },
            else => return error.InvalidDeclRecord,
        },
        .invalid => return .none,
        else => return .none,
    }
}

/// 归一化可选声明下标；0 表示无效并返回 `null`。
fn normalizeDeclIndexOptional(file: *const File, raw: u32) Format.Result!?u32 {
    if (raw == 0) return null;
    return try normalizeDeclIndex(file, raw);
}

/// 解码单个声明的元数据。
fn decodeDeclMeta(file: *File, index: usize) Format.Result!DeclMeta {
    const arena = file.arena.allocator();
    const all_decls = file.pkg.allDecls() orelse return error.InvalidDeclRecord;
    const raw = all_decls.get(index);
    const kind = Format.DeclKind.fromRaw(@intCast(@backingInt(raw.kind())));
    const export_id = raw.exportId() orelse "";
    return .{
        .kind = kind,
        .is_top_level = raw.isTopLevel(),
        .name = raw.identifier() orelse "",
        .full_package_name = raw.fullPkgName() orelse file.package_name,
        .export_id = export_id,
        .mangled_name = raw.mangledName() orelse "",
        .type_index = try normalizeTypeIndexOptional(file, raw.type()),
        .generic_decl = try file.decodeFullId(raw.genericDecl()),
        .attrs = try decodeAttributes(file, raw.attributes()),
        .generic = try decodeGeneric(file, arena, raw.generic()),
        .annotations = try decodeAnnotations(file, arena, raw.annotations()),
        .detail = try decodeDeclDetail(file, arena, raw, kind),
    };
}

test "拒绝截断与错误标识的缓冲区" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.TruncatedFile, File.parse(gpa, "abc"));
    const bad = [_]u8{ 0x10, 0x00, 0x00, 0x00, 'B', 'A', 'D', '!', 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.InvalidFileIdentifier, File.parse(gpa, &bad));
}

test "拒绝畸形 FlatBuffers 缓冲区" {
    const gpa = std.testing.allocator;
    const bad = [_]u8{ 0xFF, 0xFF, 0xFF, 0x7F, 'C', 'J', 'O', 'F', 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.InvalidFlatBuffer, File.parse(gpa, &bad));
}

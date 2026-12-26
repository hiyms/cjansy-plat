// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 四级可见性判定、跨包导入权限、`extend` 成员可见性、公开签名低可见性暴露检查与引用范围域计算。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const str_interner = @import("../interner/StringInterner.zig");
const type_interner = @import("../interner/TypeInterner.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");
const pkg_state_mod = @import("../db/PackageState.zig");

const AccessContext = ids.AccessContext;
const AccessDomain = ids.AccessDomain;
const Database = db_mod.Database;
const DefId = ids.DefId;
const ExportEntry = pkg_state_mod.ExportEntry;
const ExtendEntry = pkg_state_mod.ExtendEntry;
const InternedId = ids.InternedId;
const PackageId = ids.PackageId;
const PackageInterner = str_interner.PackageInterner;
const PackageRelation = str_interner.PackageRelation;
const PlatformError = file_state_mod.PlatformError;
const TypeId = ids.TypeId;
const Visibility = ids.Visibility;

/// 文件级导入可见性只读视图；用于解析阶段无法取得 `FileResolveData` 时避免回调 `db.resolve`。
pub const ImportVisibilityView = struct {
    pkg_id: PackageId,
    explicit_imports: *const std.AutoHashMapUnmanaged(InternedId, []const ExportEntry),
    explicit_pkg_imports: *const std.AutoHashMapUnmanaged(InternedId, PackageId),
    glob_import_pkgs: []const PackageId,
};

/// 判定 `src_pkg` 能否导入访问级别为 `target_pkg_vis` 的目标包 `target_pkg`：
/// - `public`：任意包可导入；
/// - `protected`：同模块内可导入；
/// - `internal`：本包、后代子包以及直接上一层父包可导入。
pub fn canImportPackage(
    pkg_interner: *const PackageInterner,
    src_pkg: PackageId,
    target_pkg: PackageId,
    target_pkg_vis: Visibility,
) bool {
    const rel = pkg_interner.relation(src_pkg, target_pkg);
    return switch (target_pkg_vis) {
        .public => true,
        .protected => rel != .unrelated,
        .internal => rel == .same_package or rel == .child_of_target or rel == .direct_parent_of_target,
        .private => rel == .same_package,
    };
}

/// 判定给定包层级关系下，非私有声明访问级别 `vis` 是否对调用方包可见（对应 `Modules::IsVisible`）。
pub inline fn isVisibleInRelation(vis: Visibility, rel: PackageRelation) bool {
    return switch (vis) {
        .public => true,
        .protected => rel != .unrelated,
        .internal => rel == .same_package or rel == .child_of_target,
        .private => false,
    };
}

/// 统一访问权限检查：判定 `ctx` 能否访问目标声明 `target_def`。
///
/// 跨模块 `protected` 成员仅要求当前位置位于目标类（`target_def` 的属主）的子类内部或扩展体内；
/// 编译器不校验接收者的静态类型（`TypeCheckUtil.cpp` 的 `IsLegalAccess`），因此接收者类型不参与判定。
pub fn checkAccess(
    db: *Database,
    target_def: DefId,
    ctx: AccessContext,
) PlatformError!bool {
    const entry = try db.getDef(target_def);
    const rel = db.pkg_interner.relation(ctx.pkg_id, target_def.pkg);

    // 顶层声明或扩展块本身
    if (entry.owner == null) {
        if (entry.declared_vis == .private) {
            return if (entry.source_file) |sf| common.FileId.eql(sf, ctx.file_id) else false;
        }
        return isVisibleInRelation(entry.declared_vis, rel);
    }

    // 容器成员或扩展成员
    const owner_def = entry.owner.?;
    const owner_entry = try db.getDef(owner_def);
    if (owner_entry.kind == .extend_) {
        if (entry.declared_vis == .private) {
            return containsDef(ctx.enclosing_defs, owner_def);
        }
        if (rel != .same_package) {
            return try isExtendMemberAccessible(db, ctx.file_id, owner_def, target_def);
        }
        return true;
    }

    // 普通名义类型成员（class / struct / enum / interface）
    switch (entry.declared_vis) {
        .public => return true,
        .private => return containsDef(ctx.enclosing_defs, owner_def),
        .internal => return isVisibleInRelation(.internal, rel),
        .protected => {
            if (rel != .unrelated) return true;
            // 跨模块（含不同子包）访问：当前封闭声明位于目标类的继承链上，或本身是被扩展类型（extend 体内）。
            for (ctx.enclosing_defs) |enc| {
                if (try isEnclosedByOwner(db, enc, owner_def)) return true;
            }
            return false;
        },
    }
}

/// 判定扩展是否已导出：显式导出，或 `std.core` 对包外可见类型的直接扩展在隐式导入下默认导出。
///
/// 指针内存约定：`db` 与 `ext` 仅作只读借用，不转移所有权。
pub fn isExtendExported(db: *const Database, ext: ExtendEntry) bool {
    return ext.is_exported or (ext.is_direct and db.types.known.std_core_pkg == ext.def.pkg);
}

/// 判定某 `extend` 块及其成员 `member_def` 对 `file_id` 是否可见：
/// - 同包扩展总是可见；
/// - `std.core` 对包外可见类型的直接扩展在隐式导入下可见；
/// - 跨包扩展须满足四项条件：扩展已导出、被扩展类型与全部约束上界在 `file_id` 可见、成员已导出、跨包接口扩展中声明该成员的具体接口在 `file_id` 已导入/可见。
pub fn isExtendMemberAccessible(
    db: *Database,
    file_id: common.FileId,
    extend_def: DefId,
    member_def: DefId,
) PlatformError!bool {
    const file_pkg = try db.packageOfFile(file_id);
    if (file_pkg == extend_def.pkg) return true;
    const rd = try db.resolve(file_id);
    const view: ImportVisibilityView = .{
        .pkg_id = rd.pkg_id,
        .explicit_imports = &rd.explicit_imports,
        .explicit_pkg_imports = &rd.explicit_pkg_imports,
        .glob_import_pkgs = rd.glob_import_pkgs,
    };
    return isExtendMemberAccessibleWithView(db, view, extend_def, member_def);
}

/// 使用调用方提供的导入可见性视图判定跨包扩展成员可见性，不触发 `db.resolve`。
pub fn isExtendMemberAccessibleWithView(
    db: *Database,
    view: ImportVisibilityView,
    extend_def: DefId,
    member_def: DefId,
) PlatformError!bool {
    if (view.pkg_id == extend_def.pkg) return true;

    const ext_pkg = try db.packageState(extend_def.pkg);
    const member_entry = try db.getDef(member_def);
    if (member_entry.declared_vis == .private) return false;

    const ext_entry = ext_pkg.findExtend(extend_def) orelse return false;

    // 1. 扩展本身与成员导出级别检查
    const rel = db.pkg_interner.relation(view.pkg_id, extend_def.pkg);
    if (!isExtendExported(db, ext_entry.*)) return false;
    if (!isVisibleInRelation(ext_entry.export_vis, rel)) return false;
    // 成员对外可见性还受被扩展目标类型封顶后的有效可见性约束
    if (!isVisibleInRelation(member_entry.effective_vis, rel)) return false;

    // 2. 校验被扩展类型与泛型约束上界对当前文件可见
    for (ext_entry.constraint_types) |ct_def| {
        if (!(try isTypeVisibleInView(db, view, ct_def))) return false;
    }

    return true;
}

/// 公开签名低可见性类型暴露检查（对应 `cangjie_compiler` 的 `CheckAccessLevelValidity`）：
/// 递归遍历 `referenced_ty` 中的全部名义类型 `T`，按外层名义类型封顶后的四级 `effective_vis` 标量序校验
/// `decl.effective_vis.isNoMoreOpenThan(T.effective_vis)`。
/// 遵循规范豁免：跳过 `extend` 本体以及类型声明的直接父类与父接口列表。
/// 若发现低可见性暴露，返回首个违规类型 `DefId`；合法返回 `null`。
pub fn checkVisibilityExposure(
    db: *Database,
    decl_def: DefId,
    referenced_ty: TypeId,
) PlatformError!?DefId {
    const decl = try db.getDef(decl_def);
    if (decl.effective_vis == .private or decl.kind == .extend_) return null;
    // `cangjie_compiler` 不对 extend 成员执行签名暴露检查，其可见性已由扩展块整体导出级别约束。
    if (decl.owner) |owner_def| {
        const owner = try db.getDef(owner_def);
        if (owner.kind == .extend_) return null;
    }
    const src_vis = decl.effective_vis;
    if (src_vis == .private) return null;
    return checkTyExposureRecursive(db, src_vis, referenced_ty);
}

/// 递归检查语义类型子树中是否引用了可见性低于 `src_vis` 的名义类型。
fn checkTyExposureRecursive(
    db: *Database,
    src_vis: Visibility,
    ty: TypeId,
) PlatformError!?DefId {
    return switch (db.types.get(ty)) {
        .err, .quest, .ideal_int, .ideal_float, .prim, .type_param => null,
        .class_this => |def_id| blk: {
            const target = try db.getDef(def_id);
            break :blk if (!src_vis.isNoMoreOpenThan(target.effective_vis)) def_id else null;
        },
        .cpointer => |inner| checkTyExposureRecursive(db, src_vis, inner),
        .raw_array => |inner| checkTyExposureRecursive(db, src_vis, inner),
        .varray => |v| checkTyExposureRecursive(db, src_vis, v.elem),
        .tuple => |list_id| blk: {
            for (db.types.getList(list_id)) |elem| {
                if (try checkTyExposureRecursive(db, src_vis, elem)) |bad| break :blk bad;
            }
            break :blk null;
        },
        .func => |f| blk: {
            for (db.types.getList(f.params)) |p| {
                if (try checkTyExposureRecursive(db, src_vis, p)) |bad| break :blk bad;
            }
            break :blk try checkTyExposureRecursive(db, src_vis, f.ret);
        },
        .nominal => |n| blk: {
            const target = try db.getDef(n.def);
            if (!src_vis.isNoMoreOpenThan(target.effective_vis)) break :blk n.def;
            for (db.types.getList(n.args)) |arg| {
                if (try checkTyExposureRecursive(db, src_vis, arg)) |bad| break :blk bad;
            }
            break :blk null;
        },
    };
}

/// 计算声明 `def` 的可达文件范围域 `AccessDomain`，专用于 `Database.references` 缩小跨文件扫描范围。
pub fn effectiveDomain(db: *Database, def: DefId) PlatformError!AccessDomain {
    const entry = try db.getDef(def);
    const pkg_state = try db.packageState(def.pkg);
    const vis = Visibility.min(entry.effective_vis, pkg_state.pkg_vis);

    if (entry.declared_vis == .private) {
        if (entry.owner) |owner_def| return .{ .def_body = owner_def };
        if (entry.source_file) |sf| return .{ .file_only = sf };
    }
    return switch (vis) {
        .private => if (entry.source_file) |sf| .{ .file_only = sf } else .{ .package_subtree = def.pkg },
        .internal => if (pkg_state.pkg_vis == .internal)
            .{ .package_subtree_and_parent = def.pkg }
        else
            .{ .package_subtree = def.pkg },
        .protected => if (entry.owner) |owner_def|
            .{ .module_and_subclasses = .{ .module = pkg_state.module_id, .owner = owner_def } }
        else
            .{ .module_only = pkg_state.module_id },
        .public => .everywhere,
    };
}

/// 判定切片中是否包含目标 `DefId`。
fn containsDef(slice: []const DefId, target: DefId) bool {
    for (slice) |d| {
        if (DefId.eql(d, target)) return true;
    }
    return false;
}

/// 判定访问点所在封闭声明 `enclosing_def` 是否位于成员属主 `owner_def` 的继承闭包内
/// （对应 `cangjie_compiler` 的 `SearchTargetDeclForProtectMember`）：
/// - `enclosing_def` 为 `extend` 时以被扩展名义类型为起点；
/// - 起点等于 `owner_def`，或沿 `class` 直接父类链上溯命中 `owner_def` 即成立。
///
/// 与编译器一致，闭包只覆盖类继承链：`protected` 成员属主必为名义类型，扩展引入的接口成员恒公开。
fn isEnclosedByOwner(db: *Database, enclosing_def: DefId, owner_def: DefId) PlatformError!bool {
    var cur = try enclosingTypeOf(db, enclosing_def) orelse return false;
    var guard: u32 = 0;
    while (guard < 64) : (guard += 1) {
        if (DefId.eql(cur, owner_def)) return true;
        const entry = try db.getDef(cur);
        if (entry.kind != .class_) return false;
        const header = try db.nominalHeaderOf(cur);
        // 类只允许一个直接父类；接口实现不计入 protected 成员的属主关系。
        var next: ?DefId = null;
        for (header.supertypes) |super_ty| {
            const super_data = db.types.get(super_ty);
            if (super_data != .nominal) continue;
            const parent = try db.getDef(super_data.nominal.def);
            if (parent.kind != .class_) continue;
            next = super_data.nominal.def;
            break;
        }
        cur = next orelse return false;
    }
    return false;
}

/// 把访问点的封闭声明归一化为类型声明：`extend` 取被扩展的名义类型。
///
/// 非名义扩展目标（基础类型、内置类型）不可能持有 `protected` 成员，返回 `null`。
fn enclosingTypeOf(db: *Database, enclosing_def: DefId) PlatformError!?DefId {
    const entry = try db.getDef(enclosing_def);
    if (entry.kind != .extend_) return enclosing_def;
    const pkg_state = try db.packageState(enclosing_def.pkg);
    const ext = pkg_state.findExtend(enclosing_def) orelse return null;
    return switch (ext.target_kind) {
        .nominal => |target_def| target_def,
        .prim, .builtin => null,
    };
}

/// 判定名义类型 `target_def` 在当前文件中是否处于可见或已导入状态。
/// 判定目标声明是否通过当前文件的显式/通配符导入或同包/std.core 可见。
/// 判定目标声明是否对调用方文件可见（可显式导入或通配符导入及其访问级别）。
pub fn isTypeVisibleInFile(
    db: *Database,
    file: common.FileId,
    target_def: DefId,
) PlatformError!bool {
    const rd = try db.resolve(file);
    const view: ImportVisibilityView = .{
        .pkg_id = rd.pkg_id,
        .explicit_imports = &rd.explicit_imports,
        .explicit_pkg_imports = &rd.explicit_pkg_imports,
        .glob_import_pkgs = rd.glob_import_pkgs,
    };
    return isTypeVisibleInView(db, view, target_def);
}

pub fn isTypeVisibleInView(
    db: *Database,
    view: ImportVisibilityView,
    target_def: DefId,
) PlatformError!bool {
    if (view.pkg_id == target_def.pkg) return true;
    if (db.types.known.std_core_pkg == target_def.pkg) return true;
    const target_entry = db.getDef(target_def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    const rel = db.pkg_interner.relation(view.pkg_id, target_def.pkg);
    if (!isVisibleInRelation(target_entry.declared_vis, rel)) return false;
    for (view.glob_import_pkgs) |gp| {
        if (gp == target_def.pkg) return true;
    }
    var it = view.explicit_imports.valueIterator();
    while (it.next()) |entries| {
        for (entries.*) |exp| {
            if (DefId.eql(exp.def, target_def)) return true;
        }
    }
    var pkg_it = view.explicit_pkg_imports.valueIterator();
    while (pkg_it.next()) |pkg| {
        if (pkg.* == target_def.pkg) return true;
    }
    return false;
}

test "跨包（不同 module）子类内部可访问父类 protected 成员且不校验接收者类型" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 父类所在包与其子类所在包分属不同 module（`package org::name` 的 `name` 决定 module），
    // 因此二者包关系为 `unrelated`，protected 访问必然走「跨 module 子类」分支。
    const base_src =
        \\package demo::protbase
        \\
        \\public open class Base {
        \\    protected func hook(): Int64 {
        \\        1
        \\    }
        \\    private func secret(): Int64 {
        \\        2
        \\    }
        \\    internal func shared(): Int64 {
        \\        3
        \\    }
        \\}
        \\
        \\public open class Mid <: Base {}
    ;
    const base_file = try db.addWorkspaceFile("/prot_x/base.cj", base_src, .{});
    const base_pkg = try db.packageOfFile(base_file);
    const ps_base = try db.packageState(base_pkg);

    // 正例：子类内部以父类类型、子类类型、间接父类类型接收者访问 protected 成员；
    // `extend Base` 体内以被扩展类型为起点，同样可访问。
    const derived_src =
        \\package demo::protuser
        \\import demo::protbase.*
        \\
        \\class Derived <: Base {
        \\    public func viaParentRecv(b: Base): Int64 {
        \\        b.hook()
        \\    }
        \\    public func viaSelfRecv(d: Derived): Int64 {
        \\        d.hook()
        \\    }
        \\}
        \\
        \\class Grand <: Mid {
        \\    public func viaMidRecv(m: Mid): Int64 {
        \\        m.hook()
        \\    }
        \\}
        \\
        \\extend Base {
        \\    public func viaExtend(): Int64 {
        \\        this.hook()
        \\    }
        \\}
    ;
    const derived_file = try db.addWorkspaceFile("/prot_x/derived.cj", derived_src, .{});

    // 反例：非子类作用域，即使接收者是子类实例也不得访问。
    const outsider_src =
        \\package demo::protuser
        \\import demo::protbase.*
        \\
        \\class Outsider {
        \\    public func viaSubclassRecv(d: Derived): Int64 {
        \\        d.hook()
        \\    }
        \\}
    ;
    const outsider_file = try db.addWorkspaceFile("/prot_x/outsider.cj", outsider_src, .{});
    const user_pkg = try db.packageOfFile(derived_file);
    const ps_user = try db.packageState(user_pkg);

    try std.testing.expectEqual(PackageRelation.unrelated, db.pkg_interner.relation(user_pkg, base_pkg));

    const s_base = try db.strings.intern("Base");
    const base_def = ps_base.lookupTop(s_base)[0].def;
    const base_entry = try db.getDef(base_def);
    const s_hook = try db.strings.intern("hook");
    const s_secret = try db.strings.intern("secret");
    const s_shared = try db.strings.intern("shared");
    var hook: ?DefId = null;
    var secret: ?DefId = null;
    var shared: ?DefId = null;
    for (base_entry.members) |member| {
        const entry = try db.getDef(member);
        if (entry.name == s_hook) hook = member;
        if (entry.name == s_secret) secret = member;
        if (entry.name == s_shared) shared = member;
    }

    const s_derived = try db.strings.intern("Derived");
    const derived_def = ps_user.lookupTop(s_derived)[0].def;
    const s_grand = try db.strings.intern("Grand");
    const grand_def = ps_user.lookupTop(s_grand)[0].def;
    const s_outsider = try db.strings.intern("Outsider");
    const outsider_def = ps_user.lookupTop(s_outsider)[0].def;

    const derived_ctx: AccessContext = .{
        .module_id = ps_user.module_id,
        .pkg_id = user_pkg,
        .file_id = derived_file,
        .enclosing_defs = &.{derived_def},
    };
    const grand_ctx: AccessContext = .{
        .module_id = ps_user.module_id,
        .pkg_id = user_pkg,
        .file_id = derived_file,
        .enclosing_defs = &.{grand_def},
    };
    const outsider_ctx: AccessContext = .{
        .module_id = ps_user.module_id,
        .pkg_id = user_pkg,
        .file_id = outsider_file,
        .enclosing_defs = &.{outsider_def},
    };

    const hook_def = hook.?;
    // 子类与间接子类作用域放行；`extend Base` 以被扩展类型为起点，同样放行。
    try std.testing.expect(try checkAccess(&db, hook_def, derived_ctx));
    try std.testing.expect(try checkAccess(&db, hook_def, grand_ctx));
    var extend_ctx: ?AccessContext = null;
    for (ps_user.extends) |ext| {
        if (ext.target_kind != .nominal or !DefId.eql(ext.target_kind.nominal, base_def)) continue;
        extend_ctx = .{
            .module_id = ps_user.module_id,
            .pkg_id = user_pkg,
            .file_id = derived_file,
            .enclosing_defs = &.{ext.def},
        };
        break;
    }
    try std.testing.expect(extend_ctx != null);
    try std.testing.expect(try checkAccess(&db, hook_def, extend_ctx.?));
    // 非子类作用域拒绝。
    try std.testing.expect(!try checkAccess(&db, hook_def, outsider_ctx));
    // `private` / `internal` 规则不受本次调整影响。
    try std.testing.expect(!try checkAccess(&db, secret.?, derived_ctx));
    try std.testing.expect(!try checkAccess(&db, shared.?, derived_ctx));

    // 端到端：子类内部的两类调用不产生诊断，非子类作用域仍报不可访问。
    const derived_diags = try db.allDiagnostics(gpa, derived_file);
    defer gpa.free(derived_diags);
    for (derived_diags) |diag| {
        std.debug.print("跨包 protected 意外诊断: [{d}..{d}] {s}\n", .{ diag.range.start, diag.range.end, diag.message });
    }
    try std.testing.expectEqual(@as(usize, 0), derived_diags.len);

    const outsider_diags = try db.allDiagnostics(gpa, outsider_file);
    defer gpa.free(outsider_diags);
    try std.testing.expectEqual(@as(usize, 1), outsider_diags.len);
    try std.testing.expect(std.mem.indexOf(u8, outsider_diags[0].message, "目标可调用声明在当前作用域不可访问") != null);
}

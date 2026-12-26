// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 控制流与初始化状态追踪及构造器/静态字段/初始化顺序检查。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const diag_emitter = @import("../diag/Emitter.zig");
const package_mod = @import("../resolve/package.zig");
const context_mod = @import("Context.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;

/// 容器内受追踪的字段信息（用于构造器出口完整性与初始化顺序检查）。
pub const TrackedField = struct {
    def_id: DefId,
    name: []const u8,
    range: common.TextRange,
    is_static: bool,
    has_init: bool,
    /// 是否为主构造器声明的成员形参字段（在主构造器内由形参自动初始化）。
    is_primary_param: bool = false,
};

/// 收集容器声明的全部直接成员变量字段信息。
///
/// 指针内存约定：返回切片由调用者传入的 `alloc` 分配，使用结束后由调用者负责释放。
pub fn collectContainerFields(
    db: *Database,
    alloc: std.mem.Allocator,
    owner_def: DefId,
    members: []const common.HirItem,
) PlatformError![]TrackedField {
    var list: std.ArrayListUnmanaged(TrackedField) = .empty;
    errdefer list.deinit(alloc);

    const owner_entry = try db.getDef(owner_def);
    for (owner_entry.members) |m_def| {
        const me = try db.getDef(m_def);
        if (me.kind != .field) continue;
        var has_init = false;
        var is_primary_param = false;
        var decl_range = common.TextRange.zero;
        if (me.origin) |orig| {
            if (orig == .binding_var) {
                if (orig.binding_var.member_idx) |midx| {
                    if (midx < members.len) {
                        const member = package_mod.unwrapMacroItem(&members[midx]);
                        if (member.* == .binding) {
                            has_init = member.binding.init != null;
                            decl_range = member.binding.range;
                        }
                    }
                }
            } else {
                is_primary_param = true;
            }
        } else {
            is_primary_param = true;
        }
        try list.append(alloc, .{
            .def_id = m_def,
            .name = db.strings.get(me.name),
            .range = decl_range,
            .is_static = me.flags.is_static,
            .has_init = has_init,
            .is_primary_param = is_primary_param,
        });
    }
    return list.toOwnedSlice(alloc);
}

/// 计算声明来源所指向顶层声明项的区间，用于回退为具体位置，避免发出零长度位置。
fn defOriginRange(db: *Database, origin: pkg_state_mod.DefOrigin) PlatformError!common.TextRange {
    const lowered = try db.lower(origin.fileId());
    const idx = origin.itemId().index();
    if (idx >= lowered.hir_file.items.len) return .{ .start = 0, .end = 1 };
    return lowered.hir_file.items[idx].range();
}

/// 计算声明条目所属顶层声明项的诊断区间。
fn ownerDeclRange(db: *Database, entry: *const pkg_state_mod.DefEntry) PlatformError!common.TextRange {
    if (entry.origin) |origin| return defOriginRange(db, origin);
    return .{ .start = 0, .end = 1 };
}

/// 计算字段诊断区间：字段自身区间有效时使用字段区间，否则回退到所属容器的声明区间。
fn fieldDiagRange(
    db: *Database,
    f: TrackedField,
    owner_entry: *const pkg_state_mod.DefEntry,
) PlatformError!common.TextRange {
    if (f.range.start < f.range.end) return f.range;
    return ownerDeclRange(db, owner_entry);
}

/// 校验容器内全部成员的构造器初始化完整性、`this`/`super` 位置与实参、父类无参构造器、
/// 静态成员初始化、递归构造与成员初始化顺序。
pub fn checkContainerInitRules(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    owner_def: DefId,
    members: []const common.HirItem,
) PlatformError!void {
    const owner_entry = try db.getDef(owner_def);
    if (owner_entry.kind != .class_ and owner_entry.kind != .struct_) return;

    const fields = try collectContainerFields(db, db.gpa, owner_def, members);
    defer db.gpa.free(fields);
    const inherit_model = try db.nominalModel(owner_def);

    // 1. 静态成员未初始化检查
    var has_static_init = false;
    var static_init_body: ?*const common.BlockExpr = null;
    var static_init_range = common.TextRange.zero;
    for (members) |*mem| {
        const uw = package_mod.unwrapMacroItem(mem);
        if (uw.* == .init) {
            if (std.mem.indexOfScalar(common.Modifier, uw.init.modifiers, .static) != null) {
                has_static_init = true;
                static_init_body = uw.init.body;
                static_init_range = uw.init.range;
            }
        }
    }
    for (fields) |f| {
        if (!f.is_static or f.has_init) continue;
        if (!has_static_init) {
            try diag_emitter.emit(diags, arena, file, try fieldDiagRange(db, f, owner_entry), .typeck, .sema_type_uninitialized_static_field);
        } else if (static_init_body) |body| {
            if (!blockAssignsField(body, f.name)) {
                try diag_emitter.emit(diags, arena, file, static_init_range, .typeck, .sema_type_uninitialized_static_field);
            }
        }
    }

    // 2. 成员声明初始化顺序检查：字段初值中不得引用声明在后且未初始化的同类字段，且不得引用 this/super
    const owner_name_opt: []const u8 = db.strings.get(owner_entry.name);
    for (members, 0..) |*mem, idx| {
        const cur_mem = package_mod.unwrapMacroItem(mem);
        if (cur_mem.* != .binding) continue;
        const init_e = cur_mem.binding.init orelse continue;
        const cur_static = std.mem.indexOfScalar(common.Modifier, cur_mem.binding.modifiers, .static) != null;
        if (exprCallsNamedConstructor(init_e, owner_name_opt)) {
            try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_recursive_constructor_call);
        }
        if (exprMentionsThisOrSuper(init_e)) {
            if (cur_static) {
                try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_this_or_super_not_allowed_to_initialize_static_member);
            } else {
                try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_this_or_super_not_allowed_to_initialize_non_static);
            }
        }
        if (!cur_static) {
            // 非静态字段初值中引用成员函数或属性属于非法成员使用；字段顺序由下方声明顺序检查负责。
            for (members) |*other_mem| {
                const other = package_mod.unwrapMacroItem(other_mem);
                var other_name: ?[]const u8 = null;
                var other_static = false;
                switch (other.*) {
                    .prop => |op| {
                        other_static = std.mem.indexOfScalar(common.Modifier, op.modifiers, .static) != null;
                        other_name = op.name.text;
                    },
                    .func => |of| {
                        other_static = std.mem.indexOfScalar(common.Modifier, of.modifiers, .static) != null;
                        if (of.name == .ident) other_name = of.name.ident.text;
                    },
                    else => {},
                }
                if (other_static) continue;
                if (other_name) |on| {
                    if (exprMentionsIdent(init_e, on)) {
                        try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_illegal_usage_of_member);
                        break;
                    }
                }
            }
            if (inherit_model) |im| {
                for (im.inherited) |isig| {
                    if (isig.this_mode == .static_) continue;
                    if (exprMentionsIdent(init_e, db.strings.get(isig.name))) {
                        if (isig.kind == .field) {
                            try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_illegal_usage_of_super_member);
                        } else {
                            try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_illegal_usage_of_member);
                        }
                        break;
                    }
                }
            }
            // 字段初始化器内嵌套函数/lambda 捕获本类型成员在成员均初始化前非法。
            for (fields) |f| {
                if (f.is_static) continue;
                if (exprClosureMentionsIdent(init_e, f.name)) {
                    try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_illegal_usage_of_member);
                    break;
                }
            }
        }
        // 初始化器引用先前声明但尚无初值的字段（如 record 字段默认值引用前序字段）
        if (!cur_static) {
            for (members[0..idx]) |*earlier| {
                const earlier_mem = package_mod.unwrapMacroItem(earlier);
                if (earlier_mem.* != .binding) continue;
                if (earlier_mem.binding.init != null) continue;
                const earlier_static = std.mem.indexOfScalar(common.Modifier, earlier_mem.binding.modifiers, .static) != null;
                if (earlier_static != cur_static) continue;
                if (patternFirstIdentName(earlier_mem.binding.pattern)) |en| {
                    if (exprMentionsIdent(init_e, en)) {
                        try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_used_before_initialization);
                        break;
                    }
                }
            }
        }
        for (members[idx + 1 ..]) |*later| {
            const later_mem = package_mod.unwrapMacroItem(later);
            if (later_mem.* != .binding) continue;
            const later_static = std.mem.indexOfScalar(common.Modifier, later_mem.binding.modifiers, .static) != null;
            if (later_static != cur_static) continue;
            if (patternFirstIdentName(later_mem.binding.pattern)) |later_name| {
                if (exprMentionsIdent(init_e, later_name)) {
                    try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_member_used_before_init);
                } else if (owner_name_opt.len > 0 and queryExpr(init_e, .{
                    .kind = .mentions_owner_member,
                    .owner_type_name = owner_name_opt,
                    .owner_member_name = later_name,
                })) {
                    try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_used_before_initialization);
                }
            }
        }
    }

    // 3. 检查父类是否存在无参构造器（当 class 存在直接父类且构造器未显式调用 this/super 时需要）
    const super_needs_explicit_call = try superClassLacksNoArgCtor(db, owner_def);

    // 4. 构造器体逐项检查（this/super 位置、实参引用成员、主构造器禁 this、出口未初始化字段、父类无参构造器、递归构造）
    var ctor_count: usize = 0;
    var this_delegators: usize = 0;
    for (members) |*mem| {
        const uw = package_mod.unwrapMacroItem(mem);
        switch (uw.*) {
            .init => |in| {
                if (std.mem.indexOfScalar(common.Modifier, in.modifiers, .static) != null) continue;
                ctor_count += 1;
                const info = try checkCtorBody(db, diags, arena, file, owner_def, owner_entry, fields, in.params, in.body, in.range, false, super_needs_explicit_call);
                if (info.calls_this) this_delegators += 1;
            },
            .primary_ctor => |pc| {
                ctor_count += 1;
                const info = try checkCtorBody(db, diags, arena, file, owner_def, owner_entry, fields, pc.params, pc.body, pc.range, true, super_needs_explicit_call);
                if (info.calls_this) this_delegators += 1;
            },
            else => {},
        }
    }
    if (ctor_count == 0) {
        // @C 结构体由 FFI 布局声明，不按默认构造器要求字段在声明处初始化；这是平台策略。
        if (!owner_entry.flags.is_c) {
            for (fields) |f| {
                if (f.is_static or f.has_init or f.is_primary_param) continue;
                try diag_emitter.emit(diags, arena, file, try fieldDiagRange(db, f, owner_entry), .typeck, .sema_class_uninitialized_field);
            }
        }
        if (owner_entry.kind == .class_ and super_needs_explicit_call) {
            try diag_emitter.emit(diags, arena, file, try ownerDeclRange(db, owner_entry), .typeck, .sema_no_non_param_constructor_in_super_class);
        }
    }
    // 构造器默认形参值不得引用继承成员
    try checkInheritedCtorDefaults(db, diags, arena, file, owner_def, members);
    // 全部实例构造器均通过 `this(...)` 委托而无基础构造器时必然构成递归构造环
    if (ctor_count > 0 and this_delegators == ctor_count) {
        for (members) |*mem| {
            const uw = package_mod.unwrapMacroItem(mem);
            if (uw.* == .init and std.mem.indexOfScalar(common.Modifier, uw.init.modifiers, .static) == null) {
                try diag_emitter.emit(diags, arena, file, uw.init.range, .typeck, .sema_recursive_constructor_call);
                break;
            }
        }
    }
}

/// 单个构造器体扫描结果。
const CtorBodySummary = struct {
    calls_this: bool = false,
    calls_super: bool = false,
};

/// 检查单个实例构造器或主构造器体内的初始化完整性与 `this`/`super` 规则。
fn checkCtorBody(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    owner_def: DefId,
    owner_entry: *const pkg_state_mod.DefEntry,
    fields: []const TrackedField,
    params: []const common.Param,
    body: *const common.BlockExpr,
    ctor_range: common.TextRange,
    is_primary: bool,
    super_needs_explicit_call: bool,
) PlatformError!CtorBodySummary {
    var summary: CtorBodySummary = .{};
    const is_open_or_abstract = try context_mod.isOpenOrAbstractClass(db, owner_def);
    const owner_name: []const u8 = db.strings.get(owner_entry.name);

    var initialized = try db.gpa.alloc(bool, fields.len);
    defer db.gpa.free(initialized);
    for (fields, 0..) |f, i| {
        initialized[i] = f.is_static or f.has_init or (is_primary and f.is_primary_param);
    }

    var member_names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer member_names.deinit(db.gpa);
    for (owner_entry.members) |m_def| {
        const me = try db.getDef(m_def);
        if (me.flags.is_static) continue;
        if (me.kind == .constructor or me.kind == .primary_ctor or me.kind == .finalizer or me.kind == .field) continue;
        try member_names.append(db.gpa, db.strings.get(me.name));
    }
    if (try db.nominalModel(owner_def)) |model| {
        for (model.inherited) |isig| {
            if (isig.this_mode == .static_) continue;
            if (isig.kind == .field) continue;
            try member_names.append(db.gpa, db.strings.get(isig.name));
        }
    }

    var shadow_names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer shadow_names.deinit(db.gpa);
    for (params) |param_node| {
        const p = package_mod.unwrapHirParam(param_node) orelse continue;
        if (p.name) |n| try shadow_names.append(db.gpa, n.text);
    }

    // 构造器默认值不得直接递归调用当前类型的构造器。
    for (params) |param_node| {
        const p = package_mod.unwrapHirParam(param_node) orelse continue;
        if (p.default_value) |dv| {
            if (exprCallsNamedConstructor(dv, owner_name)) {
                try diag_emitter.emit(diags, arena, file, dv.range(), .typeck, .sema_recursive_constructor_call);
            }
        }
    }

    var reported_uninit = false;
    var stmt_index: usize = 0;
    var super_ready = true;
    for (body.stmts) |*stmt| {
        if (stmtDelegateCtorCall(stmt) != .none or (stmt.* == .expr and exprDelegateCtorCall(stmt.expr.value) != .none)) {
            super_ready = false;
            break;
        }
    }
    if (body.tail) |tail_e| {
        if (exprDelegateCtorCall(tail_e) != .none) super_ready = false;
    }
    for (body.stmts) |*stmt| {
        const call_kind = stmtDelegateCtorCall(stmt);
        if (call_kind != .none) {
            if (stmt_index > 0) {
                try diag_emitter.emit(diags, arena, file, stmt.range(), .typeck, .sema_illegal_place_of_calling_this_or_super);
            }
            if (call_kind == .this_) {
                summary.calls_this = true;
                if (is_primary) {
                    try diag_emitter.emit(diags, arena, file, stmt.range(), .typeck, .sema_invalid_calling_this_in_primary_ctor);
                }
            } else if (call_kind == .super_) {
                summary.calls_super = true;
            }
            // 检查 this(...)/super(...) 实参是否引用当前类型实例成员
            if (stmt.* == .expr and stmt.expr.value.* == .call) {
                for (stmt.expr.value.call.args) |arg| {
                    if (exprMentionsThisOrSuper(arg.value)) {
                        try diag_emitter.emit(diags, arena, file, arg.range, .typeck, .sema_member_in_ctor_args);
                        continue;
                    }
                    for (fields) |f| {
                        if (!f.is_static and exprMentionsFieldUnshadowed(arg.value, f.name, shadow_names.items)) {
                            try diag_emitter.emit(diags, arena, file, arg.range, .typeck, .sema_member_in_ctor_args);
                            break;
                        }
                    }
                }
            }
        }

        // open/abstract 类构造器内禁止把 `this` 当作独立值表达式使用
        if (is_open_or_abstract and stmtUsesThisAsValue(stmt)) {
            try diag_emitter.emit(diags, arena, file, stmt.range(), .typeck, .sema_this_as_expr_in_ctor);
        }
        if (stmtCallsNamedConstructor(stmt, owner_name) and call_kind == .none) {
            try diag_emitter.emit(diags, arena, file, stmt.range(), .typeck, .sema_recursive_constructor_call);
        }

        if (anyFieldUninitialized(initialized) and call_kind == .none) {
            try checkStmtMemberUsageBeforeInit(diags, arena, file, stmt, fields, initialized, member_names.items, shadow_names.items, super_ready);
            if (try scanStmtReturns(db, diags, arena, file, stmt, fields, initialized)) {
                reported_uninit = true;
            }
        }
        if (call_kind == .this_ or call_kind == .super_) {
            super_ready = true;
        }
        if (call_kind == .this_) {
            for (initialized) |*v| v.* = true;
        }
        if (stmt.* == .binding) {
            if (patternFirstIdentName(stmt.binding.pattern)) |n| try shadow_names.append(db.gpa, n);
        }
        stmt_index += 1;
    }

    // 同时检查尾表达式（单语句构造器体如 `{ super(x) }` 在 HIR 中位于 `body.tail`）
    if (body.tail) |tail_e| {
        const tail_call_kind = exprDelegateCtorCall(tail_e);
        if (tail_call_kind != .none) {
            if (stmt_index > 0) {
                try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_illegal_place_of_calling_this_or_super);
            }
            if (tail_call_kind == .this_) {
                summary.calls_this = true;
                if (is_primary) {
                    try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_invalid_calling_this_in_primary_ctor);
                }
            } else if (tail_call_kind == .super_) {
                summary.calls_super = true;
            }
            if (tail_e.* == .call) {
                for (tail_e.call.args) |arg| {
                    if (exprMentionsThisOrSuper(arg.value)) {
                        try diag_emitter.emit(diags, arena, file, arg.range, .typeck, .sema_member_in_ctor_args);
                        continue;
                    }
                    for (fields) |f| {
                        if (!f.is_static and exprMentionsFieldUnshadowed(arg.value, f.name, shadow_names.items)) {
                            try diag_emitter.emit(diags, arena, file, arg.range, .typeck, .sema_member_in_ctor_args);
                            break;
                        }
                    }
                }
            }
        }
        if (is_open_or_abstract and exprUsesThisAsValue(tail_e)) {
            try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_this_as_expr_in_ctor);
        }
        if (owner_name.len != 0 and tail_call_kind == .none and exprCallsNamedConstructor(tail_e, owner_name)) {
            try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_recursive_constructor_call);
        }
        if (tail_call_kind == .none and anyFieldUninitialized(initialized)) {
            if (exprUsesMemberBeforeInit(tail_e, fields, initialized, member_names.items, shadow_names.items, super_ready)) {
                try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_illegal_usage_of_member);
            }
            if (try scanExprReturns(db, diags, arena, file, tail_e, fields, initialized)) {
                reported_uninit = true;
            }
        }
        if (tail_call_kind == .this_ or tail_call_kind == .super_) super_ready = true;
    }

    // 检查省略 super(...) 时父类是否缺少无参构造器
    if (super_needs_explicit_call and !summary.calls_this and !summary.calls_super) {
        try diag_emitter.emit(diags, arena, file, ctor_range, .typeck, .sema_no_non_param_constructor_in_super_class);
    }

    // 出口处检查所有无声明初值的实例字段是否已完成初始化（调用 `this(...)` 后视为全部已初始化）
    if (!summary.calls_this and !blockTerminatesByThrow(body) and !reported_uninit) {
        for (fields) |f| {
            if (f.is_static or f.has_init) continue;
            if (is_primary and f.is_primary_param) continue;
            if (!blockAssignsField(body, f.name)) {
                const range = if (ctor_range.start < ctor_range.end) ctor_range else try ownerDeclRange(db, owner_entry);
                try diag_emitter.emit(diags, arena, file, range, .typeck, .sema_class_uninitialized_field);
            }
        }
    }
    return summary;
}

/// 检查构造器默认形参值是否引用父类型继承成员（形参自身名称不算成员引用）。
fn checkInheritedCtorDefaults(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    owner_def: DefId,
    members: []const common.HirItem,
) PlatformError!void {
    const model = (try db.nominalModel(owner_def)) orelse return;
    for (members) |*mem| {
        const uw = package_mod.unwrapMacroItem(mem);
        const params: []const common.Param = switch (uw.*) {
            .init => |in| if (std.mem.indexOfScalar(common.Modifier, in.modifiers, .static) == null) in.params else continue,
            .primary_ctor => |pc| pc.params,
            else => continue,
        };
        var prev_names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer prev_names.deinit(db.gpa);
        for (params) |param_node| {
            const p = package_mod.unwrapHirParam(param_node) orelse continue;
            if (p.default_value) |dv| {
                for (model.inherited) |inherited| {
                    if (inherited.this_mode == .static_) continue;
                    const iname = db.strings.get(inherited.name);
                    var shadowed = false;
                    for (prev_names.items) |pn| {
                        if (std.mem.eql(u8, pn, iname)) {
                            shadowed = true;
                            break;
                        }
                    }
                    if (shadowed) continue;
                    if (exprMentionsIdent(dv, iname)) {
                        try diag_emitter.emit(diags, arena, file, dv.range(), .typeck, .sema_ctor_default_value_ref);
                        break;
                    }
                }
            }
            if (p.name) |n| try prev_names.append(db.gpa, n.text);
        }
    }
}

/// 判定是否仍有需要初始化的实例字段未完成赋值。
fn anyFieldUninitialized(initialized: []const bool) bool {
    for (initialized) |v| if (!v) return true;
    return false;
}

/// 表达式查询类型。
const ExprQueryKind = enum {
    uses_member_before_init,
    mentions_this_or_super,
    mentions_ident,
    mentions_owner_member,
    calls_named_constructor,
};

/// 表达式查询上下文：把不同检查归结为同一遍历器上的叶子谓词。
const ExprQuery = struct {
    kind: ExprQueryKind,
    fields: []const TrackedField = &.{},
    initialized: []const bool = &.{},
    member_names: []const []const u8 = &.{},
    shadow_names: []const []const u8 = &.{},
    super_ready: bool = true,
    ident: []const u8 = "",
    owner_type_name: []const u8 = "",
    owner_member_name: []const u8 = "",

    /// 判断当前节点本身是否命中查询条件。
    fn hit(self: ExprQuery, expr: *const common.HirExpr) bool {
        return switch (self.kind) {
            .uses_member_before_init => self.hitUsesMember(expr),
            .mentions_this_or_super => self.hitThisOrSuper(expr),
            .mentions_ident => self.hitIdent(expr),
            .mentions_owner_member => self.hitOwnerMember(expr),
            .calls_named_constructor => self.hitNamedCtor(expr),
        };
    }

    /// 判定路径节点是否在未初始化时引用了成员。
    fn hitUsesMember(self: ExprQuery, expr: *const common.HirExpr) bool {
        const p = switch (expr.*) {
            .path => |path| path,
            else => return false,
        };
        if (p.segments.len == 0) return false;
        const head = p.segments[0].name;
        if (!head.is_raw and (std.mem.eql(u8, head.text, "this") or std.mem.eql(u8, head.text, "super"))) {
            if (std.mem.eql(u8, head.text, "super")) {
                if (p.segments.len == 1) return true;
                return !self.super_ready;
            }
            if (p.segments.len == 1) return true;
            const member = p.segments[1].name.text;
            for (self.fields, 0..) |f, i| {
                if (std.mem.eql(u8, member, f.name)) return !self.initialized[i];
            }
            for (self.member_names) |name| {
                if (std.mem.eql(u8, member, name)) return false;
            }
            return false;
        }
        for (self.shadow_names) |name| {
            if (std.mem.eql(u8, head.text, name)) return false;
        }
        for (self.fields, 0..) |f, i| {
            if (!self.initialized[i] and std.mem.eql(u8, head.text, f.name)) return true;
        }
        for (self.member_names) |name| {
            if (std.mem.eql(u8, head.text, name)) return true;
        }
        return false;
    }

    /// 判定表达式节点是否为裸 `this` 或任何 `super` 引用（对齐 cjc `CheckThisOrSuperInInitializer`）。
    fn hitThisOrSuper(self: ExprQuery, expr: *const common.HirExpr) bool {
        _ = self;
        const p = switch (expr.*) {
            .path => |path| path,
            else => return false,
        };
        if (p.segments.len == 0) return false;
        const head = p.segments[0].name;
        if (head.is_raw) return false;
        if (std.mem.eql(u8, head.text, "super")) return true;
        return std.mem.eql(u8, head.text, "this") and p.segments.len == 1;
    }

    /// 判定表达式节点是否引用了指定名字的成员或标识符。
    fn hitIdent(self: ExprQuery, expr: *const common.HirExpr) bool {
        for (self.shadow_names) |name| {
            if (std.mem.eql(u8, name, self.ident)) return false;
        }
        switch (expr.*) {
            .path => |p| {
                if (p.segments.len == 1 and std.mem.eql(u8, p.segments[0].name.text, self.ident)) return true;
                if (p.segments.len == 2 and !p.segments[0].name.is_raw and
                    std.mem.eql(u8, p.segments[0].name.text, "this") and
                    std.mem.eql(u8, p.segments[1].name.text, self.ident)) return true;
                return false;
            },
            .field => |f| {
                const base = f.base;
                return base.* == .path and base.path.segments.len == 1 and !base.path.segments[0].name.is_raw and
                    std.mem.eql(u8, base.path.segments[0].name.text, "this") and
                    std.mem.eql(u8, f.name.text, self.ident);
            },
            else => return false,
        }
    }

    /// 判定表达式节点是否为 `Owner.member` 形式的成员访问。
    fn hitOwnerMember(self: ExprQuery, expr: *const common.HirExpr) bool {
        const p = switch (expr.*) {
            .path => |path| path,
            else => return false,
        };
        if (p.segments.len != 2) return false;
        return std.mem.eql(u8, p.segments[0].name.text, self.owner_type_name) and
            std.mem.eql(u8, p.segments[1].name.text, self.owner_member_name);
    }

    /// 判定表达式节点是否为对指定名字构造器的直接调用。
    fn hitNamedCtor(self: ExprQuery, expr: *const common.HirExpr) bool {
        const c = switch (expr.*) {
            .call => |call| call,
            else => return false,
        };
        const callee = c.callee;
        if (callee.* != .path) return false;
        const segs = callee.path.segments;
        return segs.len == 1 and !segs[0].name.is_raw and std.mem.eql(u8, segs[0].name.text, self.ident);
    }
};

/// 在表达式子树上执行统一查询：先判断当前节点，再穷尽遍历所有子表达式。
fn queryExpr(expr: *const common.HirExpr, q: ExprQuery) bool {
    if (q.hit(expr)) return true;
    switch (expr.*) {
        .int_lit, .float_lit, .rune_lit, .string_lit, .bool_lit, .unit_lit, .wildcard, .path, .jump, .quote => return false,
        .str_interp => |si| {
            for (si.parts) |part| switch (part) {
                .text => {},
                .interpolation => |it| if (queryBlock(it.body, q)) return true,
            };
            return false;
        },
        .field => |f| {
            if (q.kind == .mentions_this_or_super) {
                return switch (f.base.*) {
                    .path => |bp| bp.segments.len > 0 and !bp.segments[0].name.is_raw and std.mem.eql(u8, bp.segments[0].name.text, "super"),
                    else => queryExpr(f.base, q),
                };
            }
            return queryExpr(f.base, q);
        },
        .optional => |o| return queryExpr(o.operand, q),
        .call => |c| {
            if (queryExpr(c.callee, q)) return true;
            for (c.args) |arg| if (queryExpr(arg.value, q)) return true;
            if (c.trailing_lambda) |tl| if (queryExpr(tl, q)) return true;
            return false;
        },
        .index => |ix| {
            if (queryExpr(ix.base, q)) return true;
            for (ix.indices) |*e| if (queryExpr(e, q)) return true;
            return false;
        },
        .inc_dec => |id| return queryExpr(id.operand, q),
        .unary => |u| return queryExpr(u.operand, q),
        .binary => |b| return queryExpr(b.lhs, q) or queryExpr(b.rhs, q),
        .assign => |a| {
            if (q.kind == .uses_member_before_init) return queryExpr(a.rhs, q);
            return queryExpr(a.lhs, q) or queryExpr(a.rhs, q);
        },
        .range_expr => |r| {
            if (r.start) |s| if (queryExpr(s, q)) return true;
            if (r.end) |e| if (queryExpr(e, q)) return true;
            if (r.step) |st| if (queryExpr(st, q)) return true;
            return false;
        },
        .is_expr => |ie| return queryExpr(ie.operand, q),
        .as_expr => |ae| return queryExpr(ae.operand, q),
        .type_conv => |tc| return queryExpr(tc.value, q),
        .varray => |va| {
            for (va.args) |arg| if (queryExpr(arg.value, q)) return true;
            if (va.trailing_lambda) |tl| if (queryExpr(tl, q)) return true;
            return false;
        },
        .tuple_lit => |t| {
            for (t.elements) |*el| if (queryExpr(el, q)) return true;
            return false;
        },
        .array_lit => |al| {
            for (al.elements) |*el| if (queryExpr(el.value, q)) return true;
            return false;
        },
        .block => |*b| return queryBlock(b, q),
        .let_destructor => |ld| return queryExpr(ld.value, q),
        .if_expr => |ie| {
            if (queryExpr(ie.condition, q)) return true;
            if (queryBlock(ie.then_branch, q)) return true;
            if (ie.else_branch) |eb| if (queryExpr(eb, q)) return true;
            return false;
        },
        .match_expr => |me| {
            if (me.selector) |sel| if (queryExpr(sel, q)) return true;
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.guard) |g| if (queryExpr(g, q)) return true;
                    if (queryBlock(pc.body, q)) return true;
                },
                .expr => |ec| {
                    if (ec.value.* != .wildcard and queryExpr(ec.value, q)) return true;
                    if (queryBlock(ec.body, q)) return true;
                },
            };
            return false;
        },
        .while_expr => |we| return queryExpr(we.condition, q) or queryBlock(we.body, q),
        .do_while_expr => |dw| return queryBlock(dw.body, q) or queryExpr(dw.condition, q),
        .for_in_expr => |fi| {
            if (queryExpr(fi.iterable, q)) return true;
            if (fi.guard) |g| if (queryExpr(g, q)) return true;
            return queryBlock(fi.body, q);
        },
        .try_expr => |te| {
            for (te.resources) |res| {
                if (res.init) |ie| if (queryExpr(ie, q)) return true;
            }
            if (queryBlock(te.body, q)) return true;
            for (te.clauses) |cl| switch (cl) {
                .catch_ => |cc| if (queryBlock(cc.body, q)) return true,
                .handle => |hc| if (queryBlock(hc.body, q)) return true,
            };
            if (te.finally) |fin| if (queryBlock(fin, q)) return true;
            return false;
        },
        .throw_expr => |th| return queryExpr(th.value, q),
        .return_expr => |r| return if (r.value) |v| queryExpr(v, q) else false,
        .lambda => |lam| {
            for (lam.params) |param_node| {
                const p = package_mod.unwrapHirParam(param_node) orelse continue;
                if (p.default_value) |dv| if (queryExpr(dv, q)) return true;
            }
            var shadow_buf: [16][]const u8 = undefined;
            var shadow_len: usize = 0;
            const keep = @min(q.shadow_names.len, shadow_buf.len);
            for (q.shadow_names[0..keep]) |name| {
                shadow_buf[shadow_len] = name;
                shadow_len += 1;
            }
            for (lam.params) |param_node| {
                const p = package_mod.unwrapHirParam(param_node) orelse continue;
                const pn = p.name orelse continue;
                if (shadow_len < shadow_buf.len) {
                    shadow_buf[shadow_len] = pn.text;
                    shadow_len += 1;
                }
            }
            var q2 = q;
            q2.shadow_names = shadow_buf[0..shadow_len];
            return queryBlock(lam.body, q2);
        },
        .spawn => |sp| {
            if (sp.context) |c| if (queryExpr(c, q)) return true;
            return queryExpr(sp.task, q);
        },
        .synchronized => |sy| return queryExpr(sy.mutex, q) or queryBlock(sy.body, q),
        .unsafe => |us| return queryBlock(us.body, q),
        .macro_call => |mc| return if (mc.inner) |inner| queryExpr(inner, q) else false,
        .if_available => |ia| {
            for (ia.args) |arg| if (queryExpr(arg.value, q)) return true;
            return false;
        },
        .perform => |pf| return queryExpr(pf.value, q),
        .resume_expr => |re| {
            if (re.value) |v| if (queryExpr(v, q)) return true;
            if (re.modifier_value) |v| if (queryExpr(v, q)) return true;
            return false;
        },
    }
}

/// 在语句块上执行统一查询。
fn queryBlock(block: *const common.BlockExpr, q: ExprQuery) bool {
    for (block.stmts) |*stmt| switch (stmt.*) {
        .binding => |b| if (b.init) |ie| if (queryExpr(ie, q)) return true,
        .expr => |es| if (queryExpr(es.value, q)) return true,
        .item => |it| switch (it) {
            .func => |f| {
                for (f.params) |param_node| {
                    const p = package_mod.unwrapHirParam(param_node) orelse continue;
                    if (p.default_value) |dv| if (queryExpr(dv, q)) return true;
                }
                if (f.body) |body| if (queryBlock(body, q)) return true;
            },
            .binding => |b| if (b.init) |ie| if (queryExpr(ie, q)) return true,
            else => {},
        },
    };
    if (block.tail) |tail| return queryExpr(tail, q);
    return false;
}

/// 判定表达式是否在字段未全部初始化时引用了 `this`、`super` 或实例成员。
fn exprUsesMemberBeforeInit(
    expr: *const common.HirExpr,
    fields: []const TrackedField,
    initialized: []const bool,
    member_names: []const []const u8,
    shadow_names: []const []const u8,
    super_ready: bool,
) bool {
    return queryExpr(expr, .{
        .kind = .uses_member_before_init,
        .fields = fields,
        .initialized = initialized,
        .member_names = member_names,
        .shadow_names = shadow_names,
        .super_ready = super_ready,
    });
}

/// 判定语句块中是否在字段未全部初始化时引用了实例成员。
fn blockUsesMemberBeforeInit(
    block: *const common.BlockExpr,
    fields: []const TrackedField,
    initialized: []const bool,
    member_names: []const []const u8,
    shadow_names: []const []const u8,
    super_ready: bool,
) bool {
    return queryBlock(block, .{
        .kind = .uses_member_before_init,
        .fields = fields,
        .initialized = initialized,
        .member_names = member_names,
        .shadow_names = shadow_names,
        .super_ready = super_ready,
    });
}

/// 判定表达式是否引用了 `this` 或 `super`。
fn exprMentionsThisOrSuper(expr: *const common.HirExpr) bool {
    return queryExpr(expr, .{ .kind = .mentions_this_or_super });
}

/// 判定语句块是否引用了 `this` 或 `super`。
fn blockMentionsThisOrSuper(block: *const common.BlockExpr) bool {
    return queryBlock(block, .{ .kind = .mentions_this_or_super });
}

/// 判定表达式是否引用了指定标识符或 `this.<name>`。
fn exprMentionsIdent(expr: *const common.HirExpr, name: []const u8) bool {
    if (name.len == 0) return false;
    return queryExpr(expr, .{ .kind = .mentions_ident, .ident = name });
}

/// 判定语句块中存在嵌套函数/lambda 体引用指定标识符。
fn blockClosureMentionsIdent(block: *const common.BlockExpr, name: []const u8) bool {
    const q = ExprQuery{ .kind = .mentions_ident, .ident = name };
    for (block.stmts) |*stmt| switch (stmt.*) {
        .binding => |b| if (b.init) |ie| if (exprClosureMentionsIdent(ie, name)) return true,
        .expr => |es| if (exprClosureMentionsIdent(es.value, name)) return true,
        .item => |it| switch (it) {
            .func => |f| {
                for (f.params) |param_node| {
                    const p = package_mod.unwrapHirParam(param_node) orelse continue;
                    if (p.default_value) |dv| if (queryExpr(dv, q)) return true;
                }
                var shadowed = false;
                for (f.params) |param_node| {
                    const p = package_mod.unwrapHirParam(param_node) orelse continue;
                    const pn = p.name orelse continue;
                    if (std.mem.eql(u8, pn.text, name)) {
                        shadowed = true;
                        break;
                    }
                }
                if (!shadowed) if (f.body) |body| if (queryBlock(body, q)) return true;
            },
            .binding => |b| if (b.init) |ie| if (exprClosureMentionsIdent(ie, name)) return true,
            else => {},
        },
    };
    if (block.tail) |tail| if (exprClosureMentionsIdent(tail, name)) return true;
    return false;
}

/// 判定表达式中嵌套函数或 lambda 体引用了指定成员名（顶层直接引用不计入）。
fn exprClosureMentionsIdent(expr: *const common.HirExpr, name: []const u8) bool {
    if (name.len == 0) return false;
    const q = ExprQuery{ .kind = .mentions_ident, .ident = name };
    return switch (expr.*) {
        .lambda => |l| blk: {
            for (l.params) |param_node| {
                const p = package_mod.unwrapHirParam(param_node) orelse continue;
                if (p.default_value) |dv| if (queryExpr(dv, q)) break :blk true;
            }
            for (l.params) |param_node| {
                const p = package_mod.unwrapHirParam(param_node) orelse continue;
                const pn = p.name orelse continue;
                if (std.mem.eql(u8, pn.text, name)) break :blk false;
            }
            break :blk queryBlock(l.body, q);
        },
        .block => |*b| blockClosureMentionsIdent(b, name),
        .if_expr => |ie| exprClosureMentionsIdent(ie.condition, name) or
            blockClosureMentionsIdent(ie.then_branch, name) or
            (if (ie.else_branch) |eb| exprClosureMentionsIdent(eb, name) else false),
        .call => |c| blk: {
            if (exprClosureMentionsIdent(c.callee, name)) break :blk true;
            for (c.args) |a| if (exprClosureMentionsIdent(a.value, name)) break :blk true;
            if (c.trailing_lambda) |tl| if (exprClosureMentionsIdent(tl, name)) break :blk true;
            break :blk false;
        },
        .binary => |b| exprClosureMentionsIdent(b.lhs, name) or exprClosureMentionsIdent(b.rhs, name),
        .unary => |u| exprClosureMentionsIdent(u.operand, name),
        .field => |f| exprClosureMentionsIdent(f.base, name),
        .index => |ix| blk: {
            if (exprClosureMentionsIdent(ix.base, name)) break :blk true;
            for (ix.indices) |*e| if (exprClosureMentionsIdent(e, name)) break :blk true;
            break :blk false;
        },
        .tuple_lit => |t| blk: {
            for (t.elements) |*el| if (exprClosureMentionsIdent(el, name)) break :blk true;
            break :blk false;
        },
        .array_lit => |al| blk: {
            for (al.elements) |el| if (exprClosureMentionsIdent(el.value, name)) break :blk true;
            break :blk false;
        },
        .assign => |a| exprClosureMentionsIdent(a.lhs, name) or exprClosureMentionsIdent(a.rhs, name),
        .return_expr => |r| if (r.value) |v| exprClosureMentionsIdent(v, name) else false,
        else => false,
    };
}

/// 判定表达式是否引用了未被 lambda 形参遮蔽的指定实例成员名。
///
/// `super({=> a + 7})` 中 `a` 是构造器形参，被 lambda 形参遮蔽，不得按实例成员报错。
fn exprMentionsFieldUnshadowed(expr: *const common.HirExpr, name: []const u8, outer_shadow: []const []const u8) bool {
    if (name.len == 0) return false;
    for (outer_shadow) |shadow| {
        if (std.mem.eql(u8, shadow, name)) return false;
    }
    switch (expr.*) {
        .lambda => |lam| {
            for (lam.params) |param_node| {
                const p = package_mod.unwrapHirParam(param_node) orelse continue;
                const pname = p.name orelse continue;
                if (std.mem.eql(u8, pname.text, name)) return false;
            }
            return exprMentionsIdent(expr, name);
        },
        else => return exprMentionsIdent(expr, name),
    }
}

/// 判定语句块是否引用了指定标识符。
fn blockMentionsIdent(block: *const common.BlockExpr, name: []const u8) bool {
    return queryBlock(block, .{ .kind = .mentions_ident, .ident = name });
}

/// 判定表达式是否直接调用了以 `owner_name` 为名的构造器。
fn exprCallsNamedConstructor(expr: *const common.HirExpr, owner_name: []const u8) bool {
    if (owner_name.len == 0) return false;
    return queryExpr(expr, .{ .kind = .calls_named_constructor, .ident = owner_name });
}

/// 判定语句块中是否直接调用了以 `owner_name` 为名的构造器。
fn blockCallsNamedConstructor(block: *const common.BlockExpr, owner_name: []const u8) bool {
    return queryBlock(block, .{ .kind = .calls_named_constructor, .ident = owner_name });
}

/// 判定语句中是否直接调用了以 `owner_name` 为名的构造器。
fn stmtCallsNamedConstructor(stmt: *const common.HirStmt, owner_name: []const u8) bool {
    switch (stmt.*) {
        .binding => |b| return if (b.init) |ie| exprCallsNamedConstructor(ie, owner_name) else false,
        .expr => |es| return exprCallsNamedConstructor(es.value, owner_name),
        .item => return false,
    }
}

/// 检查语句在成员字段尚未全部初始化时是否读取了 `this` 或实例成员，并在赋值后更新初始化状态。
fn checkStmtMemberUsageBeforeInit(
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    stmt: *const common.HirStmt,
    fields: []const TrackedField,
    initialized: []bool,
    member_names: []const []const u8,
    shadow_names: []const []const u8,
    super_ready: bool,
) PlatformError!void {
    switch (stmt.*) {
        .binding => |b| {
            if (b.init) |ie| {
                if (exprUsesMemberBeforeInit(ie, fields, initialized, member_names, shadow_names, super_ready)) {
                    try diag_emitter.emit(diags, arena, file, ie.range(), .typeck, .sema_illegal_usage_of_member);
                }
            }
        },
        .expr => |es| {
            if (es.value.* == .assign) {
                const a = es.value.assign;
                if (exprUsesMemberBeforeInit(a.rhs, fields, initialized, member_names, shadow_names, super_ready)) {
                    try diag_emitter.emit(diags, arena, file, a.rhs.range(), .typeck, .sema_illegal_usage_of_member);
                }
                if (a.op == .assign) {
                    for (fields, 0..) |f, i| {
                        if (!initialized[i] and lhsMatchesField(a.lhs, f.name)) initialized[i] = true;
                    }
                }
            } else if (exprUsesMemberBeforeInit(es.value, fields, initialized, member_names, shadow_names, super_ready)) {
                try diag_emitter.emit(diags, arena, file, es.value.range(), .typeck, .sema_illegal_usage_of_member);
            }
        },
        .item => |it| switch (it) {
            .func => |f| {
                for (f.params) |param_node| {
                    const p = package_mod.unwrapHirParam(param_node) orelse continue;
                    if (p.default_value) |dv| {
                        if (exprUsesMemberBeforeInit(dv, fields, initialized, member_names, shadow_names, super_ready)) {
                            try diag_emitter.emit(diags, arena, file, dv.range(), .typeck, .sema_illegal_usage_of_member);
                        }
                    }
                }
                if (f.body) |body| {
                    if (blockUsesMemberBeforeInit(body, fields, initialized, member_names, shadow_names, super_ready)) {
                        try diag_emitter.emit(diags, arena, file, f.range, .typeck, .sema_illegal_usage_of_member);
                    }
                }
            },
            .binding => |b| if (b.init) |ie| {
                if (exprUsesMemberBeforeInit(ie, fields, initialized, member_names, shadow_names, super_ready)) {
                    try diag_emitter.emit(diags, arena, file, ie.range(), .typeck, .sema_illegal_usage_of_member);
                }
            },
            else => {},
        },
    }
}

/// 复制初始化状态位图供分支路径分析使用；返回切片由 `db.gpa` 分配，调用者负责释放。
fn cloneInitState(db: *Database, state: []const bool) ![]bool {
    const copy = try db.gpa.alloc(bool, state.len);
    @memcpy(copy, state);
    return copy;
}

/// 检查语句中 `return` 路径上的字段初始化完整性；返回是否发出了未初始化诊断。
fn scanStmtReturns(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    stmt: *const common.HirStmt,
    fields: []const TrackedField,
    state: []bool,
) PlatformError!bool {
    switch (stmt.*) {
        .binding => |b| return if (b.init) |ie| scanExprReturns(db, diags, arena, file, ie, fields, state) else false,
        .expr => |es| return scanExprReturns(db, diags, arena, file, es.value, fields, state),
        .item => return false,
    }
}

/// 检查语句块中 `return` 路径上的字段初始化完整性。
fn scanBlockReturns(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    block: *const common.BlockExpr,
    fields: []const TrackedField,
    state: []bool,
) PlatformError!bool {
    var hit = false;
    for (block.stmts) |*stmt| {
        if (try scanStmtReturns(db, diags, arena, file, stmt, fields, state)) hit = true;
    }
    if (block.tail) |tail| {
        if (try scanExprReturns(db, diags, arena, file, tail, fields, state)) hit = true;
    }
    return hit;
}

/// 检查表达式中 `return` 路径上的字段初始化完整性（不进入嵌套 lambda 的返回）。
fn scanExprReturns(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    expr: *const common.HirExpr,
    fields: []const TrackedField,
    state: []bool,
) PlatformError!bool {
    switch (expr.*) {
        .return_expr => |r| {
            var hit = false;
            if (r.value) |v| hit = try scanExprReturns(db, diags, arena, file, v, fields, state);
            if (anyFieldUninitialized(state)) {
                try diag_emitter.emit(diags, arena, file, expr.range(), .typeck, .sema_class_uninitialized_field);
                hit = true;
            }
            return hit;
        },
        .jump, .quote, .lambda => return false,
        .block => |*b| return scanBlockReturns(db, diags, arena, file, b, fields, state),
        .if_expr => |ie| {
            var hit = try scanExprReturns(db, diags, arena, file, ie.condition, fields, state);
            const then_state = try cloneInitState(db, state);
            defer db.gpa.free(then_state);
            if (try scanBlockReturns(db, diags, arena, file, ie.then_branch, fields, then_state)) hit = true;
            if (ie.else_branch) |eb| {
                const else_state = try cloneInitState(db, state);
                defer db.gpa.free(else_state);
                if (try scanExprReturns(db, diags, arena, file, eb, fields, else_state)) hit = true;
            }
            return hit;
        },
        .match_expr => |me| {
            var hit = false;
            if (me.selector) |sel| {
                if (try scanExprReturns(db, diags, arena, file, sel, fields, state)) hit = true;
            }
            for (me.cases) |mc| {
                const case_state = try cloneInitState(db, state);
                defer db.gpa.free(case_state);
                switch (mc) {
                    .pattern => |pc| {
                        if (pc.guard) |g| {
                            if (try scanExprReturns(db, diags, arena, file, g, fields, case_state)) hit = true;
                        }
                        if (try scanBlockReturns(db, diags, arena, file, pc.body, fields, case_state)) hit = true;
                    },
                    .expr => |ec| {
                        if (ec.value.* != .wildcard) {
                            if (try scanExprReturns(db, diags, arena, file, ec.value, fields, case_state)) hit = true;
                        }
                        if (try scanBlockReturns(db, diags, arena, file, ec.body, fields, case_state)) hit = true;
                    },
                }
            }
            return hit;
        },
        .while_expr => |we| {
            var hit = try scanExprReturns(db, diags, arena, file, we.condition, fields, state);
            const body_state = try cloneInitState(db, state);
            defer db.gpa.free(body_state);
            if (try scanBlockReturns(db, diags, arena, file, we.body, fields, body_state)) hit = true;
            return hit;
        },
        .do_while_expr => |dw| {
            const body_state = try cloneInitState(db, state);
            defer db.gpa.free(body_state);
            var hit = try scanBlockReturns(db, diags, arena, file, dw.body, fields, body_state);
            if (try scanExprReturns(db, diags, arena, file, dw.condition, fields, body_state)) hit = true;
            return hit;
        },
        .for_in_expr => |fi| {
            var hit = try scanExprReturns(db, diags, arena, file, fi.iterable, fields, state);
            const body_state = try cloneInitState(db, state);
            defer db.gpa.free(body_state);
            if (fi.guard) |g| {
                if (try scanExprReturns(db, diags, arena, file, g, fields, body_state)) hit = true;
            }
            if (try scanBlockReturns(db, diags, arena, file, fi.body, fields, body_state)) hit = true;
            return hit;
        },
        .try_expr => |te| {
            var hit = false;
            for (te.resources) |res| {
                if (res.init) |ie| {
                    if (try scanExprReturns(db, diags, arena, file, ie, fields, state)) hit = true;
                }
            }
            const body_state = try cloneInitState(db, state);
            defer db.gpa.free(body_state);
            if (try scanBlockReturns(db, diags, arena, file, te.body, fields, body_state)) hit = true;
            for (te.clauses) |cl| {
                const clause_state = try cloneInitState(db, state);
                defer db.gpa.free(clause_state);
                switch (cl) {
                    .catch_ => |cc| {
                        if (try scanBlockReturns(db, diags, arena, file, cc.body, fields, clause_state)) hit = true;
                    },
                    .handle => |hc| {
                        if (try scanBlockReturns(db, diags, arena, file, hc.body, fields, clause_state)) hit = true;
                    },
                }
            }
            if (te.finally) |fin| {
                const fin_state = try cloneInitState(db, state);
                defer db.gpa.free(fin_state);
                if (try scanBlockReturns(db, diags, arena, file, fin, fields, fin_state)) hit = true;
            }
            return hit;
        },
        .assign => |a| {
            const hit = try scanExprReturns(db, diags, arena, file, a.rhs, fields, state);
            if (a.op == .assign) {
                for (fields, 0..) |f, i| {
                    if (lhsMatchesField(a.lhs, f.name)) state[i] = true;
                }
            }
            return hit;
        },
        .str_interp => |si| {
            for (si.parts) |part| switch (part) {
                .text => {},
                .interpolation => |it| if (try scanBlockReturns(db, diags, arena, file, it.body, fields, state)) return true,
            };
            return false;
        },
        .field => |f| return scanExprReturns(db, diags, arena, file, f.base, fields, state),
        .optional => |o| return scanExprReturns(db, diags, arena, file, o.operand, fields, state),
        .call => |c| {
            if (try scanExprReturns(db, diags, arena, file, c.callee, fields, state)) return true;
            for (c.args) |arg| if (try scanExprReturns(db, diags, arena, file, arg.value, fields, state)) return true;
            if (c.trailing_lambda) |tl| if (try scanExprReturns(db, diags, arena, file, tl, fields, state)) return true;
            return false;
        },
        .index => |ix| {
            if (try scanExprReturns(db, diags, arena, file, ix.base, fields, state)) return true;
            for (ix.indices) |*e| if (try scanExprReturns(db, diags, arena, file, e, fields, state)) return true;
            return false;
        },
        .inc_dec => |id| return scanExprReturns(db, diags, arena, file, id.operand, fields, state),
        .unary => |u| return scanExprReturns(db, diags, arena, file, u.operand, fields, state),
        .binary => |b| {
            if (try scanExprReturns(db, diags, arena, file, b.lhs, fields, state)) return true;
            return scanExprReturns(db, diags, arena, file, b.rhs, fields, state);
        },
        .range_expr => |r| {
            if (r.start) |s| if (try scanExprReturns(db, diags, arena, file, s, fields, state)) return true;
            if (r.end) |e| if (try scanExprReturns(db, diags, arena, file, e, fields, state)) return true;
            if (r.step) |st| if (try scanExprReturns(db, diags, arena, file, st, fields, state)) return true;
            return false;
        },
        .is_expr => |ie| return scanExprReturns(db, diags, arena, file, ie.operand, fields, state),
        .as_expr => |ae| return scanExprReturns(db, diags, arena, file, ae.operand, fields, state),
        .type_conv => |tc| return scanExprReturns(db, diags, arena, file, tc.value, fields, state),
        .varray => |va| {
            for (va.args) |arg| if (try scanExprReturns(db, diags, arena, file, arg.value, fields, state)) return true;
            if (va.trailing_lambda) |tl| if (try scanExprReturns(db, diags, arena, file, tl, fields, state)) return true;
            return false;
        },
        .tuple_lit => |t| {
            for (t.elements) |*el| if (try scanExprReturns(db, diags, arena, file, el, fields, state)) return true;
            return false;
        },
        .array_lit => |al| {
            for (al.elements) |*el| if (try scanExprReturns(db, diags, arena, file, el.value, fields, state)) return true;
            return false;
        },
        .let_destructor => |ld| return scanExprReturns(db, diags, arena, file, ld.value, fields, state),
        .throw_expr => |th| return scanExprReturns(db, diags, arena, file, th.value, fields, state),
        .spawn => |sp| {
            if (sp.context) |c| if (try scanExprReturns(db, diags, arena, file, c, fields, state)) return true;
            return scanExprReturns(db, diags, arena, file, sp.task, fields, state);
        },
        .synchronized => |sy| {
            if (try scanExprReturns(db, diags, arena, file, sy.mutex, fields, state)) return true;
            return scanBlockReturns(db, diags, arena, file, sy.body, fields, state);
        },
        .unsafe => |us| return scanBlockReturns(db, diags, arena, file, us.body, fields, state),
        .macro_call => |mc| return if (mc.inner) |inner| scanExprReturns(db, diags, arena, file, inner, fields, state) else false,
        .if_available => |ia| {
            for (ia.args) |arg| if (try scanExprReturns(db, diags, arena, file, arg.value, fields, state)) return true;
            return false;
        },
        .perform => |pf| return scanExprReturns(db, diags, arena, file, pf.value, fields, state),
        .resume_expr => |re| {
            if (re.value) |v| if (try scanExprReturns(db, diags, arena, file, v, fields, state)) return true;
            if (re.modifier_value) |v| if (try scanExprReturns(db, diags, arena, file, v, fields, state)) return true;
            return false;
        },
        .int_lit, .float_lit, .rune_lit, .string_lit, .bool_lit, .unit_lit, .wildcard, .path => return false,
    }
}

/// 判定直接父类是否存在且没有可用的无参构造器。
fn superClassLacksNoArgCtor(db: *Database, owner_def: DefId) PlatformError!bool {
    const owner_entry = try db.getDef(owner_def);
    if (owner_entry.kind != .class_) return false;
    const nh = try db.nominalHeaderOf(owner_def);
    if (nh.supertypes.len == 0) return false;
    const super_ty = nh.supertypes[0];
    if (db.types.get(super_ty) != .nominal) return false;
    const super_def = db.types.get(super_ty).nominal.def;
    const super_entry = try db.getDef(super_def);
    if (super_entry.kind != .class_) return false;

    var has_any_ctor = false;
    var has_no_arg_ctor = false;
    for (super_entry.members) |m_def| {
        const me = try db.getDef(m_def);
        if (me.declared_vis == .private) {
            if ((me.kind == .constructor and !me.flags.is_static) or me.kind == .primary_ctor) has_any_ctor = true;
            continue;
        }
        if ((me.kind == .constructor and !me.flags.is_static) or me.kind == .primary_ctor) {
            has_any_ctor = true;
            const sig = try db.callableHeaderSig(.{ .def = m_def });
            var required_params: usize = 0;
            for (sig.params) |p| {
                if (!p.has_default) required_params += 1;
            }
            if (required_params == 0) {
                has_no_arg_ctor = true;
                break;
            }
        }
    }
    return has_any_ctor and !has_no_arg_ctor;
}

/// 构造器委托调用分类。
const DelegateKind = enum(u8) { none, this_, super_ };

/// 判定语句是否为构造器委托调用 `this(...)` 或 `super(...)`。
fn stmtDelegateCtorCall(stmt: *const common.HirStmt) DelegateKind {
    if (stmt.* != .expr) return .none;
    return exprDelegateCtorCall(stmt.expr.value);
}

/// 判定表达式是否为构造器委托调用 `this(...)` 或 `super(...)`。
fn exprDelegateCtorCall(e: *const common.HirExpr) DelegateKind {
    if (e.* != .call) return .none;
    if (e.call.callee.* != .path) return .none;
    const segs = e.call.callee.path.segments;
    if (segs.len != 1 or segs[0].name.is_raw) return .none;
    if (std.mem.eql(u8, segs[0].name.text, "this")) return .this_;
    if (std.mem.eql(u8, segs[0].name.text, "super")) return .super_;
    return .none;
}

/// 判定语句块是否对指定字段名（`x = ...` 或 `this.x = ...`）执行了赋值。
fn blockAssignsField(block: *const common.BlockExpr, field_name: []const u8) bool {
    var assigned = false;
    for (block.stmts) |*stmt| {
        if (stmtAssignsField(stmt, field_name)) assigned = true;
        if (stmtTerminatesFlow(stmt)) return assigned;
    }
    if (block.tail) |te| {
        if (exprAssignsField(te, field_name)) return true;
    }
    return assigned;
}

/// 判定语句块是否在正常出口前以抛出异常或跳转终止（`return` 仍需满足成员初始化要求）。
fn blockTerminatesByThrow(block: *const common.BlockExpr) bool {
    for (block.stmts) |*stmt| {
        if (stmt.* == .expr) {
            if (stmt.expr.value.* == .throw_expr or stmt.expr.value.* == .jump) return true;
        }
    }
    if (block.tail) |te| return te.* == .throw_expr or te.* == .jump;
    return false;
}

/// 判定语句是否会终止当前控制流（`return`、`throw` 或跳转表达式）。
fn stmtTerminatesFlow(stmt: *const common.HirStmt) bool {
    return switch (stmt.*) {
        .expr => |e| exprTerminatesFlow(e.value),
        .binding, .item => false,
    };
}

/// 判定表达式是否必然终止当前控制流。
fn exprTerminatesFlow(expr: *const common.HirExpr) bool {
    return switch (expr.*) {
        .return_expr, .throw_expr, .jump => true,
        else => false,
    };
}

/// 判定单条语句是否对指定字段执行了赋值。
fn stmtAssignsField(stmt: *const common.HirStmt, field_name: []const u8) bool {
    return switch (stmt.*) {
        .expr => |e| exprAssignsField(e.value, field_name),
        .binding, .item => false,
    };
}

/// 判定表达式是否为对指定字段的直接赋值或在所有分支均赋值的控制流表达式。
fn exprAssignsField(expr: *const common.HirExpr, field_name: []const u8) bool {
    return switch (expr.*) {
        .assign => |a| lhsMatchesField(a.lhs, field_name),
        .block => |*b| blockAssignsField(b, field_name),
        .match_expr => |me| blk: {
            if (me.cases.len == 0) break :blk false;
            var all = true;
            for (me.cases) |mc| {
                const body = switch (mc) {
                    .pattern => |pc| pc.body,
                    .expr => |ec| ec.body,
                };
                if (!blockAssignsField(body, field_name)) {
                    all = false;
                    break;
                }
            }
            break :blk all;
        },
        .if_expr => |ie| blk: {
            const eb = ie.else_branch orelse break :blk false;
            break :blk blockAssignsField(ie.then_branch, field_name) and exprAssignsField(eb, field_name);
        },
        .do_while_expr => |dw| blockAssignsField(dw.body, field_name),
        else => false,
    };
}

/// 判定赋值左值是否为当前类型的 `field_name` 或 `this.field_name`（支持元组解构左值）。
fn lhsMatchesField(lhs: *const common.HirExpr, field_name: []const u8) bool {
    return switch (lhs.*) {
        .tuple_lit => |tp| blk: {
            for (tp.elements) |*el| if (lhsMatchesField(el, field_name)) break :blk true;
            break :blk false;
        },
        .path => |p| blk: {
            if (p.segments.len == 1) break :blk std.mem.eql(u8, p.segments[0].name.text, field_name);
            if (p.segments.len == 2 and !p.segments[0].name.is_raw and std.mem.eql(u8, p.segments[0].name.text, "this")) {
                break :blk std.mem.eql(u8, p.segments[1].name.text, field_name);
            }
            break :blk false;
        },
        .field => |f| blk: {
            if (!std.mem.eql(u8, f.name.text, field_name)) break :blk false;
            if (f.base.* == .path and f.base.path.segments.len == 1 and
                !f.base.path.segments[0].name.is_raw and
                std.mem.eql(u8, f.base.path.segments[0].name.text, "this"))
            {
                break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// 判定语句中是否将 `this` 单独作为值表达式使用（如 `let a = this`、`f(this)`、`return this`）。
fn stmtUsesThisAsValue(stmt: *const common.HirStmt) bool {
    return switch (stmt.*) {
        .binding => |b| if (b.init) |ie| exprUsesThisAsValue(ie) else false,
        .item => |it| switch (it) {
            .binding => |b| if (b.init) |ie| exprUsesThisAsValue(ie) else false,
            else => false,
        },
        .expr => |e| exprUsesThisAsValue(e.value),
    };
}

/// 判定表达式中是否包含单独作为值使用的 `this`。
fn exprUsesThisAsValue(expr: *const common.HirExpr) bool {
    return switch (expr.*) {
        .path => |p| p.segments.len == 1 and !p.segments[0].name.is_raw and std.mem.eql(u8, p.segments[0].name.text, "this"),
        .return_expr => |r| if (r.value) |v| exprUsesThisAsValue(v) else false,
        .assign => |a| exprUsesThisAsValue(a.rhs),
        .call => |c| blk: {
            for (c.args) |arg| {
                if (exprUsesThisAsValue(arg.value)) break :blk true;
            }
            break :blk false;
        },
        .tuple_lit => |t| blk: {
            for (t.elements) |*el| {
                if (exprUsesThisAsValue(el)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// 从简单绑定模式提取首个标识符名称。
fn patternFirstIdentName(pat: *const common.HirPattern) ?[]const u8 {
    return switch (pat.*) {
        .binding => |b| b.name.text,
        else => null,
    };
}

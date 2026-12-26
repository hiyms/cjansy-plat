// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉语义分析与按需查询数据库库入口。

const std = @import("std");
const common = @import("common");

pub const ids = @import("ids.zig");
pub const diag = struct {
    pub const Ids = @import("diag/Ids.zig");
    pub const Specs = @import("diag/Specs.zig");
    pub const Emitter = @import("diag/Emitter.zig");
    pub const Registry = @import("diag/Registry.zig");
    pub const Id = Ids.Id;
    pub const Spec = Specs.Spec;
    pub const Phase = Registry.Phase;
    pub const Requires = Registry.Requires;
};
pub const decl = struct {
    pub const Rules = @import("decl/Rules.zig");
    pub const Shape = @import("decl/Shape.zig");
    pub const Annotation = @import("decl/Annotation.zig");
    pub const Check = @import("decl/Check.zig");
};
pub const nominal = struct {
    pub const Attributes = @import("nominal/Attributes.zig");
    pub const Model = @import("nominal/Model.zig");
    pub const Override = @import("nominal/Override.zig");
    pub const Completeness = @import("nominal/Completeness.zig");
    pub const Generic = @import("nominal/Generic.zig");
};
pub const string_interner = @import("interner/StringInterner.zig");
pub const type_interner = @import("interner/TypeInterner.zig");
pub const file_state = @import("db/FileState.zig");
pub const compact_state = @import("db/CompactState.zig");
pub const package_state = @import("db/PackageState.zig");
pub const preload_index = @import("db/PreloadIndex.zig");
pub const lint_bridge = @import("lint_bridge.zig");
pub const database = @import("db/Database.zig");
pub const builtin_catalog = @import("builtin/Catalog.zig");
pub const builtin_annotations = @import("builtin/Annotations.zig");
pub const access = @import("resolve/access.zig");
pub const scope = @import("resolve/scope.zig");
pub const resolve_package = @import("resolve/package.zig");
pub const resolve_file = @import("resolve/file.zig");
pub const platform = @import("platform/When.zig");
pub const context = @import("typeck/Context.zig");
pub const flow = @import("typeck/Flow.zig");
pub const capture = @import("typeck/Capture.zig");
pub const const_value = @import("const/Value.zig");
pub const const_eval = @import("const/Eval.zig");
pub const const_rules = @import("const/Rules.zig");
pub const const_domain = @import("typeck/ConstDomain.zig");
pub const member_lookup = @import("typeck/MemberLookup.zig");
pub const operators = @import("typeck/Operators.zig");
pub const type_apply = @import("typeck/TypeApply.zig");
pub const literal = @import("typeck/literal.zig");
pub const subtype = @import("typeck/subtype.zig");
pub const join_meet = @import("typeck/join_meet.zig");
pub const solver = @import("typeck/solver.zig");
pub const lambda = @import("typeck/lambda.zig");
pub const builtin_expr = @import("typeck/builtin_expr.zig");
pub const builtin_type = @import("typeck/builtin_type.zig");
pub const overload = @import("typeck/overload.zig");
pub const checker = @import("typeck/checker.zig");
pub const syntax_node = @import("view/SyntaxNode.zig");
pub const symbol_view = @import("view/SymbolView.zig");
pub const scope_view = @import("view/ScopeView.zig");
pub const queries = @import("view/Queries.zig");

/// 预编译索引的格式、文件解析、多文件组合与声明视图子模块。
pub const preload = struct {
    pub const Format = @import("preload/Format.zig").Format;
    pub const Bundle = @import("preload/Bundle.zig").Bundle;
    pub const Chain = @import("preload/Chain.zig").Chain;
    pub const View = @import("preload/View.zig");
};

const cjo_pkg = @import("cjo");
const cjo_provider_mod = @import("cjo/Provider.zig");

/// `.cjo` 格式解码、包集合与 Provider 接入子模块。
pub const cjo = struct {
    pub const Format = cjo_pkg.Format;
    pub const File = cjo_pkg.File;
    pub const Set = cjo_pkg.Set;
    pub const DeclRef = cjo_pkg.DeclRef;
    pub const Provider = cjo_provider_mod.Provider;
};

// 顶层高频类型重导出
pub const InternedId = ids.InternedId;
pub const ModuleId = ids.ModuleId;
pub const PackageId = ids.PackageId;
pub const GlobalItemId = ids.GlobalItemId;
pub const GlobalHirKey = ids.GlobalHirKey;
pub const DefId = ids.DefId;
pub const LocalSymId = ids.LocalSymId;
pub const CallableRef = ids.CallableRef;
pub const ScopeId = ids.ScopeId;
pub const TypeId = ids.TypeId;
pub const TypeListId = ids.TypeListId;
pub const PrimKind = ids.PrimKind;
pub const TypeParamRef = ids.TypeParamRef;
pub const SymbolRef = ids.SymbolRef;
pub const Visibility = ids.Visibility;
pub const AccessDomain = ids.AccessDomain;
pub const AccessContext = ids.AccessContext;
pub const SymbolKind = ids.SymbolKind;
pub const ReferenceKind = ids.ReferenceKind;

pub const StringInterner = string_interner.StringInterner;
pub const PackageInterner = string_interner.PackageInterner;
pub const PackageInfo = string_interner.PackageInfo;
pub const ModuleInfo = string_interner.ModuleInfo;
pub const PackageRelation = string_interner.PackageRelation;

pub const PointerWidth = type_interner.PointerWidth;
pub const TargetOs = type_interner.TargetOs;
pub const TargetBackend = type_interner.TargetBackend;
pub const TargetEnv = type_interner.TargetEnv;
pub const TargetArch = type_interner.TargetArch;
pub const TargetConfig = type_interner.TargetConfig;
pub const TypeData = type_interner.TypeData;
pub const KnownDefs = type_interner.KnownDefs;
pub const TypeInterner = type_interner.TypeInterner;

pub const PlatformError = file_state.PlatformError;
pub const FileStorageState = file_state.FileStorageState;
pub const Residence = compact_state.Residence;
pub const FileDeclFingerprint = file_state.FileDeclFingerprint;
pub const FileQueryState = file_state.FileQueryState;
pub const DefOrigin = package_state.DefOrigin;
pub const DefFlags = package_state.DefFlags;
pub const BuiltinType = package_state.BuiltinType;
pub const CallingConvention = package_state.CallingConvention;
pub const OverflowStrategy = package_state.OverflowStrategy;
pub const DeprecatedInfo = package_state.DeprecatedInfo;
pub const AnnotationTarget = package_state.AnnotationTarget;
pub const AnnotationMeta = package_state.AnnotationMeta;
pub const annotation_targets_all = package_state.annotation_targets_all;
pub const DefEntry = package_state.DefEntry;
pub const GenericBoundSig = package_state.GenericBoundSig;
pub const NominalHeader = package_state.NominalHeader;
pub const TypeAliasHeader = package_state.TypeAliasHeader;
pub const CallableParamSig = package_state.CallableParamSig;
pub const CallableHeaderSig = package_state.CallableHeaderSig;
pub const ExportEntry = package_state.ExportEntry;
pub const ExtendEntry = package_state.ExtendEntry;
pub const PackageState = package_state.PackageState;
pub const PreloadSymbolMatch = preload_index.PreloadSymbolMatch;
pub const PackageIndexProvider = preload_index.PackageIndexProvider;

pub const InferState = database.InferState;
pub const InferredDep = database.InferredDep;
pub const OutputKind = database.OutputKind;
pub const ModuleSpec = database.ModuleSpec;
pub const DatabaseConfig = database.DatabaseConfig;
pub const SyscapConfig = database.SyscapConfig;
pub const Database = database.Database;
pub const LintBridge = lint_bridge.Bridge;

pub const ScopeKind = scope.ScopeKind;
pub const LocalSymbol = scope.LocalSymbol;
pub const DefSourceInfo = scope.DefSourceInfo;
pub const Scope = scope.Scope;
pub const ResolvedIdentOccurrence = scope.ResolvedIdentOccurrence;
pub const VisibleExtendIndex = scope.VisibleExtendIndex;
pub const FileResolveData = scope.FileResolveData;

pub const SynPos = checker.SynPos;
pub const OutgoingSymbolRef = checker.OutgoingSymbolRef;
pub const ItemTypeckData = checker.ItemTypeckData;
pub const SubtypeOptions = subtype.SubtypeOptions;
pub const JoinMeetResult = join_meet.JoinMeetResult;
pub const LocalSolver = solver.LocalSolver;

pub const SyntaxNode = syntax_node.SyntaxNode;
pub const TypeView = symbol_view.TypeView;
pub const ParamView = symbol_view.ParamView;
pub const FnSigView = symbol_view.FnSigView;
pub const SymbolView = symbol_view.SymbolView;
pub const ScopeView = scope_view.ScopeView;
pub const Location = queries.Location;
pub const ReferenceUse = queries.ReferenceUse;
pub const CompletionCandidate = queries.CompletionCandidate;

test {
    _ = ids;
    _ = @import("db/CompactTests.zig");
    _ = diag.Specs;
    _ = string_interner;
    _ = type_interner;
    _ = file_state;
    _ = builtin_catalog;
    _ = builtin_annotations;
    _ = scope;
    _ = platform;
    _ = literal;
}

test "Database 基础查询、类型文档注释与 TypeView 展示" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\/// 演示用用户结构体文档。
        \\public struct User {
        \\    public let id: Int64
        \\    public init(id: Int64) {
        \\        this.id = id
        \\    }
        \\}
        \\
        \\/// 用户标识类型别名文档。
        \\public type UserId = Int64
        \\
        \\public func makeUser(n: UserId) {
        \\    let u = User(n)
        \\    u
        \\}
    ;
    const f = try db.addWorkspaceFile("/demo/user.cj", src, .{});

    const pkg = try db.packageOfFile(f);
    const ps = try db.packageState(pkg);
    const s_user = try db.strings.intern("User");
    const user_def = ps.lookupTop(s_user)[0].def;
    const user_nh = try db.nominalHeaderOf(user_def);
    try std.testing.expect(user_nh.doc != null);
    try std.testing.expectEqualStrings("演示用用户结构体文档。", db.strings.get(user_nh.doc.?));

    const user_ty = try db.types.intern(.{ .nominal = .{ .def = user_def, .args = .empty } });
    const user_tv = try db.typeViewOf(f, user_ty, null);
    try std.testing.expectEqualStrings("User", user_tv.display);
    try std.testing.expectEqualStrings("演示用用户结构体文档。", user_tv.doc.?);

    const s_alias = try db.strings.intern("UserId");
    const alias_def = ps.lookupTop(s_alias)[0].def;
    const alias_tv = try db.typeViewOf(f, try db.typeAliasTargetOf(alias_def), alias_def);
    try std.testing.expectEqualStrings("Int64", alias_tv.display);
    try std.testing.expectEqualStrings("用户标识类型别名文档。", alias_tv.doc.?);

    // 基础类型文档注释验证
    const i64_doc = try db.typeDocOf(TypeInterner.int64_ty);
    try std.testing.expect(i64_doc != null);

    // 省略返回类型推导验证
    const s_make = try db.strings.intern("makeUser");
    const make_def = ps.lookupTop(s_make)[0].def;
    const ret_ty = try db.returnTypeOf(make_def);
    try std.testing.expectEqual(user_ty, ret_ty);

    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "Database 两级增量失效、DefId 世代校验与 gcTypes 回收" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const f1 = try db.addWorkspaceFile("/inc/a.cj",
        \\package demo.a
        \\public func value() {
        \\    1
        \\}
    , .{});
    const f2 = try db.addWorkspaceFile("/inc/b.cj",
        \\package demo.b
        \\import demo.a.*
        \\public func useValue() {
        \\    value()
        \\}
    , .{});

    const pkg_a = try db.packageOfFile(f1);
    const ps_a1 = try db.packageState(pkg_a);
    const gen_a1 = ps_a1.generation;
    const s_val = try db.strings.intern("value");
    const val_def_v1 = ps_a1.lookupTop(s_val)[0].def;
    try std.testing.expectEqual(TypeInterner.int64_ty, try db.returnTypeOf(val_def_v1));

    const pkg_b = try db.packageOfFile(f2);
    const ps_b1 = try db.packageState(pkg_b);
    const s_use = try db.strings.intern("useValue");
    const use_def_v1 = ps_b1.lookupTop(s_use)[0].def;
    try std.testing.expectEqual(TypeInterner.int64_ty, try db.returnTypeOf(use_def_v1));

    // 快速路径：仅修改函数体内部字面量，PackageState 世代与 DefId 保持不变
    const content1 = try db.fileContent(f1);
    const pos_one = std.mem.indexOf(u8, content1, "1").?;
    try db.updateFile(f1, &.{.{
        .range = .{ .start = @intCast(pos_one), .end = @intCast(pos_one + 1) },
        .new_text = "true",
    }});
    const ps_a2 = try db.packageState(pkg_a);
    try std.testing.expectEqual(gen_a1, ps_a2.generation);
    try std.testing.expectEqual(TypeInterner.bool_ty, try db.returnTypeOf(val_def_v1));
    // 跨文件省略返回类型函数 useValue 在快速路径下应同步推导出最新返回类型 Bool
    try std.testing.expectEqual(TypeInterner.bool_ty, try db.returnTypeOf(use_def_v1));

    // 结构变更路径：修改签名添加参数触发下游包传递失效与 DefId 世代号递增
    const content2 = try db.fileContent(f1);
    const pos_paren = std.mem.indexOf(u8, content2, "()").?;
    try db.updateFile(f1, &.{.{
        .range = .{ .start = @intCast(pos_paren), .end = @intCast(pos_paren + 2) },
        .new_text = "(x: Int64)",
    }});
    const ps_a3 = try db.packageState(pkg_a);
    const gen_a3 = ps_a3.generation;
    try std.testing.expect(gen_a3 > gen_a1);
    try std.testing.expectError(error.InvalidDefId, db.getDef(val_def_v1));

    // gcTypes 回收验证
    try db.gcTypes();
    const ps_a4 = try db.packageState(pkg_a);
    try std.testing.expect(ps_a4.generation > gen_a3);
}

test "Database 无标注递归函数三色环路截断与公开签名低可见性暴露检查" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\private class Secret {}
        \\public func leak(s: Secret): Unit {}
        \\public func rec(n: Int64) {
        \\    rec(n - 1)
        \\}
    ;
    const f = try db.addWorkspaceFile("/check/vis.cj", src, .{});
    const pkg = try db.packageOfFile(f);
    const ps = try db.packageState(pkg);

    // 无标注直接递归截断，返回 err_ty 且不发生无限递归
    const s_rec = try db.strings.intern("rec");
    const rec_def = ps.lookupTop(s_rec)[0].def;
    const rec_ret = try db.returnTypeOf(rec_def);
    try std.testing.expectEqual(TypeInterner.err_ty, rec_ret);

    // 公开函数参数暴露 private 类型触发诊断
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var found_exposure = false;
    for (diags) |d| {
        if (std.mem.indexOf(u8, d.message, "低可见性") != null) {
            found_exposure = true;
            break;
        }
    }
    try std.testing.expect(found_exposure);
}

test "多文件同包、主构造器、extend、VArray 实参与视图聚合查询" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const ops_src =
        \\package sample
        \\
        \\/**
        \\ * 读取固定两元素数组
        \\ */
        \\protected func readPair(data: Array<UInt8>): VArray<UInt64, $2> {
        \\    if (data.size > 0) {
        \\        [UInt64(data[0]), UInt64(data[0])]
        \\    } else {
        \\        [0, 0]
        \\    }
        \\}
        \\
        \\protected const MULTIPLIER: UInt64 = 6364136223846793005
        \\
        \\protected func mix(a: UInt64, b: UInt64): UInt64 {
        \\    (a ^ b) * MULTIPLIER
        \\}
    ;
    const state_src =
        \\package sample
        \\
        \\const ROT = 23u32
        \\
        \\public struct SeedState {
        \\    protected SeedState(protected let k0: UInt64, protected let k1: UInt64) {}
        \\}
        \\
        \\public class HasherBox {
        \\    protected HasherBox(var acc: UInt64, var keys: VArray<UInt64, $2>) {}
        \\
        \\    protected static func fromSeed(seed: SeedState) {
        \\        HasherBox(seed.k0, [seed.k0, seed.k1])
        \\    }
        \\
        \\    public func clone() {
        \\        HasherBox(this.acc, this.keys)
        \\    }
        \\}
        \\
        \\extend HasherBox {
        \\    public func write(v: UInt8) {
        \\        UInt64(v) |> this.write
        \\    }
        \\
        \\    public func write(v: UInt64) {
        \\        this.acc = mix(this.acc, v)
        \\    }
        \\
        \\    public func finish() {
        \\        let pair = readPair([1u8, 2u8])
        \\        let shift = ROT
        \\        let hi = (acc << shift) | (acc >> (64 - shift))
        \\        mix(hi, pair[0])
        \\    }
        \\}
        \\
        \\extend SeedState {
        \\    public static func makeDefault() {
        \\        let h = HasherBox.fromSeed(SeedState(1u64, 2u64))
        \\        let copy = h.clone()
        \\        copy.write(3u8)
        \\        let out = copy.finish()
        \\        SeedState(out, out)
        \\    }
        \\}
    ;

    const f_ops = try db.addWorkspaceFile("/sample/ops.cj", ops_src, .{});
    const f_state = try db.addWorkspaceFile("/sample/state.cj", state_src, .{});

    const pkg = try db.packageOfFile(f_ops);
    try std.testing.expectEqual(pkg, try db.packageOfFile(f_state));

    const ps = try db.packageState(pkg);
    const s_read_pair = try db.strings.intern("readPair");
    const rp_def = ps.lookupTop(s_read_pair)[0].def;
    const rp_entry = try db.getDef(rp_def);
    try std.testing.expectEqualStrings("读取固定两元素数组", db.strings.get(rp_entry.doc.?));

    const s_rot = try db.strings.intern("ROT");
    try std.testing.expectEqual(TypeInterner.uint32_ty, try db.varTypeOf(ps.lookupTop(s_rot)[0].def));

    const s_box = try db.strings.intern("HasherBox");
    const box_def = ps.lookupTop(s_box)[0].def;
    const box_entry = try db.getDef(box_def);
    const s_from_seed = try db.strings.intern("fromSeed");
    const s_clone = try db.strings.intern("clone");
    for (box_entry.members) |m| {
        const me = try db.getDef(m);
        if (me.name == s_from_seed or me.name == s_clone) {
            const tv = try db.typeViewOf(f_state, try db.returnTypeOf(m), null);
            try std.testing.expectEqualStrings("HasherBox", tv.display);
        }
    }

    const s_finish = try db.strings.intern("finish");
    const s_make_def = try db.strings.intern("makeDefault");
    const s_seed = try db.strings.intern("SeedState");
    const seed_def = ps.lookupTop(s_seed)[0].def;
    var checked_finish = false;
    var checked_make = false;
    for (ps.extends) |ext| {
        if (ext.target_kind != .nominal) continue;
        const ee = try db.getDef(ext.def);
        if (DefId.eql(ext.target_kind.nominal, box_def)) {
            for (ee.members) |m| {
                if ((try db.getDef(m)).name == s_finish) {
                    try std.testing.expectEqual(TypeInterner.uint64_ty, try db.returnTypeOf(m));
                    checked_finish = true;
                }
            }
        } else if (DefId.eql(ext.target_kind.nominal, seed_def)) {
            for (ee.members) |m| {
                if ((try db.getDef(m)).name == s_make_def) {
                    const tv = try db.typeViewOf(f_state, try db.returnTypeOf(m), null);
                    try std.testing.expectEqualStrings("SeedState", tv.display);
                    checked_make = true;
                }
            }
        }
    }
    try std.testing.expect(checked_finish);
    try std.testing.expect(checked_make);

    const d_ops = try db.allDiagnostics(gpa, f_ops);
    defer gpa.free(d_ops);
    try std.testing.expectEqual(@as(usize, 0), d_ops.len);

    const d_state = try db.allDiagnostics(gpa, f_state);
    defer gpa.free(d_state);
    try std.testing.expectEqual(@as(usize, 0), d_state.len);

    // 校验 symbolAt、references 与成员补全
    const rp_pos = std.mem.indexOf(u8, ops_src, "readPair").?;
    const sym_v = (try db.symbolAt(f_ops, @intCast(rp_pos + 1))).?;
    try std.testing.expectEqualStrings("readPair", sym_v.name);
    try std.testing.expectEqualStrings("读取固定两元素数组", sym_v.doc.?);

    const refs = try db.references(gpa, .{ .def = rp_def }, true);
    defer gpa.free(refs);
    try std.testing.expectEqual(@as(usize, 2), refs.len);

    const acc_pos = std.mem.indexOf(u8, state_src, "this.acc").?;
    const comps = try db.completionsAt(gpa, f_state, @intCast(acc_pos + 6));
    defer gpa.free(comps);
    try std.testing.expect(comps.len > 0);
}

test "嵌套子作用域隔离、前向类型别名、Unit 校验与负字面量边界" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const ok_src =
        \\public type AliasA = AliasB
        \\public type AliasB = Int64
        \\
        \\public func nestedScope(flag: Bool): AliasA {
        \\    let a = 1
        \\    if (flag) {
        \\        let b = 2
        \\        let _ = b
        \\    }
        \\    let c = a + 3
        \\    let min_i8: Int8 = -128i8
        \\    let zero_f: Float64 = 0.0e10
        \\    let _ = (min_i8, zero_f)
        \\    c
        \\}
    ;
    const f_ok = try db.addWorkspaceFile("/reg/ok.cj", ok_src, .{});
    const pkg = try db.packageOfFile(f_ok);
    const ps = try db.packageState(pkg);
    const s_alias_a = try db.strings.intern("AliasA");
    const alias_a_def = ps.lookupTop(s_alias_a)[0].def;
    try std.testing.expectEqual(TypeInterner.int64_ty, try db.typeAliasTargetOf(alias_a_def));

    const diags_ok = try db.allDiagnostics(gpa, f_ok);
    defer gpa.free(diags_ok);
    try std.testing.expectEqual(@as(usize, 0), diags_ok.len);

    // 验证 Unit 目标不再错误放行整数初始化表达式
    const bad_unit_src =
        \\public func badUnit(): Unit {
        \\    let u: Unit = 123
        \\    u
        \\}
    ;
    const f_bad = try db.addWorkspaceFile("/reg/bad_unit.cj", bad_unit_src, .{});
    const diags_bad = try db.allDiagnostics(gpa, f_bad);
    defer gpa.free(diags_bad);
    try std.testing.expect(diags_bad.len >= 1);
}

/// 测试辅助函数：检查单段仓颉源码至少产生 1 条包含 `expected_substr` 的错误诊断。
/// 返回 `needle` 在源码中首次出现的字节偏移（用于定位声明名称与调用点位置）。
fn offsetOf(src: []const u8, needle: []const u8) u32 {
    return @intCast(std.mem.indexOf(u8, src, needle).?);
}

/// 返回 `needle` 在 `src` 中自 `start` 起首次出现的字节偏移。
fn offsetOfFrom(src: []const u8, start: u32, needle: []const u8) u32 {
    return @intCast(std.mem.indexOfPos(u8, src, start, needle).?);
}

fn expectDiagContains(src: []const u8, expected_substr: []const u8) !void {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/diag_case.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, expected_substr) != null) {
            return;
        }
    }
    std.debug.print("\n期望包含诊断: \"{s}\"\n源码:\n{s}\n实际诊断 ({d} 条):\n", .{ expected_substr, src, diags.len });
    for (diags) |d| {
        std.debug.print("  - [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    return error.TestExpectedDiagnosticNotFound;
}

/// 测试辅助：按外部 feature 文本构造总表，列表非法或校验失败时终止测试。
fn expectFeatureSet(text: []const u8) !common.features.FeatureSet {
    return common.features.resolveListOrError(text) catch error.UnexpectedFeatureOutcome;
}

/// 测试辅助：在指定 feature 外部文本启用的总表下，检查单段仓颉源码至少产生 1 条包含
/// `expected_substr` 的错误诊断。
fn expectDiagContainsWithFeatures(src: []const u8, expected_substr: []const u8, features: []const u8) !void {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{ .features = try expectFeatureSet(features) });
    defer db.deinit();
    const f = try db.addWorkspaceFile("/diag_case.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, expected_substr) != null) {
            return;
        }
    }
    std.debug.print("\n期望包含诊断: \"{s}\" (features: {s})\n源码:\n{s}\n实际诊断 ({d} 条):\n", .{ expected_substr, features, src, diags.len });
    for (diags) |d| {
        std.debug.print("  - [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    return error.TestExpectedDiagnosticNotFound;
}

/// 判断诊断是否由 lint 规则发射；非 lint 诊断的 `source` 为 `lexer`、`parser`、`name_res` 或 `typeck`。
fn isLintDiagnostic(d: common.Diagnostic) bool {
    return switch (d.source) {
        .linter => true,
        else => false,
    };
}

/// 统计诊断切片中非 lint 来源的诊断条数。
fn countNonLintDiagnostics(diags: []const common.Diagnostic) usize {
    var count: usize = 0;
    for (diags) |d| {
        if (!isLintDiagnostic(d)) count += 1;
    }
    return count;
}

/// 测试辅助：在指定 feature 外部文本启用的总表下，断言单段仓颉源码不产生任何非 lint 来源的诊断。
fn expectNoDiagsWithFeatures(src: []const u8, features: []const u8) !void {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{ .features = try expectFeatureSet(features) });
    defer db.deinit();
    const f = try db.addWorkspaceFile("/diag_case.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    const non_lint_count = countNonLintDiagnostics(diags);
    if (non_lint_count > 0) {
        std.debug.print("\n意外诊断 (features: {s})\n源码:\n{s}\n", .{ features, src });
        for (diags) |d| {
            if (isLintDiagnostic(d)) continue;
            std.debug.print("  - [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), non_lint_count);
}

/// 测试辅助：断言单段仓颉源码在当前默认配置下不产生任何非 lint 来源的诊断。
fn expectNoDiags(src: []const u8) !void {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/no_diag_case.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    const non_lint_count = countNonLintDiagnostics(diags);
    if (non_lint_count > 0) {
        std.debug.print("\n意外诊断\n源码:\n{s}\n", .{src});
        for (diags) |d| {
            if (isLintDiagnostic(d)) continue;
            std.debug.print("  - [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), non_lint_count);
}

test "p2b 回归：mut 扩展规则、模式单引号字符串与局部函数遮蔽" {
    // struct 扩展允 mut 成员；class 扩展 mut 函数必须报错
    try expectNoDiags(
        \\struct S {}
        \\extend S { mut func f() {} }
    );
    try expectDiagContains(
        \\class C {}
        \\extend C { mut func f() {} }
    , "mut");
    // 单引号字符串字面量可作为 String/Rune 常量模式，不可匹配 Int64
    try expectNoDiags(
        \\func f() {
        \\    let s = 'a'
        \\    match (s) { case 'a' => () case _ => () }
        \\    let r: Rune = 'a'
        \\    match (r) { case 'a' => () case _ => () }
        \\}
    );
    try expectDiagContains(
        \\func f(n: Int64) {
        \\    match (n) { case 'a' => () }
        \\}
    , "常量模式类型");
    // 局部函数遮蔽同名顶层函数不再误报二义性
    try expectNoDiags(
        \\func foo(): Int64 { 1 }
        \\func bar(): Int64 {
        \\    func foo(): Int64 { 2 }
        \\    foo()
        \\}
    );
}

test "p2b 回归：super 成员调用、类型别名 RHS 约束与 this 动态绑定" {
    try expectNoDiags(
        \\open class P { public open func m(): Int64 { 1 } }
        \\class Q <: P { public override func m(): Int64 { super.m() } }
    );
    try expectDiagContains(
        \\open class P {}
        \\class Q <: P { func m() { let x = super } }
    , "super");
    // 别名声明的模板形参不触发 RHS 约束；具体非法实参仍在别名声明 RHS 报错
    try expectNoDiags(
        \\interface I {}
        \\class A<T> where T <: I {}
        \\type Y<T> = A<T>
    );
    try expectDiagContains(
        \\interface I {}
        \\class A<T> where T <: I {}
        \\class Bad {}
        \\type X = A<Bad>
    , "where 约束上界");
    // 父类方法返回 `This` 时按实际子类接收者动态绑定
    try expectNoDiags(
        \\open class P { func self(): This { this } }
        \\class Q <: P { func extra(): Int64 { 1 } }
        \\func g(q: Q): Int64 { q.self().extra() }
    );
}

test "诊断完整性：名称解析、显式类型、循环别名、继承与导入错误必产诊断" {
    try expectDiagContains(
        \\func f() { unknown_var }
    , "未定义的标识符");
    try expectDiagContains(
        \\func f() { unknown_fn(1, 2) }
    , "未定义的标识符");
    try expectDiagContains(
        \\func f() { let x: UnknownType = 1 }
    , "未找到指定的类型名称");
    try expectDiagContains(
        \\func f() { let a: Array<Int64, String> = [1] }
    , "泛型类型实参个数与声明不匹配");
    try expectDiagContains(
        \\struct Plain {}
        \\func f() { let a: Plain<String> = Plain() }
    , "非泛型类型不允许提供类型实参");
    try expectDiagContains(
        \\func f() { let x = this }
    , "this 只能在类型或 extend 声明内部使用");
    try expectDiagContains(
        \\func f() { let x = super }
    , "super 只能在存在父类的 class 声明内部使用");
    try expectDiagContains(
        \\func f(): This { 1 }
    , "This 类型只能出现在类型或 extend 声明内部");
    try expectDiagContains(
        \\type CycleA = CycleB
        \\type CycleB = CycleA
    , "循环类型别名");
    try expectDiagContains(
        \\open class Base {}
        \\struct BadS <: Base {}
    , "只能继承或实现接口");
    try expectDiagContains(
        \\open class CA <: CB {}
        \\open class CB <: CA {}
    , "循环继承");
    try expectDiagContains(
        \\import no.such.pkg.*
        \\func f() {}
    , "找不到要导入的包");
    try expectDiagContains(
        \\import no.such.pkg.MissingSym
        \\func f() {}
    , "找不到要导入的包或符号");
}

test "诊断完整性：调用重载、构造器、成员访问、可选链与约束错误必产诊断" {
    try expectDiagContains(
        \\func add(a: Int64, b: Int64): Int64 { a + b }
        \\func testCall() { add(1) }
    , "未找到匹配实参列表的函数重载");
    try expectDiagContains(
        \\func add(a: Int64, b: Int64): Int64 { a + b }
        \\func testCall() { add("a", "b") }
    , "未找到匹配实参列表的函数重载");
    try expectDiagContains(
        \\func add(a: Int64, b: Int64): Int64 { a + b }
        \\func testCall() { let s: String = add(1, 2) }
    , "函数调用返回类型与期望类型不兼容");
    try expectDiagContains(
        \\interface Tag {}
        \\func needTag<T>(x: T): T where T <: Tag { x }
        \\func testCall() { needTag<Int64>(1) }
    , "where 约束上界");
    try expectDiagContains(
        \\func testCall() { let n = 1; n(2) }
    , "目标表达式不是可调用类型");
    try expectDiagContains(
        \\func testCall(f: (Int64) -> Int64) { f(1, 2) }
    , "实参个数与形参个数不匹配");
    try expectDiagContains(
        \\func testCall(f: (Int64) -> Int64) { let s: String = f(1) }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\struct Point {
        \\    public init(x: Int64) {}
        \\}
        \\func testCtor() { let p = Point("bad") }
    , "未找到匹配实参列表的构造器");
    try expectDiagContains(
        \\struct Empty {}
        \\func testCtor() { let e = Empty(1) }
    , "默认无参构造器不接受任何实参");
    try expectDiagContains(
        \\abstract class Abs {}
        \\func testCtor() { let a = Abs() }
    , "不能直接实例化抽象类");
    try expectDiagContains(
        \\struct Box { public let v: Int64 = 1 }
        \\func testMember(b: Box) { let x = b.missing }
    , "该类型不存在指定成员");
    try expectDiagContains(
        \\struct Box { private let secret: Int64 = 1 }
        \\func testMember(b: Box) { let x = b.secret }
    , "目标成员在当前作用域不可访问");
    try expectDiagContains(
        \\func testOpt() { let n = 1; let x = n?.size }
    , "可选链运算符 ? 的操作数必须为 Option<T> 类型");
    try expectDiagContains(
        \\struct Box { public let v: Int64 = 1 }
        \\func testOpt(b: ?Box) { let x = b.v }
    , "该类型不存在指定成员");
}

test "诊断完整性：运算符、复合赋值、左值可变性、下标索引与类型转换错误必产诊断" {
    try expectDiagContains(
        \\func testOp() { let x = 1.0 & 2.0 }
    , "未找到匹配的二元运算符实现");
    try expectDiagContains(
        \\func testOp(a: Int32, b: Int64) { let c = a < b }
    , "未找到匹配的二元运算符实现");
    try expectDiagContains(
        \\func testOp() { let c = true < false }
    , "未找到匹配的二元运算符实现");
    try expectDiagContains(
        \\func testComp() { let x = 1 ~> 2 }
    , "函数组合运算符 ~> 两侧必须为函数类型");
    try expectDiagContains(
        \\func testComp(f: (Int64) -> String, g: (Int64) -> Bool) { let h = f ~> g }
    , "左侧返回类型与右侧形参类型不兼容");
    try expectDiagContains(
        \\func testAssign() { var b = true; b += false }
    , "该类型不支持对应的复合赋值运算符");
    try expectDiagContains(
        \\func testAssign() { let x = 1; x = 2 }
    , "不能对不可变局部变量或形参赋值");
    try expectDiagContains(
        \\func testAssign(a: Int64) { a = 2 }
    , "不能对不可变局部变量或形参赋值");
    try expectDiagContains(
        \\func testAssign() { let x = 1; x++ }
    , "不能对不可变局部变量或形参赋值");
    try expectDiagContains(
        \\func testIdx() { let t = (1, "a"); let x = t[2] }
    , "元组下标索引越界");
    try expectDiagContains(
        \\func testIdx(i: Int64) { let t = (1, "a"); let x = t[i] }
    , "元组下标索引必须为非负整数字面量");
    try expectDiagContains(
        \\func testIdx(arr: Array<Int64>) { let x = arr["bad"] }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testIdx() { let n = 42; let x = n[0] }
    , "该类型未定义下标索引运算符 []");
    try expectDiagContains(
        \\func testConv() { let x = Int64("abc") }
    , "不支持将该类型转换为目标基础类型");
}

test "诊断完整性：Lambda、语法糖、模式匹配与互递归推导错误必产诊断" {
    try expectDiagContains(
        \\func testLam() { let x: Int64 = { a: Int64 => a } }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testLam() { let f: (Int64) -> Int64 = { a, b => a } }
    , "Lambda 表达式形参个数与期望函数类型不匹配");
    try expectDiagContains(
        \\func testArr() { let x: Int64 = [1, 2] }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testCoal(o: ?Int64) { let s: String = o ?? 0 }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testRange() { let x: Int64 = 0..10 }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testRange() { let r = 0i32.."abc" }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testFor() { for (x in 123) {} }
    , "for-in 迭代源类型未实现 Iterable 接口");
    try expectDiagContains(
        \\func testIf(c: Bool) { let x: Int64 = if (c) { 1 } }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testSpawn() { let x: Int64 = spawn { 1 } }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func testCatch() {
        \\    try { () } catch (e: Int64) { () }
        \\}
    , "catch 子句捕获的类型必须为 Exception 或 Error 子类型");
    try expectDiagContains(
        \\func testPat() { let (a, b) = 123 }
    , "元组模式只能匹配元组类型");
    try expectDiagContains(
        \\func testPat() { let (a, b) = (1, 2, 3) }
    , "元组模式元素个数与目标元组类型不匹配");
    try expectDiagContains(
        \\func testPat(o: ?Int64) {
        \\    match (o) {
        \\        case Some(a, b) => a
        \\        case _ => 0
        \\    }
        \\}
    , "枚举模式参数个数与构造器定义不匹配");
    try expectDiagContains(
        \\func testPat(o: ?Int64) {
        \\    match (o) {
        \\        case Option.Missing => 0
        \\        case _ => 0
        \\    }
        \\}
    , "目标枚举类型中不存在该构造器");
    try expectDiagContains(
        \\func mutualA(n: Int64) { mutualB(n) }
        \\func mutualB(n: Int64) { mutualA(n) }
    , "无显式返回类型标注的递归函数无法推导返回类型");
    try expectDiagContains(
        \\let cycA = cycB
        \\let cycB = cycA
    , "循环初始化依赖");
}

test "诊断完整性：合法语法糖、可选链、元组索引、位置 Lambda 与类型转换不产生误报" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const ok_src =
        \\public struct Item {
        \\    public let id: Int64
        \\    public var count: Int64
        \\    public init(id: Int64, count: Int64) {
        \\        this.id = id
        \\        this.count = count
        \\    }
        \\}
        \\
        \\func apply(v: Int64, f: (Int64) -> Int64): Int64 {
        \\    f(v)
        \\}
        \\
        \\public func validFeatures(opt: ?Item, arr: Array<Int64>): Int64 {
        \\    var sum = 0
        \\    sum += 1
        \\    sum++
        \\    let tup = (10, "hi")
        \\    let first: Int64 = tup[0]
        \\    let slice = arr[0..2]
        \\    let maybe_id: ?Int64 = opt?.id
        \\    let id_val: Int64 = maybe_id ?? 0
        \\    let va = VArray<Int64, $2>(repeat: 0)
        \\    let ch: Rune = Rune(65)
        \\    let code: UInt32 = UInt32(ch)
        \\    let applied = apply(first, { x => x + 1 })
        \\    let _ = (slice, va, code)
        \\    sum + id_val + applied
        \\}
    ;
    const f = try db.addWorkspaceFile("/valid/features.cj", ok_src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    if (diags.len > 0) {
        for (diags) |d| {
            std.debug.print("意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "审查回归：合法高级语义（解构顶层绑定、this/super委托、多赋值、多级可选链、求幂、泛型运算符、枚举重载与别名）无误报" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const ok_src =
        \\public let (TOP_NUM, TOP_STR) = (42, "ok")
        \\
        \\abstract class AbsBase {
        \\    public var v: Int64
        \\    public init(v: Int64) {
        \\        this.v = v
        \\    }
        \\    public open func compute(x: Int64): Int64 { x }
        \\}
        \\
        \\public class Derived <: AbsBase {
        \\    public init(v: Int64) {
        \\        super(v)
        \\    }
        \\    public init() {
        \\        this(0)
        \\    }
        \\    public override func compute(x: Int64): Int64 { x + 1 }
        \\}
        \\
        \\public struct Box<T> {
        \\    public var val: T
        \\    public init(val: T) {
        \\        this.val = val
        \\    }
        \\    public operator func +(rhs: Box<T>): Int64 { 1 }
        \\    public mut func setVal(v: T): Unit {
        \\        this.val = v
        \\    }
        \\}
        \\
        \\public type IntBox = Box<Int64>
        \\
        \\public enum OverEnum {
        \\    | Tag
        \\    | Tag(Int64)
        \\}
        \\
        \\public class Node {
        \\    public var next: ?Node = None
        \\    public var value: Int64 = 0
        \\}
        \\
        \\public struct CallableObj {
        \\    public operator func ()(x: Int64): String { "ok" }
        \\}
        \\
        \\func takeAny(x: Any): Unit {}
        \\func takeFn(f: () -> Int64): Unit {}
        \\
        \\public func checkAllValid(d: Derived, opt_n: ?Node, oe: OverEnum, opt_i: ?Int64): Int64 {
        \\    let n_check: Int64 = TOP_NUM
        \\    let s_check: String = TOP_STR
        \\
        \\    var a = 1
        \\    var b = 2
        \\    (a, b) = (3, 4)
        \\    (a, _) = (5, 6)
        \\
        \\    let deep_val: ?Int64 = opt_n?.next?.value
        \\    opt_n?.value = 10
        \\
        \\    var p_i64: Int64 = 2 ** 3u64
        \\    p_i64 **= 2u64
        \\    let p_f64: Float64 = 2.0 ** 3 + 2.0 ** 3.0
        \\
        \\    let sum_box: Int64 = IntBox(1) + Box<Int64>(2)
        \\    let b_conv: UInt8 = Byte(65)
        \\
        \\    let va1 = VArray<Int64, $0x4>(repeat: 0)
        \\    let va2 = VArray<Int64, $1_0>(repeat: 1)
        \\    let va_sz: Int64 = va1.size + va2.size
        \\
        \\    let eq_tup: Bool = (1, "a") == (1, "a")
        \\    let eq_opt: Bool = opt_i == None
        \\    let eq_rng: Bool = (0..10) == (0..10)
        \\
        \\    let fn_ref: (Int64) -> Int64 = d.compute
        \\    let callable = CallableObj()
        \\    let composed: (Int64) -> String = fn_ref ~> callable
        \\    takeFn { 1 }
        \\
        \\    let matched: Int64 = match (oe) {
        \\        case Tag => 0
        \\        case Tag(x) => x
        \\    }
        \\
        \\    let _ = (s_check, deep_val, p_f64, b_conv, eq_tup, eq_opt, eq_rng, composed)
        \\    n_check + a + b + p_i64 + sum_box + va_sz + matched
        \\}
    ;
    const f = try db.addWorkspaceFile("/valid/review_ok.cj", ok_src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    if (diags.len > 0) {
        for (diags) |d| {
            std.debug.print("审查回归意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "审查回归：规范违例必产诊断且环路诊断不误伤非递归入口" {
    try expectDiagContains(
        \\func badExp(a: Int32, b: Int32) { let c = a ** b }
    , "未找到匹配的二元运算符实现");
    try expectDiagContains(
        \\func badMulti() { var a = 1; var b = 2; (a, b) = 123 }
    , "多赋值右侧表达式必须为元组类型");
    try expectDiagContains(
        \\func badMulti() { var a = 1; var b = 2; (a, b) = (1, 2, 3) }
    , "多赋值左侧与右侧元组元素个数不匹配");
    try expectDiagContains(
        \\func badMulti() { let a = 1; var b = 2; (a, b) = (3, 4) }
    , "不能对不可变局部变量或形参赋值");
    try expectDiagContains(
        \\struct ValS { public var x: Int64 = 0 }
        \\func badOptAssign(s: ?ValS) { s?.x = 1 }
    , "值类型的可选链表达式不能作为赋值左值");
    try expectDiagContains(
        \\class C {
        \\    public init() {}
        \\    public func f() { this() }
        \\}
    , "构造器委托调用只能出现在实例构造器内部");
    try expectDiagContains(
        \\struct AddRetStr {
        \\    public operator func +(rhs: Int64): String { "bad" }
        \\}
        \\func badCompAssign() { var v = AddRetStr(); v += 1 }
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\interface I {}
        \\extend I { public func f(): Unit {} }
    , "该类型不支持 extend 扩展声明");
    try expectDiagContains(
        \\class FinalBase {}
        \\class Sub <: FinalBase {}
    , "不能继承未声明 open 或 abstract 的类");
    try expectDiagContains(
        \\interface I {}
        \\struct S <: I {
        \\    public func f() { let x = super }
        \\}
    , "super 只能在存在父类的 class 声明内部使用");
    try expectDiagContains(
        \\struct S {
        \\    public var x: Int64 = 0
        \\    public func badMut() { this.x = 1 }
        \\}
    , "在 struct 非 mut 方法中不能修改实例字段");
    try expectDiagContains(
        \\struct S { public var x: Int64 = 0 }
        \\func badImmutField() { let s = S(); s.x = 1 }
    , "不能修改不可变值类型的字段");
    try expectDiagContains(
        \\func badTupleSet() { var t = (1, 2); t[0] = 3 }
    , "元组元素不可通过下标修改");
    try expectDiagContains(
        \\func badStringSet() { var s = "ab"; s[0] = 65u8 }
    , "String 字符不可通过下标修改");

    // 非递归入口函数调用互递归函数时，仅环路成员报错，入口函数自身不报错
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const cyc_src =
        \\func entry() { cycA() }
        \\func cycA() { cycB() }
        \\func cycB() { cycA() }
    ;
    const f_cyc = try db.addWorkspaceFile("/cyc/entry.cj", cyc_src, .{});
    const diags = try db.allDiagnostics(gpa, f_cyc);
    defer gpa.free(diags);
    const entry_end = std.mem.indexOf(u8, cyc_src, "\nfunc cycA").?;
    var cyc_diag_count: usize = 0;
    for (diags) |d| {
        if (std.mem.indexOf(u8, d.message, "递归函数无法推导返回类型") != null) {
            try std.testing.expect(d.range.start >= entry_end);
            cyc_diag_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), cyc_diag_count);
}

test "审查回归：&& 条件 let 解构作用域、枚举构造器模式与未初始化 let 赋值" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const ok_src =
        \\func pick(opt: ?Int64): Int64 {
        \\    if (let Some(v) <- opt && v > 0) {
        \\        v
        \\    } else {
        \\        0
        \\    }
        \\}
        \\
        \\func drain(opt: ?Int64): Unit {
        \\    while (let Some(v) <- opt && v > 0) {
        \\        let _ = v
        \\    }
        \\}
        \\
        \\func eqNone(a: ?Int64): Bool {
        \\    match ((a, a)) {
        \\        case (None, None) => true
        \\        case _ => false
        \\    }
        \\}
        \\
        \\func initInBranches(c: Bool): Int64 {
        \\    let x: Int64
        \\    if (c) {
        \\        x = 1
        \\    } else {
        \\        x = 2
        \\    }
        \\    x
        \\}
        \\
        \\func shadowCtor(): Int64 {
        \\    let Some = 1
        \\    Some
        \\}
    ;
    const f_ok = try db.addWorkspaceFile("/reg/scope_ok.cj", ok_src, .{});
    const diags_ok = try db.allDiagnostics(gpa, f_ok);
    defer gpa.free(diags_ok);
    if (diags_ok.len > 0) {
        for (diags_ok) |d| {
            std.debug.print("作用域回归意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), diags_ok.len);

    // `&&` 条件创建 if/while 分支作用域
    const rd = try db.resolve(f_ok);
    var if_let_scopes: usize = 0;
    var while_let_scopes: usize = 0;
    for (rd.scopes) |s| {
        if (s.kind == .if_let_branch) if_let_scopes += 1;
        if (s.kind == .while_let_branch) while_let_scopes += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), if_let_scopes);
    try std.testing.expectEqual(@as(usize, 1), while_let_scopes);

    try expectDiagContains(
        \\func dupPat(a: ?Int64): Bool {
        \\    match ((a, a)) {
        \\        case (x, x) => true
        \\        case _ => false
        \\    }
        \\}
    , "同一作用域内重复定义标识符");
    try expectDiagContains(
        \\func reassignImmutable(): Unit {
        \\    let y = 1
        \\    y = 2
        \\}
    , "不能对不可变局部变量或形参赋值");
    try expectDiagContains(
        \\func compoundUninitialized(): Unit {
        \\    let z: Int64
        \\    z += 1
        \\}
    , "不能对不可变局部变量或形参赋值");
}

test "父包导入当前包子包" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const child_src =
        \\protected package demo.deriving.builtins
        \\
        \\public func marker(): Int64 {
        \\    1
        \\}
    ;
    const parent_src =
        \\package demo.deriving
        \\
        \\import demo.deriving.builtins
    ;
    const alias_child_src =
        \\package demo2.deriving.builtins
        \\
        \\public func marker(): Int64 {
        \\    2
        \\}
    ;
    const alias_parent_src =
        \\package demo2.deriving
        \\
        \\import demo2.deriving.builtins as impl
    ;
    const f_child = try db.addWorkspaceFile("/derive/builtins.cj", child_src, .{});
    const f_parent = try db.addWorkspaceFile("/derive/plug.cj", parent_src, .{});
    const f_alias_child = try db.addWorkspaceFile("/derive2/builtins.cj", alias_child_src, .{});
    const f_alias_parent = try db.addWorkspaceFile("/derive2/plug.cj", alias_parent_src, .{});

    const child_pkg = try db.packageOfFile(f_child);
    const parent_pkg = try db.packageOfFile(f_parent);
    const parent_state = try db.packageState(parent_pkg);
    var depends_on_child = false;
    for (parent_state.direct_deps) |dep| {
        if (dep == child_pkg) depends_on_child = true;
    }
    try std.testing.expect(depends_on_child);

    const s_builtins = try db.strings.intern("builtins");
    const parent_rd = try db.resolve(f_parent);
    try std.testing.expectEqual(child_pkg, parent_rd.explicit_pkg_imports.get(s_builtins).?);

    const alias_child_pkg = try db.packageOfFile(f_alias_child);
    const s_impl = try db.strings.intern("impl");
    const alias_rd = try db.resolve(f_alias_parent);
    try std.testing.expectEqual(alias_child_pkg, alias_rd.explicit_pkg_imports.get(s_impl).?);

    for ([_]common.FileId{ f_parent, f_alias_parent }) |f| {
        const diags = try db.allDiagnostics(gpa, f);
        defer gpa.free(diags);
        for (diags) |d| {
            std.debug.print("子包导入意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
        }
        try std.testing.expectEqual(@as(usize, 0), diags.len);
    }
}

test "源码构建 std.core 替换引导包并绑定 KnownDefs" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package std.core
        \\
        \\public interface Any {}
        \\
        \\public open class Object <: Any {}
        \\
        \\public interface ToString {}
        \\
        \\public struct String <: ToString {}
        \\
        \\public struct Array<T> {}
        \\
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
        \\
        \\public struct Range<T> {}
        \\
        \\public open class Exception <: ToString {}
        \\
        \\public open class Error <: ToString {}
    ;
    const f = try db.addWorkspaceFile("/std/core/core.cj", src, .{});
    const s_std = try db.strings.intern("std");
    const s_core = try db.strings.intern("core");
    const core_pkg = try db.pkg_interner.internPackage(null, &.{ s_std, s_core });
    try std.testing.expectEqual(core_pkg, try db.packageOfFile(f));
    try std.testing.expect(db.packages.get(core_pkg).?.is_bootstrap);

    const ps = try db.packageState(core_pkg);
    try std.testing.expect(!ps.is_bootstrap);
    try std.testing.expect(!ps.is_preloaded);
    try std.testing.expectEqual(@as(usize, 1), ps.files.len);

    try std.testing.expectEqual(core_pkg, db.types.known.std_core_pkg.?);
    const array_def = db.types.known.array_struct.?;
    const option_def = db.types.known.option_enum.?;
    const string_def = db.types.known.string_struct.?;
    try std.testing.expectEqual(ps.generation, array_def.pkg_gen);
    try std.testing.expectEqual(ps.generation, option_def.pkg_gen);
    try std.testing.expectEqual(ps.generation, string_def.pkg_gen);
    try std.testing.expectEqual(ps.generation, db.types.known.range_struct.?.pkg_gen);
    try std.testing.expectEqual(ps.generation, db.types.known.object_class.?.pkg_gen);
    try std.testing.expectEqual(ps.generation, db.types.known.any_iface.?.pkg_gen);
    try std.testing.expectEqual(ps.generation, db.types.known.exception_class.?.pkg_gen);
    try std.testing.expectEqual(ps.generation, db.types.known.error_class.?.pkg_gen);
    try std.testing.expectEqual(ps.generation, db.types.known.option_some.?.pkg_gen);
    try std.testing.expectEqual(ps.generation, db.types.known.option_none.?.pkg_gen);
    _ = try db.getDef(array_def);

    // 其他包经隐式预导入解析源码 std.core 中的类型
    const app_src =
        \\package app
        \\
        \\public func identity(a: Array<Int64>): Array<Int64> {
        \\    a
        \\}
        \\
        \\public func maybe(v: Option<Int64>): Option<Int64> {
        \\    v
        \\}
    ;
    const f_app = try db.addWorkspaceFile("/app/main.cj", app_src, .{});
    const app_diags = try db.allDiagnostics(gpa, f_app);
    defer gpa.free(app_diags);
    for (app_diags) |d| {
        std.debug.print("源码 std.core 预导入意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), app_diags.len);
}

test "继承成员无限定查找" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package inherit
        \\
        \\open class Node {
        \\    protected var indent: Int64 = 0
        \\    public var size: Int64 = 1
        \\
        \\    protected func step(): Int64 {
        \\        1
        \\    }
        \\
        \\    public func combine(a: Int64): Int64 {
        \\        a
        \\    }
        \\
        \\    public func combine(a: Int64, b: Int64): Int64 {
        \\        a + b
        \\    }
        \\}
        \\
        \\open class Decl <: Node {
        \\    protected func bump(v: Int64): Int64 {
        \\        indent = indent + v
        \\        step() + indent + size
        \\    }
        \\}
        \\
        \\class ClassDecl <: Decl {
        \\    public func render(): Int64 {
        \\        indent = indent + 1
        \\        size = size + 1
        \\        step() + indent + size + bump(1) + combine(1) + combine(2, 3)
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/inherit/nodes.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("继承成员查找意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "RawArray 内建类型参数、下标与传递" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{ .features = try expectFeatureSet("opencj/global_embed_api") });
    defer db.deinit();

    const src =
        \\func takeRaw(ra: RawArray<UInt64>): UInt64 {
        \\    ra[0]
        \\}
        \\
        \\func passRaw(ra: RawArray<UInt64>): UInt64 {
        \\    takeRaw(ra) + ra[1]
        \\}
    ;
    const f = try db.addWorkspaceFile("/rawarray/build.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("RawArray 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);

    try expectDiagContainsWithFeatures(
        \\func badRawArgs(): Unit {
        \\    let a: RawArray<Int64, Int64> = RawArray<Int64>()
        \\    let _ = a
        \\}
    , "RawArray 必须恰好包含 1 个类型实参", "opencj/global_embed_api");
    try expectDiagContainsWithFeatures(
        \\func rawIndexType(ra: RawArray<UInt64>): UInt32 {
        \\    ra[0]
        \\}
    , "表达式类型与期望类型不兼容", "opencj/global_embed_api");
    try expectDiagContainsWithFeatures(
        \\func takeU64(ra: RawArray<UInt64>): Unit {}
        \\func passI64(ra: RawArray<Int64>): Unit {
        \\    takeU64(ra)
        \\}
    , "未找到匹配实参列表的函数重载", "opencj/global_embed_api");
}

test "RawArray 默认仅在 std.core 内可见，启用 opencj/global_embed_api 后全局可用" {
    const gpa = std.testing.allocator;
    const src =
        \\func f(x: RawArray<Int64>): Unit {}
    ;
    // 默认总表：普通包内的 `RawArray` 不是内建类型，按普通类型名查找失败。
    try expectDiagContains(src, "未找到指定的类型名称");

    // 启用 `opencj/global_embed_api` 后同一源码无诊断。
    var enabled_db = try Database.init(gpa, .{ .features = try expectFeatureSet("opencj/global_embed_api") });
    defer enabled_db.deinit();
    const enabled_fid = try enabled_db.addWorkspaceFile("/rawarray/visible.cj", src, .{});
    const enabled_diags = try enabled_db.allDiagnostics(gpa, enabled_fid);
    defer gpa.free(enabled_diags);
    try std.testing.expectEqual(@as(usize, 0), enabled_diags.len);

    // 默认总表下同名用户声明通过普通查找解析，不被内建类型遮蔽。
    const user_src =
        \\class RawArray<T> {
        \\    init() {}
        \\}
        \\
        \\func f(x: RawArray<Int64>): Unit {}
    ;
    var user_db = try Database.init(gpa, .{});
    defer user_db.deinit();
    const user_fid = try user_db.addWorkspaceFile("/rawarray/user.cj", user_src, .{});
    const user_diags = try user_db.allDiagnostics(gpa, user_fid);
    defer gpa.free(user_diags);
    for (user_diags) |d| {
        std.debug.print("用户 RawArray 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), user_diags.len);
}

test "Java/ObjC 互操作注解按 feature 门控并在 lowering 中分类" {
    const gpa = std.testing.allocator;
    const java_src =
        \\@Java[Pack: "p"]
        \\class A {}
        \\
    ;

    // 默认总表：`@Java` 不是内置注解，退化为声明位置宏调用并因找不到宏定义报 name_res 错误。
    var default_db = try Database.init(gpa, .{});
    defer default_db.deinit();
    const default_fid = try default_db.addWorkspaceFile("/cjmp/java_default.cj", java_src, .{});
    const default_diags = try default_db.allDiagnostics(gpa, default_fid);
    defer gpa.free(default_diags);
    var default_errors: usize = 0;
    for (default_diags) |d| {
        if (d.severity == .err and d.source.eql(.name_res)) default_errors += 1;
    }
    try std.testing.expect(default_errors >= 1);

    // 启用 `cjmp/java:1.0`：同一源码无诊断，首个顶层项为带 `.java` 内置注解的 class。
    var java_db = try Database.init(gpa, .{ .features = try expectFeatureSet("cjmp/java:1.0") });
    defer java_db.deinit();
    const java_fid = try java_db.addWorkspaceFile("/cjmp/java_enabled.cj", java_src, .{});
    const java_diags = try java_db.allDiagnostics(gpa, java_fid);
    defer gpa.free(java_diags);
    try std.testing.expectEqual(@as(usize, 0), java_diags.len);
    const java_lowered = try java_db.lower(java_fid);
    const java_item = java_lowered.hir_file.items[0];
    try std.testing.expectEqual(std.meta.Tag(common.HirItem).class, std.meta.activeTag(java_item));
    try std.testing.expectEqual(common.annotation.BuiltinAnnotation.java, java_item.class.annotations[0].builtin.?);

    const objc_src =
        \\@ObjC
        \\class B {}
        \\
    ;

    // 默认总表：`@ObjC` 同样按未知宏处理并报 name_res 错误。
    const default_objc_fid = try default_db.addWorkspaceFile("/cjmp/objc_default.cj", objc_src, .{});
    const default_objc_diags = try default_db.allDiagnostics(gpa, default_objc_fid);
    defer gpa.free(default_objc_diags);
    var default_objc_errors: usize = 0;
    for (default_objc_diags) |d| {
        if (d.severity == .err and d.source.eql(.name_res)) default_objc_errors += 1;
    }
    try std.testing.expect(default_objc_errors >= 1);

    // 启用 `cjmp/objc:1.0`：同一源码无诊断，首个顶层项为带 `.objc` 内置注解的 class。
    var objc_db = try Database.init(gpa, .{ .features = try expectFeatureSet("cjmp/objc:1.0") });
    defer objc_db.deinit();
    const objc_fid = try objc_db.addWorkspaceFile("/cjmp/objc_enabled.cj", objc_src, .{});
    const objc_diags = try objc_db.allDiagnostics(gpa, objc_fid);
    defer gpa.free(objc_diags);
    try std.testing.expectEqual(@as(usize, 0), objc_diags.len);
    const objc_lowered = try objc_db.lower(objc_fid);
    const objc_item = objc_lowered.hir_file.items[0];
    try std.testing.expectEqual(std.meta.Tag(common.HirItem).class, std.meta.activeTag(objc_item));
    try std.testing.expectEqual(common.annotation.BuiltinAnnotation.objc, objc_item.class.annotations[0].builtin.?);
}

test "内置注解派生声明元数据写入包状态" {
    const gpa = std.testing.allocator;
    const src =
        \\@C
        \\@CallingConv[CDECL]
        \\@FastNative
        \\@Intrinsic
        \\@Frozen
        \\@OverflowWrapping
        \\@OverflowSaturating
        \\@ConstSafe
        \\@Deprecated[message: "old", since: "1.2.3", strict: true]
        \\@Attribute[State, "Binding"]
        \\public func nativeAdd(a: Int64, b: Int64): Int64 {
        \\    a + b
        \\}
        \\
        \\public func plain(): Int64 {
        \\    0
        \\}
        \\
        \\@Annotation[target: [MemberFunction]]
        \\public class Marker {
        \\    @Frozen
        \\    public func mark(): Unit {}
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/annotation_meta/meta.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));

    // 顶层函数：`@C` 与 `@CallingConv[CDECL]` 同时置位 `DefFlags.is_c`，其余编译标记写入 `AnnotationMeta`。
    const fn_def = ps.lookupTop(try db.strings.intern("nativeAdd"))[0].def;
    const fn_meta = ps.annotationMetaOf(fn_def);
    try std.testing.expect((try db.getDef(fn_def)).flags.is_c);
    try std.testing.expectEqual(CallingConvention.cdecl, fn_meta.calling_conv);
    try std.testing.expect(fn_meta.is_intrinsic);
    try std.testing.expect(fn_meta.is_fast_native);
    try std.testing.expect(fn_meta.is_frozen);
    try std.testing.expect(fn_meta.is_const_safe);
    // 多个 `@Overflow*` 按最后一个生效。
    try std.testing.expectEqual(OverflowStrategy.saturating, fn_meta.overflow);
    // `@Deprecated` 的 message/since 为去引号的驻留文本，strict 取布尔字面量。
    const deprecated = fn_meta.deprecated.?;
    try std.testing.expectEqualStrings("old", db.strings.get(deprecated.message.?));
    try std.testing.expectEqualStrings("1.2.3", db.strings.get(deprecated.since.?));
    try std.testing.expect(deprecated.strict);
    // `@Attribute` 同时接受标识符与字符串字面量属性名。
    try std.testing.expectEqual(@as(usize, 2), fn_meta.attrs.len);
    try std.testing.expectEqualStrings("State", db.strings.get(fn_meta.attrs[0]));
    try std.testing.expectEqualStrings("Binding", db.strings.get(fn_meta.attrs[1]));

    // 未附加注解的声明保持默认值。
    const plain_def = ps.lookupTop(try db.strings.intern("plain"))[0].def;
    const plain_meta = ps.annotationMetaOf(plain_def);
    try std.testing.expect(!(try db.getDef(plain_def)).flags.is_c);
    try std.testing.expectEqual(CallingConvention.none, plain_meta.calling_conv);
    try std.testing.expectEqual(OverflowStrategy.default, plain_meta.overflow);
    try std.testing.expectEqual(@as(?DeprecatedInfo, null), plain_meta.deprecated);
    try std.testing.expectEqual(@as(usize, 0), plain_meta.attrs.len);
    try std.testing.expectEqual(@as(u16, 0), plain_meta.annotation_targets);

    // `@Annotation` 类：`is_annotation_class` 置位，`target` 数组字面量转换为位置位掩码。
    const marker_def = ps.lookupTop(try db.strings.intern("Marker"))[0].def;
    const marker_meta = ps.annotationMetaOf(marker_def);
    try std.testing.expect(marker_meta.is_annotation_class);
    try std.testing.expectEqual(package_state.annotationTargetMask(.member_function), marker_meta.annotation_targets);

    // 成员函数与顶层函数走同一转换路径。
    const marker_entry = try db.getDef(marker_def);
    var mark_meta: ?AnnotationMeta = null;
    for (marker_entry.members) |member| {
        const member_entry = try db.getDef(member);
        if (member_entry.name == try db.strings.intern("mark")) mark_meta = member_entry.annotation;
    }
    try std.testing.expect(mark_meta.?.is_frozen);
}

test "内置注解：@C 结构体声明约束" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\interface Marker {}
        \\
        \\@C
        \\struct Generic<T> {
        \\    let value: T
        \\}
        \\
        \\@C
        \\struct WithIface <: Marker {}
        \\
        \\@C
        \\struct WithString {
        \\    let s: String
        \\}
        \\
        \\@C
        \\struct WithUnit {
        \\    let u: Unit
        \\}
        \\
        \\@C
        \\struct WithStaticString {
        \\    static let s: String = ""
        \\}
        \\
        \\@C
        \\struct Point {
        \\    let x: Int64
        \\    let y: Int64
        \\}
        \\
        \\struct Plain {
        \\    let s: String = ""
        \\}
        \\
        \\enum Holder {
        \\    | Payload(Point)
        \\}
        \\
        \\func tupleOf(p: Point): (Point, Int64) {
        \\    (p, 1)
        \\}
        \\
        \\func boxPoint(p: Point): Any {
        \\    p
        \\}
        \\
        \\func keepPlain(p: Plain): String {
        \\    p.s
        \\}
    ;
    const f = try db.addWorkspaceFile("/cstruct/constraints.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "@C 结构体不能带泛型参数"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "@C 结构体不能实现接口"));
    // 实例成员与静态成员变量都要满足 `CType` 约束。
    try std.testing.expectEqual(@as(usize, 2), countDiagsContaining(diags, "@C 结构体成员类型必须满足 CType 约束"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "@C 结构体成员类型不能为 Unit"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "@C 结构体不能作为枚举关联值类型"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "@C 结构体不能作为元组成员类型"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "@C 结构体实例不能自动装箱为接口"));
    try std.testing.expectEqual(@as(usize, 8), diags.len);
}

test "内置注解：@Annotation 类约束与 target 实参" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const valid_src =
        \\@Annotation[target: [MemberFunction, GlobalFunction]]
        \\public class FunctionMarker {
        \\    public const init() {}
        \\}
        \\
        \\@Annotation
        \\public class AllMarker {
        \\    public const init() {}
        \\}
    ;
    const valid_f = try db.addWorkspaceFile("/annotation/class_valid.cj", valid_src, .{});
    const valid_diags = try db.allDiagnostics(gpa, valid_f);
    defer gpa.free(valid_diags);
    for (valid_diags) |d| {
        std.debug.print("@Annotation 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), valid_diags.len);

    // `target` 数组字面量写入位掩码；省略 `target` 时为全部位置。
    const valid_ps = try db.packageState(try db.packageOfFile(valid_f));
    const function_meta = valid_ps.annotationMetaOf(valid_ps.lookupTop(try db.strings.intern("FunctionMarker"))[0].def);
    const expected_mask = package_state.annotationTargetMask(.member_function) | package_state.annotationTargetMask(.global_function);
    try std.testing.expectEqual(expected_mask, function_meta.annotation_targets);
    const all_meta = valid_ps.annotationMetaOf(valid_ps.lookupTop(try db.strings.intern("AllMarker"))[0].def);
    try std.testing.expectEqual(annotation_targets_all, all_meta.annotation_targets);

    const invalid_src =
        \\@Annotation
        \\public class NoConstInit {
        \\    public init() {}
        \\}
        \\
        \\@Annotation
        \\class InternalMarker {
        \\    public const init() {}
        \\}
        \\
        \\@Annotation
        \\public abstract class AbstractMarker {
        \\    public const init() {}
        \\}
        \\
        \\@Annotation
        \\public struct NotAClass {}
        \\
        \\@Annotation[target: MemberFunction]
        \\public class BadShape {
        \\    public const init() {}
        \\}
        \\
        \\@Annotation[target: [NotAKind]]
        \\public class BadName {
        \\    public const init() {}
        \\}
        \\
        \\@Annotation[target: [MemberFunction], target: [GlobalFunction]]
        \\public class DuplicateTarget {
        \\    public const init() {}
        \\}
    ;
    const invalid_f = try db.addWorkspaceFile("/annotation/class_invalid.cj", invalid_src, .{});
    const invalid_diags = try db.allDiagnostics(gpa, invalid_f);
    defer gpa.free(invalid_diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "@Annotation 类必须提供至少一个 const init"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "@Annotation 类不能声明为 abstract、open 或 sealed"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "@Annotation 只能修饰 class 声明"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "@Annotation 的 target 实参必须为 AnnotationKind 数组字面量"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "@Annotation 的 target 实参只能使用 AnnotationKind 成员名"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "@Annotation 最多只能指定一个 target 实参"));
    // 内置注解预校验额外报告：`@Annotation` 不允许修饰 struct，且两个 `target` 实参超出个数上限。
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "注解 '@Annotation' 不能修饰该声明"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(invalid_diags, "注解 '@Annotation' 实参个数不合法"));
    // 非 public 的注解类只产生警告，不产生错误。
    var warnings: usize = 0;
    var errors: usize = 0;
    for (invalid_diags) |d| {
        if (d.severity == .warning and std.mem.indexOf(u8, d.message, "@Annotation 类必须声明为 public") != null) warnings += 1;
        if (d.severity == .err) errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), warnings);
    try std.testing.expectEqual(@as(usize, 8), errors);
}

test "自定义注解：声明、使用、target 约束、const 构造器与常量实参" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 1. 定义包：含 @Annotation / @!Annotation、限定与非限定 AnnotationKind、多构造器重载与 const 主构造器。
    const defs_src =
        \\package annodef
        \\
        \\@Annotation
        \\public class Marked {
        \\    public const init() {}
        \\}
        \\
        \\@!Annotation[target: [Type, MemberFunction, GlobalFunction, MemberVariable, GlobalVariable, MemberProperty, Init, Parameter, EnumConstructor, Extension]]
        \\public class Version {
        \\    public let code: String
        \\    public let level: Int64
        \\    public const init(code: String) {
        \\        this.code = code
        \\        this.level = 0
        \\    }
        \\    public const init(code: String, level!: Int64) {
        \\        this.code = code
        \\        this.level = level
        \\    }
        \\}
        \\
        \\@Annotation[target: [AnnotationKind.MemberFunction]]
        \\public class OnlyMemberFunc {
        \\    public const init(tag: String) {}
        \\}
        \\
        \\@Annotation
        \\public class PrimaryMarked {
        \\    public const PrimaryMarked(public let id: Int64) {}
        \\}
        \\
        \\@Annotation
        \\class HiddenMarker {
        \\    public const init() {}
        \\}
    ;
    const defs_f = try db.addWorkspaceFile("/annodef/defs.cj", defs_src, .{});
    const defs_diags = try db.allDiagnostics(gpa, defs_f);
    defer gpa.free(defs_diags);
    // 仅有 HiddenMarker 非 public 的一条 warning，零 error。
    var defs_errors: usize = 0;
    for (defs_diags) |d| {
        if (d.severity == .err) {
            std.debug.print("defs 意外错误: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
            defs_errors += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), defs_errors);

    // 2. 合法使用：覆盖全部 10 种 AnnotationKind、无参省略 []、空 []、@!Name、跨包限定名与 const 实参。
    const use_ok_src =
        \\package app
        \\import annodef.*
        \\import annodef
        \\
        \\const VER: String = "1.0"
        \\const func makeLevel(): Int64 { 2 }
        \\
        \\@Version[VER, level: makeLevel()]
        \\@Marked
        \\public class Service {
        \\    @Version["field"]
        \\    public var count: Int64 = 0
        \\
        \\    @Version["init"]
        \\    public init() {}
        \\
        \\    @OnlyMemberFunc["run"]
        \\    @!Marked[]
        \\    public func run(@Version["param"] x: Int64): Int64 {
        \\        return x + this.count
        \\    }
        \\
        \\    @Version["prop"]
        \\    public mut prop value: Int64 {
        \\        get() { this.count }
        \\        set(@Marked v) { this.count = v }
        \\    }
        \\}
        \\
        \\@annodef.PrimaryMarked[42]
        \\public enum Color {
        \\    | @Marked
        \\      @Version["red"]
        \\      Red
        \\    | Blue
        \\}
        \\
        \\@Version["ext"]
        \\extend Service {
        \\    @OnlyMemberFunc["ext_m"]
        \\    public func ping(): Int64 { 1 }
        \\}
        \\
        \\@Version["gvar"]
        \\public let GLOBAL_FLAG: Int64 = 1
        \\
        \\@Version["gfunc"]
        \\public func topEntry(): Int64 { GLOBAL_FLAG }
    ;
    const use_ok_f = try db.addWorkspaceFile("/app/ok.cj", use_ok_src, .{});
    const use_ok_diags = try db.allDiagnostics(gpa, use_ok_f);
    defer gpa.free(use_ok_diags);
    for (use_ok_diags) |d| {
        std.debug.print("use_ok 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), use_ok_diags.len);

    // 3. LSP 定位与引用：@Version 与实参中的 VER 常量均能解析，且 Version 类可查到引用。
    const ver_anno_off: u32 = @intCast(std.mem.indexOf(u8, use_ok_src, "Version[VER").?);
    const ver_sym = try db.symbolAt(use_ok_f, ver_anno_off);
    try std.testing.expect(ver_sym != null);
    const ver_const_off: u32 = @intCast(std.mem.indexOf(u8, use_ok_src, "VER, level").?);
    const ver_const_sym = try db.symbolAt(use_ok_f, ver_const_off);
    try std.testing.expect(ver_const_sym != null);
    try std.testing.expectEqualStrings("VER", ver_const_sym.?.name);

    const defs_ps = try db.packageState(try db.packageOfFile(defs_f));
    const marked_def = defs_ps.lookupTop(try db.strings.intern("Marked"))[0].def;
    const marked_refs = try db.references(gpa, .{ .def = marked_def }, false);
    defer gpa.free(marked_refs);
    try std.testing.expect(marked_refs.len >= 3);

    // 4. 非法使用：target 位置违规、构造器不匹配、非 const 实参、局部声明位置、跨包访问非 public 注解。
    const use_bad_src =
        \\package appbad
        \\import annodef.*
        \\
        \\let runtimeStr: String = "rt"
        \\func runtimeLevel(): Int64 { 3 }
        \\
        \\@OnlyMemberFunc["bad_on_class"]
        \\public class BadTargetClass {}
        \\
        \\@OnlyMemberFunc["bad_on_gfunc"]
        \\public func badGlobalFunc() {
        \\    @Marked
        \\    let localVal: Int64 = 1
        \\    _ = localVal
        \\}
        \\
        \\@Version[123]
        \\public func badCtorArg() {}
        \\
        \\@Version[runtimeStr, level: runtimeLevel()]
        \\public func badNonConstArg() {}
        \\
        \\@HiddenMarker
        \\public func badPrivateAnno() {}
    ;
    const use_bad_f = try db.addWorkspaceFile("/appbad/bad.cj", use_bad_src, .{});
    const use_bad_diags = try db.allDiagnostics(gpa, use_bad_f);
    defer gpa.free(use_bad_diags);
    try std.testing.expectEqual(@as(usize, 0), countDiagsContaining(use_bad_diags, "未接入宏展开提供方"));
    try std.testing.expectEqual(@as(usize, 0), countDiagsContaining(use_bad_diags, "找不到宏定义"));
    try std.testing.expectEqual(@as(usize, 3), countDiagsContaining(use_bad_diags, "不能应用于当前声明位置"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(use_bad_diags, "没有匹配的 const 构造器"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(use_bad_diags, "自定义注解的实参必须是编译期常量表达式"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(use_bad_diags, "自定义注解的实参只能调用 const 函数或 const 构造器"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(use_bad_diags, "自定义注解类在当前作用域不可访问"));
}

test "内置注解：@Intrinsic 顶层无函数体声明与包限制" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 允许的标准库包中，顶层无函数体声明被接受。
    const allowed_src =
        \\package std.math
        \\
        \\@Intrinsic
        \\public func sin(x: Float64): Float64
    ;
    const allowed_f = try db.addWorkspaceFile("/std/math/sin.cj", allowed_src, .{});
    const allowed_diags = try db.allDiagnostics(gpa, allowed_f);
    defer gpa.free(allowed_diags);
    for (allowed_diags) |d| {
        std.debug.print("@Intrinsic 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), allowed_diags.len);

    // 非允许包中的 `@Intrinsic` 声明报错。
    const foreign_pkg_src =
        \\package demo.intrinsic
        \\
        \\@Intrinsic
        \\public func cos(x: Float64): Float64
    ;
    const foreign_pkg_f = try db.addWorkspaceFile("/demo/intrinsic/cos.cj", foreign_pkg_src, .{});
    const foreign_pkg_diags = try db.allDiagnostics(gpa, foreign_pkg_f);
    defer gpa.free(foreign_pkg_diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(foreign_pkg_diags, "@Intrinsic 只能声明在允许的标准库包中"));
    try std.testing.expectEqual(@as(usize, 1), foreign_pkg_diags.len);

    // 成员函数上的 `@Intrinsic` 报错。
    const member_src =
        \\package std.math
        \\
        \\public class Native {
        \\    @Intrinsic
        \\    public func tan(x: Float64): Float64
        \\}
    ;
    const member_f = try db.addWorkspaceFile("/std/math/native.cj", member_src, .{});
    const member_diags = try db.allDiagnostics(gpa, member_f);
    defer gpa.free(member_diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(member_diags, "@Intrinsic 只能修饰顶层函数"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(member_diags, "注解 '@Intrinsic' 不能修饰该声明"));
    try std.testing.expectEqual(@as(usize, 2), member_diags.len);

    // 省略返回类型标注的 `@Intrinsic` 函数报错。
    const omitted_ret_src =
        \\package std.math
        \\
        \\@Intrinsic
        \\public func floor(x: Float64) {
        \\    x
        \\}
    ;
    const omitted_ret_f = try db.addWorkspaceFile("/std/math/floor.cj", omitted_ret_src, .{});
    const omitted_ret_diags = try db.allDiagnostics(gpa, omitted_ret_f);
    defer gpa.free(omitted_ret_diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(omitted_ret_diags, "@Intrinsic 函数必须显式书写返回类型"));
    try std.testing.expectEqual(@as(usize, 1), omitted_ret_diags.len);
}

test "内置注解预校验：位置、实参个数、模块范围与重复" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 位置：`@C` 只允许顶层函数、`main` 与结构体；`@Intrinsic` 只允许顶层函数。
    const position_src =
        \\@C
        \\class CClass {}
        \\
        \\@C
        \\interface CInterface {}
        \\
        \\@C
        \\enum CEnum {
        \\    | Only
        \\}
        \\
        \\@C
        \\type CAlias = Int64
        \\
        \\class Carrier {
        \\    @C
        \\    public func cMethod(): Int64 {
        \\        0
        \\    }
        \\
        \\    @Intrinsic
        \\    public func intrinsicMethod(): Int64 {
        \\        0
        \\    }
        \\}
    ;
    const position_f = try db.addWorkspaceFile("/annotation_check/position.cj", position_src, .{});
    const position_diags = try db.allDiagnostics(gpa, position_f);
    defer gpa.free(position_diags);
    try std.testing.expectEqual(@as(usize, 5), countDiagsContaining(position_diags, "注解 '@C' 不能修饰该声明"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(position_diags, "注解 '@Intrinsic' 不能修饰该声明"));

    // 实参个数与重复：`@OverflowWrapping` 只接受 0 或 1 个实参，同名重复报错。
    const duplicate_src =
        \\@Frozen
        \\@Frozen
        \\public func twiceFrozen(): Unit {}
        \\
        \\@OverflowWrapping
        \\@OverflowWrapping
        \\public func twiceWrapping(): Int64 {
        \\    0
        \\}
        \\
        \\@OverflowWrapping[wrapping, throwing]
        \\public func badArgCount(): Int64 {
        \\    0
        \\}
    ;
    const duplicate_f = try db.addWorkspaceFile("/annotation_check/duplicate.cj", duplicate_src, .{});
    const duplicate_diags = try db.allDiagnostics(gpa, duplicate_f);
    defer gpa.free(duplicate_diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(duplicate_diags, "注解 '@Frozen' 重复"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(duplicate_diags, "注解 '@OverflowWrapping' 重复"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(duplicate_diags, "注解 '@OverflowWrapping' 实参个数不合法"));

    // 模块范围：`@ConstSafe` 只允许在 `std` 模块声明。
    const outside_std_src =
        \\@ConstSafe
        \\public func constSafeOutsideStd(): Int64 {
        \\    0
        \\}
    ;
    const outside_std_f = try db.addWorkspaceFile("/annotation_check/const_safe.cj", outside_std_src, .{});
    const outside_std_diags = try db.allDiagnostics(gpa, outside_std_f);
    defer gpa.free(outside_std_diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(outside_std_diags, "注解 '@ConstSafe' 只能在 std 模块使用"));
    try std.testing.expectEqual(@as(usize, 1), outside_std_diags.len);

    // 合法对照：`std` 模块内的 `@C`、`@Frozen`、`@OverflowWrapping` 与 `@ConstSafe` 均不产生诊断。
    const valid_src =
        \\package std.demo
        \\
        \\@C
        \\public func cAdd(a: Int64, b: Int64): Int64 {
        \\    a + b
        \\}
        \\
        \\@C
        \\public struct Point {
        \\    let x: Int64
        \\}
        \\
        \\@Frozen
        \\public func frozenFn(): Unit {}
        \\
        \\@OverflowWrapping
        \\public func wrapAround(): Int64 {
        \\    0
        \\}
        \\
        \\@ConstSafe
        \\public func constSafeInsideStd(): Int64 {
        \\    0
        \\}
    ;
    const valid_f = try db.addWorkspaceFile("/std/demo/annotations.cj", valid_src, .{});
    const valid_diags = try db.allDiagnostics(gpa, valid_f);
    defer gpa.free(valid_diags);
    for (valid_diags) |d| {
        std.debug.print("内置注解预校验意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), valid_diags.len);
}

test "内建泛型 CPointer 扩展、CPointer 与 CString 转换调用" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\interface PtrMarker {}
        \\
        \\extend<T> CPointer<T> <: PtrMarker {
        \\    public func isNull2(): Bool {
        \\        true
        \\    }
        \\
        \\    public func toUIntNative2(): UIntNative {
        \\        0
        \\    }
        \\
        \\    public func constrainElement(): Unit {
        \\        needCType<T>(this)
        \\    }
        \\}
        \\
        \\func needCType<T>(p: CPointer<T>): Unit where T <: CType {}
        \\
        \\func usePtr(p: CPointer<UInt8>): Bool {
        \\    p.isNull2() && p.toUIntNative2() == 0
        \\}
        \\
        \\func asMarker(p: CPointer<UInt8>): PtrMarker {
        \\    p
        \\}
        \\
        \\func zeroPtr(): CPointer<UInt8> {
        \\    CPointer()
        \\}
        \\
        \\func makePtr(p: CPointer<UInt8>): CPointer<UInt8> {
        \\    let q: CPointer<UInt8> = CPointer()
        \\    let r = CPointer<UInt8>(p)
        \\    let _ = (q, r)
        \\    CPointer<UInt8>()
        \\}
        \\
        \\func toCString(p: CPointer<UInt8>): CString {
        \\    let s: CString = CString(p)
        \\    let t: CString = CString(CPointer())
        \\    let _ = (s, t)
        \\    CString(CPointer())
        \\}
    ;
    const f = try db.addWorkspaceFile("/builtin/pointer.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("内建扩展/转换意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);

    const ps = try db.packageState(try db.packageOfFile(f));
    var found_cpointer_extend = false;
    for (ps.extends) |ext| {
        if (ext.target_kind == .builtin and ext.target_kind.builtin == .cpointer) {
            found_cpointer_extend = true;
        }
    }
    try std.testing.expect(found_cpointer_extend);

    const dot_pos = std.mem.indexOf(u8, src, "p.isNull2").?;
    const comps = try db.completionsAt(gpa, f, @intCast(dot_pos + 2));
    defer gpa.free(comps);
    var has_is_null2 = false;
    for (comps) |c| {
        if (std.mem.eql(u8, c.label, "isNull2")) has_is_null2 = true;
    }
    try std.testing.expect(has_is_null2);

    try expectDiagContains(
        \\func badPtrType(): Int64 {
        \\    CPointer<UInt8>()
        \\}
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func badCStringType(p: CPointer<UInt8>): Int64 {
        \\    CString(p)
        \\}
    , "表达式类型与期望类型不兼容");
}

test "接口/父类型与具体类型同签名成员按更派生声明消解" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\interface CollectionLike<T> {
        \\    func isEmpty(): Bool
        \\    func removeIf(predicate: (T) -> Bool): Unit
        \\}
        \\
        \\struct Box<T> <: CollectionLike<T> {
        \\    public func isEmpty(): Bool {
        \\        true
        \\    }
        \\
        \\    public func removeIf(predicate: (T) -> Bool): Unit {
        \\        let _ = predicate
        \\    }
        \\
        \\    public func append(v: T): Unit {
        \\        let _ = v
        \\    }
        \\
        \\    public func append<T2>(v: T2): Unit where T2 <: ToString {
        \\        let _ = v
        \\    }
        \\}
        \\
        \\open class Base {
        \\    public open func render(): String {
        \\        "base"
        \\    }
        \\}
        \\
        \\class Derived <: Base {
        \\    public override func render(): String {
        \\        "derived"
        \\    }
        \\}
        \\
        \\func useBox(b: Box<Int64>, v: Int64): Bool {
        \\    b.removeIf({x => x > 0})
        \\    b.append(v)
        \\    b.isEmpty()
        \\}
        \\
        \\func useDerived(d: Derived): String {
        \\    d.render()
        \\}
    ;
    const f = try db.addWorkspaceFile("/overload/members.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("成员重载合并意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);

    // 调用点必须绑定到具体类型与重写后的实现，而非接口/父类声明
    const box_pos = offsetOf(src, "struct Box<T>");
    const is_empty_decl = offsetOfFrom(src, box_pos, "func isEmpty") + "func ".len;
    const is_empty_call = (try db.symbolAt(f, offsetOf(src, "b.isEmpty()") + 2)).?;
    try std.testing.expectEqual(is_empty_decl, is_empty_call.def_location.?.range.start);

    const remove_if_decl = offsetOfFrom(src, box_pos, "func removeIf") + "func ".len;
    const remove_if_call = (try db.symbolAt(f, offsetOf(src, "b.removeIf") + 2)).?;
    try std.testing.expectEqual(remove_if_decl, remove_if_call.def_location.?.range.start);

    const append_decl = offsetOfFrom(src, box_pos, "func append(v: T)") + "func ".len;
    const append_call = (try db.symbolAt(f, offsetOf(src, "b.append(v)") + 2)).?;
    try std.testing.expectEqual(append_decl, append_call.def_location.?.range.start);

    const render_decl = offsetOf(src, "override func render") + "override func ".len;
    const render_call = (try db.symbolAt(f, offsetOf(src, "d.render()") + 2)).?;
    try std.testing.expectEqual(render_decl, render_call.def_location.?.range.start);

    // 两个互不继承的接口提供同签名默认实现时仍按规范报二义性
    try expectDiagContains(
        \\interface Left {
        \\    func pick(): Int64 {
        \\        1
        \\    }
        \\}
        \\
        \\interface Right {
        \\    func pick(): Int64 {
        \\        2
        \\    }
        \\}
        \\
        \\struct Both <: Left & Right {}
        \\
        \\func useBoth(b: Both): Int64 {
        \\    b.pick()
        \\}
    , "调用命中多个同等具体的重载候选");
}

test "数组字面量按 Array 元素类型参与重载匹配与窄化" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\interface U32Collection<T> {}
        \\
        \\extend<T> Array<T> <: U32Collection<T> {}
        \\
        \\struct SpecialCaseRange {
        \\    SpecialCaseRange(
        \\        var codePoint: UInt32,
        \\        var lower: Array<UInt32>,
        \\        var title: Array<UInt32>
        \\    ) {}
        \\}
        \\
        \\func sumAll(values: Array<UInt32>): UInt32 {
        \\    var sum: UInt32 = 0
        \\    for (v in values) {
        \\        sum = sum + v
        \\    }
        \\    sum
        \\}
        \\
        \\func collectAll(values: U32Collection<UInt32>): Int64 {
        \\    0
        \\}
        \\
        \\func buildRange(): SpecialCaseRange {
        \\    SpecialCaseRange(0x00DF, [0x00DF], [0x0053, 0x0073])
        \\}
        \\
        \\func useSum(): UInt32 {
        \\    sumAll([0x01, 0x02])
        \\}
        \\
        \\func useCollect(c: U32Collection<UInt32>): Int64 {
        \\    collectAll([0x01])
        \\}
    ;
    const f = try db.addWorkspaceFile("/overload/array_lit.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("数组字面量重载匹配意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);

    // 元素类型已定为 Int64 的数组实参不能被 Array<UInt32> 形参误匹配
    try expectDiagContains(
        \\func takeU32(values: Array<UInt32>): Int64 {
        \\    0
        \\}
        \\
        \\func passI64(values: Array<Int64>): Int64 {
        \\    takeU32(values)
        \\}
    , "未找到匹配实参列表的函数重载");

    // 匹配成功后数组字面量元素按目标元素类型 UInt32 重检（超出 UInt32 表示范围的哨兵值报错）
    try expectDiagContains(
        \\struct SpecialCaseRange {
        \\    SpecialCaseRange(var codePoint: UInt32, var lower: Array<UInt32>) {}
        \\}
        \\
        \\func badRange(): SpecialCaseRange {
        \\    SpecialCaseRange(0x00DF, [0x1_0000_0000])
        \\}
    , "整数字面量超出目标整数类型表示范围");
}

test "Database 位置编码转发" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src = "let 中 = \u{1f914}\n";
    const f = try db.addWorkspaceFile("/wide/position.cj", src, .{});

    try std.testing.expectEqual(@as(u32, 10), try db.encodedLineLength(f, .utf16, 0));
    try std.testing.expectEqual(common.EncodedPosition{ .line = 0, .column = 4 }, try db.encodedPositionOf(f, .utf16, 4));
    try std.testing.expectEqual(@as(u32, 4), try db.offsetOfEncoded(f, .utf16, .{ .line = 0, .column = 4 }));
    try std.testing.expectEqual(common.EncodedPosition{ .line = 0, .column = 8 }, try db.encodedPositionOf(f, .utf16, 10));
    try std.testing.expectEqual(common.EncodedPosition{ .line = 0, .column = 10 }, try db.encodedPositionOf(f, .utf16, 14));
}

test "裸 None、一元负号、泛型比较与扩展运算符回归" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\interface EqLike<T> {
        \\    operator func ==(other: T): Bool
        \\}
        \\
        \\interface EquLike<T> <: EqLike<T> {
        \\    operator func !=(other: T): Bool {
        \\        !(this == other)
        \\    }
        \\}
        \\
        \\interface IterLike<E> <: Iterable<E> {
        \\    func iterator(): Unit
        \\}
        \\
        \\extend Int64 <: EquLike<Int64> {
        \\    public operator func ==(other: Int64): Bool {
        \\        true
        \\    }
        \\}
        \\
        \\class Box<T> {
        \\    public var v: T
        \\    public init(v: T) {
        \\        this.v = v
        \\    }
        \\}
        \\
        \\extend<T> Box<T> <: EquLike<Box<T>> where T <: EquLike<T> {
        \\    public operator func ==(other: Box<T>): Bool {
        \\        this.v == other.v
        \\    }
        \\}
        \\
        \\func loop(size: Int64): Unit {
        \\    for (i in 0..size) {
        \\        let _ = i
        \\    }
        \\}
        \\
        \\func iterParam<T>(names: T): Unit where T <: IterLike<Int64> {
        \\    for (name in names) {
        \\        let _ = name
        \\    }
        \\}
        \\
        \\func noneReturn(o: ?Int64): ?Int64 {
        \\    match (o) {
        \\        case Some(v) => Some(v)
        \\        case None => None
        \\    }
        \\}
        \\
        \\func someLet(): ?Int64 {
        \\    let x: ?Int64 = Some(1)
        \\    x
        \\}
        \\
        \\func someRet(): ?Int64 {
        \\    Some(1)
        \\}
        \\
        \\func noneLet(): ?Int64 {
        \\    let x: ?Int64 = None
        \\    x
        \\}
        \\
        \\struct SearchResult<K, V> {
        \\    SearchResult(var key: K, var value: ?V) {}
        \\}
        \\
        \\func makeSearch(): SearchResult<Int64, Int64> {
        \\    SearchResult<Int64, Int64>(1, None)
        \\}
        \\
        \\func negUnsigned(num: UInt64): Int8 {
        \\    Int8(-num)
        \\}
        \\
        \\extend Rune {
        \\    public static func fromUtf8(arr: Array<UInt8>, index: Int64): (Rune, Int64) {
        \\        (r'a', 0)
        \\    }
        \\}
        \\
        \\func useRune(arr: Array<UInt8>): Rune {
        \\    Rune.fromUtf8(arr, 0)[0]
        \\}
        \\
        \\class Foo<T> {
        \\    public init() {}
        \\}
        \\
        \\extend<T> Foo<T> <: EquLike<Foo<T>> where T <: EquLike<T> {
        \\    public operator func ==(other: Foo<T>): Bool {
        \\        true
        \\    }
        \\
        \\    public operator func !=(other: Foo<T>): Bool {
        \\        !(this == other)
        \\    }
        \\}
        \\
        \\extend<T> Array<T> <: EquLike<Array<T>> where T <: EquLike<T> {
        \\    public operator func ==(other: Array<T>): Bool {
        \\        this[0] == other[0]
        \\    }
        \\
        \\    public operator func !=(other: Array<T>): Bool {
        \\        this[0..this.size] == other[0..other.size]
        \\    }
        \\}
        \\
        \\func useArrayEq(a: Array<Int64>, b: Array<Int64>): Bool {
        \\    a == b
        \\}
        \\
        \\struct PairWrapper<A, B> {
        \\    PairWrapper(public var tuple: (A, B)) {}
        \\}
        \\
        \\extend<A, B> PairWrapper<A, B> <: EquLike<PairWrapper<A, B>> where A <: EquLike<A>, B <: EquLike<B> {
        \\    public operator func ==(other: PairWrapper<A, B>): Bool {
        \\        this.tuple == other.tuple
        \\    }
        \\
        \\    public operator func !=(other: PairWrapper<A, B>): Bool {
        \\        this.tuple != other.tuple
        \\    }
        \\}
        \\
        \\extend<T> Array<T> where T <: EquLike<T> {
        \\    func minValue() {
        \\        var result = this[0]
        \\        for (e in this) {
        \\            if (e == result) {
        \\                result = e
        \\            }
        \\        }
        \\        result
        \\    }
        \\}
        \\
        \\func compareMin(dg: Int64, dn: Int64, rt: Int64): Bool {
        \\    let values: Array<Int64> = [dn, rt]
        \\    dg <= values.minValue()
        \\}
        \\
        \\func compareParam<T>(a: T, b: T): Bool where T <: EquLike<T> {
        \\    a != b
        \\}
    ;
    const f = try db.addWorkspaceFile("/regression/types.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("类型系统回归意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "源码 std.core 直接 prim 扩展在其他包可见" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\
        \\public interface Any {}
        \\public open class Object <: Any {}
        \\public interface ToString {}
        \\public struct String <: ToString {}
        \\public struct Array<T> {}
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
        \\public interface Iterable<E> {}
        \\public struct Range<T> <: Iterable<T> {}
        \\public open class Exception <: ToString {}
        \\public open class Error <: ToString {}
        \\
        \\extend Int64 {
        \\    public static func twice(v: Int64): Int64 {
        \\        v * 2
        \\    }
        \\}
        \\
        \\extend Rune {
        \\    public static func fromUtf8(arr: Array<UInt8>, index: Int64): (Rune, Int64) {
        \\        (r'a', 0)
        \\    }
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const s_std = try db.strings.intern("std");
    const s_core = try db.strings.intern("core");
    const core_pkg = try db.pkg_interner.internPackage(null, &.{ s_std, s_core });
    _ = try db.packageState(core_pkg);

    const app_src =
        \\package app
        \\
        \\public func useTwice(v: Int64): Int64 {
        \\    Int64.twice(v)
        \\}
        \\
        \\public func useRune(arr: Array<UInt8>): Rune {
        \\    Rune.fromUtf8(arr, 0)[0]
        \\}
        \\
        \\public func loop(size: Int64): Unit {
        \\    for (i in 0..size) {
        \\        let _ = i
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/core_ext/app.cj", app_src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("std.core 直接扩展意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "同目标多个 extend 的成员在类型体内支持无限定访问" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\class Counter {
        \\    var value: Int64 = 0
        \\    init() {}
        \\}
        \\
        \\extend Counter {
        \\    func bump(): Int64 {
        \\        value = value + 1
        \\        value
        \\    }
        \\}
        \\
        \\extend Counter {
        \\    func bumpTwice(): Int64 {
        \\        bump()
        \\        bump()
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/extend_sibling/counter.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("同目标 extend 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "When 顶层同名函数按目标 OS 二选一且重复定义诊断为 0" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os == "Linux"]
        \\public func hostKind(): String {
        \\    "linux"
        \\}
        \\
        \\@When[os == "Windows"]
        \\public func hostKind(): String {
        \\    "windows"
        \\}
    ;

    var db_linux = try Database.init(gpa, .{});
    defer db_linux.deinit();
    const f_linux = try db_linux.addWorkspaceFile("/when_top/linux.cj", src, .{});
    const ps_linux = try db_linux.packageState(try db_linux.packageOfFile(f_linux));
    try std.testing.expectEqual(@as(usize, 1), ps_linux.file_defs.get(f_linux).?.len);
    const s_host = try db_linux.strings.intern("hostKind");
    const linux_exports = ps_linux.lookupTop(s_host);
    try std.testing.expectEqual(@as(usize, 1), linux_exports.len);
    const linux_export_entry = try db_linux.getDef(linux_exports[0].def);
    try std.testing.expectEqual(@as(u32, 0), linux_export_entry.origin.?.top_item.item.index());
    const linux_diags = try db_linux.allDiagnostics(gpa, f_linux);
    defer gpa.free(linux_diags);
    for (linux_diags) |d| {
        std.debug.print("Linux @When 顶层函数意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), linux_diags.len);

    var db_windows = try Database.init(gpa, .{ .target = .{ .os = .windows } });
    defer db_windows.deinit();
    const f_windows = try db_windows.addWorkspaceFile("/when_top/windows.cj", src, .{});
    const ps_windows = try db_windows.packageState(try db_windows.packageOfFile(f_windows));
    try std.testing.expectEqual(@as(usize, 1), ps_windows.file_defs.get(f_windows).?.len);
    const s_host_win = try db_windows.strings.intern("hostKind");
    const windows_exports = ps_windows.lookupTop(s_host_win);
    try std.testing.expectEqual(@as(usize, 1), windows_exports.len);
    const windows_export_entry = try db_windows.getDef(windows_exports[0].def);
    try std.testing.expectEqual(@as(u32, 1), windows_export_entry.origin.?.top_item.item.index());
    const windows_diags = try db_windows.allDiagnostics(gpa, f_windows);
    defer gpa.free(windows_diags);
    for (windows_diags) |d| {
        std.debug.print("Windows @When 顶层函数意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), windows_diags.len);
}

test "When 同名成员按 OS 过滤且 member_idx 保留原 HIR 下标" {
    const gpa = std.testing.allocator;
    const src =
        \\public class HostName {
        \\    @When[os == "Linux"]
        \\    public func kind(): String {
        \\        "linux"
        \\    }
        \\
        \\    @When[os == "Windows"]
        \\    public func kind(): String {
        \\        "windows"
        \\    }
        \\}
    ;

    var db_linux = try Database.init(gpa, .{});
    defer db_linux.deinit();
    const f_linux = try db_linux.addWorkspaceFile("/when_member/linux.cj", src, .{});
    const ps_linux = try db_linux.packageState(try db_linux.packageOfFile(f_linux));
    const s_class = try db_linux.strings.intern("HostName");
    const class_def = ps_linux.lookupTop(s_class)[0].def;
    const class_entry = try db_linux.getDef(class_def);
    try std.testing.expectEqual(@as(usize, 1), class_entry.members.len);
    const linux_member = try db_linux.getDef(class_entry.members[0]);
    try std.testing.expectEqual(@as(u32, 0), linux_member.origin.?.member.member_idx);
    const linux_diags = try db_linux.allDiagnostics(gpa, f_linux);
    defer gpa.free(linux_diags);
    try std.testing.expectEqual(@as(usize, 0), linux_diags.len);

    var db_windows = try Database.init(gpa, .{ .target = .{ .os = .windows } });
    defer db_windows.deinit();
    const f_windows = try db_windows.addWorkspaceFile("/when_member/windows.cj", src, .{});
    const ps_windows = try db_windows.packageState(try db_windows.packageOfFile(f_windows));
    const s_class_win = try db_windows.strings.intern("HostName");
    const class_def_win = ps_windows.lookupTop(s_class_win)[0].def;
    const class_entry_win = try db_windows.getDef(class_def_win);
    try std.testing.expectEqual(@as(usize, 1), class_entry_win.members.len);
    const windows_member = try db_windows.getDef(class_entry_win.members[0]);
    try std.testing.expectEqual(@as(u32, 1), windows_member.origin.?.member.member_idx);
    const windows_diags = try db_windows.allDiagnostics(gpa, f_windows);
    defer gpa.free(windows_diags);
    try std.testing.expectEqual(@as(usize, 0), windows_diags.len);
}

test "When 标注 import 按条件生效、逻辑组合求值" {
    const gpa = std.testing.allocator;
    const lib_src =
        \\package demo.whenlib
        \\
        \\public func ping(): Int64 {
        \\    1
        \\}
        \\
        \\public func pong(): Int64 {
        \\    2
        \\}
    ;
    const user_src =
        \\package whenuser
        \\
        \\@When[backend == "cjnative" && (os == "Windows" || os == "Linux")]
        \\import demo.whenlib.ping
        \\
        \\@When[os == "Linux"]
        \\import demo.whenlib.pong
        \\
        \\public func usePing(): Int64 {
        \\    ping()
        \\}
    ;

    var db_linux = try Database.init(gpa, .{});
    defer db_linux.deinit();
    _ = try db_linux.addWorkspaceFile("/when_import/lib.cj", lib_src, .{});
    const f_user = try db_linux.addWorkspaceFile("/when_import/main.cj", user_src, .{});
    const s_ping = try db_linux.strings.intern("ping");
    const s_pong = try db_linux.strings.intern("pong");
    const linux_rd = try db_linux.resolve(f_user);
    try std.testing.expect(linux_rd.explicit_imports.get(s_ping) != null);
    try std.testing.expect(linux_rd.explicit_imports.get(s_pong) != null);
    const linux_diags = try db_linux.allDiagnostics(gpa, f_user);
    defer gpa.free(linux_diags);
    for (linux_diags) |d| {
        std.debug.print("活跃 @When import 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), linux_diags.len);

    var db_windows = try Database.init(gpa, .{ .target = .{ .os = .windows } });
    defer db_windows.deinit();
    _ = try db_windows.addWorkspaceFile("/when_import/lib.cj", lib_src, .{});
    const f_user_win = try db_windows.addWorkspaceFile("/when_import/main.cj", user_src, .{});
    const s_ping_win = try db_windows.strings.intern("ping");
    const s_pong_win = try db_windows.strings.intern("pong");
    const windows_rd = try db_windows.resolve(f_user_win);
    try std.testing.expect(windows_rd.explicit_imports.get(s_ping_win) != null);
    try std.testing.expect(windows_rd.explicit_imports.get(s_pong_win) == null);
    try std.testing.expectEqual(@as(usize, 0), windows_rd.diagnostics.len);
}

test "When 非活跃分支函数体未定义标识符不产生诊断" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os == "Windows"]
        \\public func windowsOnly(): Int64 {
        \\    missingIdentifier + 1
        \\}
        \\
        \\@When[os != "Windows"]
        \\public func portable(): Int64 {
        \\    1
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_body/no_diag.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("非活跃 @When 分支意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "When 未知自定义条件键按 false 求值不报错且声明被过滤" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[arch == "aarch64"]
        \\public func armOnly(): Int64 {
        \\    1
        \\}
        \\
        \\@When[unknownKey == "value"]
        \\public func unknownCondition(): Int64 {
        \\    2
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_unknown/unknown.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    const s_arm = try db.strings.intern("armOnly");
    const s_unknown = try db.strings.intern("unknownCondition");
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(s_arm).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(s_unknown).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var unknown_diags: usize = 0;
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, "unknownKey") != null) unknown_diags += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), unknown_diags);
}

test "When 内置取值非法产生 error 诊断且声明被过滤" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os == "Plan9"]
        \\public func badOs(): Int64 {
        \\    1
        \\}
        \\
        \\@When[os != "Plan9"]
        \\public func badOsNe(): Int64 {
        \\    2
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_os_value/bad.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("badOs")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("badOsNe")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var value_errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, "Plan9") != null) value_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), value_errors);
}

test "When debug 与 test 条件按配置求值" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[debug]
        \\public func debugOnly(): Int64 {
        \\    1
        \\}
        \\
        \\@When[!debug]
        \\public func releaseOnly(): Int64 {
        \\    2
        \\}
        \\
        \\@When[test]
        \\public func testOnly(): Int64 {
        \\    3
        \\}
        \\
        \\@When[!test]
        \\public func normalOnly(): Int64 {
        \\    4
        \\}
    ;
    var db = try Database.init(gpa, .{ .when = .{ .default = .{ .debug = true } } });
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_debug/debug.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("debugOnly")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("releaseOnly")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("testOnly")).len);
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("normalOnly")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "When cjc_version 按版本比较求值" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[cjc_version >= "0.0.1"]
        \\public func geVersion(): Int64 {
        \\    1
        \\}
        \\
        \\@When[cjc_version > "0.0.1"]
        \\public func gtVersion(): Int64 {
        \\    2
        \\}
        \\
        \\@When[cjc_version == "0.0.01"]
        \\public func eqVersion(): Int64 {
        \\    3
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_version/version.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("geVersion")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("gtVersion")).len);
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("eqVersion")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "When 自定义条件键按配置求值并对可能取值外取值告警" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[platform == "dsp"]
        \\public func onDsp(): Int64 {
        \\    1
        \\}
        \\
        \\@When[platform == "cpu"]
        \\public func onCpu(): Int64 {
        \\    2
        \\}
    ;
    const config: DatabaseConfig = .{ .when = .{ .default = .{ .custom = &.{
        .{ .name = "platform", .possible_values = &.{ "dsp", "gpu" }, .value = "dsp" },
    } } } };
    var db = try Database.init(gpa, config);
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_custom/custom.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("onDsp")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("onCpu")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var warnings: usize = 0;
    for (diags) |d| {
        if (d.severity == .warning and std.mem.indexOf(u8, d.message, "cpu") != null) warnings += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), warnings);
}

test "When 逐文件配置覆盖默认取值" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os == "Windows"]
        \\public func winOnly(): Int64 {
        \\    1
        \\}
    ;
    const config: DatabaseConfig = .{ .when = .{ .files = &.{
        .{ .path = "/when_file/win.cj", .values = .{ .os = "Windows" } },
    } } };
    var db = try Database.init(gpa, config);
    defer db.deinit();
    const f_win = try db.addWorkspaceFile("/when_file/win.cj", src, .{});
    const ps_win = try db.packageState(try db.packageOfFile(f_win));
    const win_defs = ps_win.file_defs.get(f_win);
    try std.testing.expectEqual(@as(usize, 1), if (win_defs) |defs| defs.len else 0);
    const diags_win = try db.allDiagnostics(gpa, f_win);
    defer gpa.free(diags_win);
    try std.testing.expectEqual(@as(usize, 0), diags_win.len);

    const f_linux = try db.addWorkspaceFile("/when_file/linux.cj", src, .{});
    const ps_linux = try db.packageState(try db.packageOfFile(f_linux));
    const linux_defs = ps_linux.file_defs.get(f_linux);
    try std.testing.expectEqual(@as(usize, 0), if (linux_defs) |defs| defs.len else 0);
    const diags_linux = try db.allDiagnostics(gpa, f_linux);
    defer gpa.free(diags_linux);
    try std.testing.expectEqual(@as(usize, 0), diags_linux.len);
}

test "When 配置取值非法产生 error 诊断" {
    const gpa = std.testing.allocator;
    const src =
        \\public func plain(): Int64 {
        \\    1
        \\}
    ;
    const config: DatabaseConfig = .{ .when = .{ .default = .{ .os = "Plan9", .cjc_version = "1.0" } } };
    var db = try Database.init(gpa, config);
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_bad_config/bad.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var os_errors: usize = 0;
    var version_errors: usize = 0;
    for (diags) |d| {
        if (d.severity != .err) continue;
        if (std.mem.indexOf(u8, d.message, "Plan9") != null) os_errors += 1;
        if (std.mem.indexOf(u8, d.message, "1.0") != null) version_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), os_errors);
    try std.testing.expectEqual(@as(usize, 1), version_errors);
}

test "When 过滤块内局部声明" {
    const gpa = std.testing.allocator;
    const src =
        \\main(): Int64 {
        \\    @When[os == "Linux"]
        \\    let a = 1
        \\    @When[os == "Windows"]
        \\    let b = 2
        \\    return a
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_stmt/stmt.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("局部声明 @When 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "When 过滤函数形参" {
    const gpa = std.testing.allocator;
    const src =
        \\func pick(@When[os == "Linux"] x: Int64, @When[os == "Windows"] y: Int64): Int64 {
        \\    x
        \\}
        \\
        \\main(): Int64 {
        \\    pick(1)
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_param/param.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("形参 @When 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "When 重复注解产生 error 诊断" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os == "Linux"]
        \\@When[arch == "x86_64"]
        \\public func twice(): Int64 {
        \\    1
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_dup/dup.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var duplicate_errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, "重复的注解") != null) duplicate_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), duplicate_errors);
}

test "When 条件表达式非法产生诊断且被过滤" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os]
        \\public func bareKey(): Int64 {
        \\    1
        \\}
        \\
        \\@When["Linux"]
        \\public func bareString(): Int64 {
        \\    2
        \\}
        \\
        \\@When
        \\public func noCondition(): Int64 {
        \\    3
        \\}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_bad_expr/bad.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("bareKey")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("bareString")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("noCondition")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var condition_errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err) condition_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), condition_errors);
}

test "When 宏调用输入中的 @When 不求值且保留声明" {
    const gpa = std.testing.allocator;
    const src =
        \\@Derive[ToString]
        \\@When[os == "Windows"]
        \\public class MacroWrapped {}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_macro/input.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    // 输入里的 `@When` 在编译器条件编译阶段被 `SKIP_CHILDREN` 跳过，既不求值也不删除声明。
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("MacroWrapped")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    // 未接入 provider：宏名解析失败一条 error，展开侧一条 info；`@When` 本身不产生任何诊断。
    try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "宏展开产物中的 @When 不会被求值"));
    try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "找不到宏定义"));
    try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "未接入宏展开提供方，宏调用保持未展开"));
    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "When 宏展开产物中的 @When 报告 error 且保留声明" {
    const gpa = std.testing.allocator;
    var product_provider = FixedProductProvider{
        .product_text =
        \\@When[os == "Windows"]
        \\public class ProductWhen {}
        ,
    };
    var db = try Database.init(gpa, .{ .macro = product_provider.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/when_macro_product/macros.cj",
        "macro package demo.when\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile(
        "/when_macro_product/caller.cj",
        "package whenprod\n\nimport demo.when.*\n\n@Derive\npublic class Base {}\n",
        .{},
    );

    const ps = try db.packageState(try db.packageOfFile(caller));
    // 产物声明保留：编译器对产物里的 `@When` 只发诊断，不删除声明
    // （`src/Macro/MacroExpansion.cpp:116-128`）；调用点声明被产物整体替换。
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("ProductWhen")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("Base")).len);

    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var when_errors: usize = 0;
    var errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err) errors += 1;
        if (std.mem.indexOf(u8, d.message, "宏展开产物中的 @When 不会被求值") == null) continue;
        try std.testing.expectEqual(common.Severity.err, d.severity);
        when_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), when_errors);
    try std.testing.expectEqual(@as(usize, 1), errors);
}

test "When 复制到合成源后仍按调用点条件过滤" {
    const gpa = std.testing.allocator;
    var product_provider = FixedProductProvider{
        .product_text = "public func g(): Int64 { 2 }",
    };
    var db = try Database.init(gpa, .{ .macro = product_provider.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/when_copied/macros.cj",
        "macro package demo.when\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile(
        "/when_copied/caller.cj",
        "package whencopied\n\nimport demo.when.*\n\n" ++
            "public class C {\n" ++
            "    @When[os == \"Windows\"]\n" ++
            "    public func f(): Int64 { 1 }\n\n" ++
            "    @Derive\n" ++
            "    public func g(): Int64 { 2 }\n" ++
            "}\n",
        .{},
    );

    const ps = try db.packageState(try db.packageOfFile(caller));
    const class_def = ps.lookupTop(try db.strings.intern("C"))[0].def;
    const class_entry = try db.getDef(class_def);
    // 合成源里从调用点复制来的 `f` 仍按调用点条件过滤，产物成员 `g` 正常登记。
    try std.testing.expectEqual(@as(usize, 1), class_entry.members.len);
    const member = try db.getDef(class_entry.members[0]);
    try std.testing.expectEqualStrings("g", db.strings.get(member.name));

    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "宏展开产物中的 @When 不会被求值"));
}

test "点分路径 @core.When 按宏调用处理，不参与条件编译" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package whenqualified
        \\
        \\@core.When[false]
        \\public class C {}
        \\
    ;
    const f = try db.addWorkspaceFile("/when_qualified/c.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    // `@core.When` 是宏调用：声明不被条件编译过滤。
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("C")).len);

    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "找不到宏定义"));
    for (diags) |d| {
        try std.testing.expect(std.mem.indexOf(u8, d.message, "条件编译") == null);
    }
}

test "When 位于宏调用之前的条件正常求值" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os == "Linux"]
        \\@Derive[ToString]
        \\public class MacroKept {}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_macro/before.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("MacroKept")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    // 本测试关注 `@When` 求值；宏相关诊断只按严重级别与条数断言，不按文案过滤。
    // 未接入 provider：宏名解析失败一条 error，展开侧一条 info。
    var not_found_errors: usize = 0;
    var unsupported_infos: usize = 0;
    for (diags) |d| {
        if (d.severity == .err and std.mem.eql(u8, d.message, "找不到宏定义")) not_found_errors += 1;
        if (d.severity == .info and std.mem.eql(u8, d.message, "未接入宏展开提供方，宏调用保持未展开")) unsupported_infos += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), not_found_errors);
    try std.testing.expectEqual(@as(usize, 1), unsupported_infos);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "When 位于宏调用之前的非活跃条件过滤整个宏调用项" {
    const gpa = std.testing.allocator;
    const src =
        \\@When[os == "Windows"]
        \\@Derive[ToString]
        \\public class MacroHidden {}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_macro/before_hidden.cj", src, .{});
    const ps = try db.packageState(try db.packageOfFile(f));
    // 宏调用项自身的注解由条件编译求值（编译器对 `MACRO_EXPAND_DECL` 节点本身求值，只对子树
    // `SKIP_CHILDREN`），非活跃时整个宏调用项被过滤。
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("MacroHidden")).len);
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "宏展开产物中的 @When 不会被求值"));
}

test "When 注解变更触发包结构重建" {
    const gpa = std.testing.allocator;
    const src = "@When[os == \"Linux\"]\npublic func whenFingerprint(): Int64 {\n    1\n}\n";
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/when_fingerprint/fp.cj", src, .{});
    const ps_before = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 1), ps_before.lookupTop(try db.strings.intern("whenFingerprint")).len);

    const start = std.mem.indexOf(u8, src, "Linux").?;
    try db.updateFile(f, &.{.{
        .range = .{ .start = @intCast(start), .end = @intCast(start + "Linux".len) },
        .new_text = "macOS",
    }});
    const ps_after = try db.packageState(try db.packageOfFile(f));
    try std.testing.expectEqual(@as(usize, 0), ps_after.lookupTop(try db.strings.intern("whenFingerprint")).len);
}

test "extend 成员有效可见性按目标类型封顶并用于跨包访问检查" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const lib_src =
        \\package demo.vis
        \\
        \\abstract class SecretKey {}
        \\class TypedKey <: SecretKey {}
        \\extend SecretKey {
        \\    public static func create(): SecretKey {
        \\        TypedKey()
        \\    }
        \\}
    ;
    const lib_file = try db.addWorkspaceFile("/vis_t/lib.cj", lib_src, .{});
    const lib_pkg = try db.packageOfFile(lib_file);
    const ps_lib = try db.packageState(lib_pkg);

    const other_src =
        \\package demo.other
        \\public func noop() {}
    ;
    const other_file = try db.addWorkspaceFile("/vis_t/other.cj", other_src, .{});
    const other_pkg = try db.packageOfFile(other_file);
    const ps_other = try db.packageState(other_pkg);

    const s_secret = try db.strings.intern("SecretKey");
    const secret_def = ps_lib.lookupTop(s_secret)[0].def;
    const s_create = try db.strings.intern("create");
    var create_def: ?DefId = null;
    for (ps_lib.extends) |ext| {
        if (ext.target_kind != .nominal) continue;
        if (!DefId.eql(ext.target_kind.nominal, secret_def)) continue;
        const ext_entry = try db.getDef(ext.def);
        for (ext_entry.members) |m| {
            if ((try db.getDef(m)).name == s_create) create_def = m;
        }
    }
    const create = create_def.?;
    const create_entry = try db.getDef(create);
    try std.testing.expectEqual(Visibility.public, create_entry.declared_vis);
    try std.testing.expectEqual(Visibility.internal, create_entry.effective_vis);

    const same_ctx: AccessContext = .{
        .module_id = ps_lib.module_id,
        .pkg_id = lib_pkg,
        .file_id = lib_file,
    };
    const other_ctx: AccessContext = .{
        .module_id = ps_other.module_id,
        .pkg_id = other_pkg,
        .file_id = other_file,
    };
    try std.testing.expect(try access.checkAccess(&db, create, same_ctx));
    try std.testing.expect(!try access.checkAccess(&db, create, other_ctx));

    // 公开签名引用 internal 目标类型的 extend 成员不产生暴露诊断。
    const create_sig = try db.callableHeaderSig(.{ .def = create });
    try std.testing.expectEqual(@as(?DefId, null), try access.checkVisibilityExposure(&db, create, create_sig.explicit_ret.?));
    const diags = try db.allDiagnostics(gpa, lib_file);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("extend 可见性意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "类型形参上界、父接口与泛型基类字段具体化的枚举模式匹配" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.pattern
        \\
        \\interface Part {}
        \\
        \\enum Color <: Part {
        \\    | Red
        \\    | Green(Int64)
        \\
        \\    func code(): Int64 {
        \\        match (this) {
        \\            case Green(n) => n
        \\            case Red => 0
        \\        }
        \\    }
        \\}
        \\
        \\func describe<T>(value: T): Int64 where T <: Part {
        \\    match (value) {
        \\        case _ => 0
        \\    }
        \\}
        \\
        \\open class Holder<T> {
        \\    let payload: T
        \\    init(payload: T) {
        \\        this.payload = payload
        \\    }
        \\}
        \\
        \\class ColorHolder <: Holder<Color> {
        \\    init(payload: Color) {
        \\        super(payload)
        \\    }
        \\
        \\    func extract(): Int64 {
        \\        match (payload) {
        \\            case Green(n) => n
        \\            case Red => 0
        \\        }
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/pattern/enum.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("枚举模式意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "父类型 extend、prim 同目标 extend 与类型形参限定符调用" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.ext
        \\
        \\interface Base {
        \\    func base(): Int64
        \\}
        \\
        \\open class Parent <: Base {
        \\    public func base(): Int64 { 1 }
        \\}
        \\
        \\extend Parent {
        \\    func parentExt(): Int64 { 2 }
        \\}
        \\
        \\class Child <: Parent {
        \\    public func use(): Int64 { parentExt() }
        \\}
        \\
        \\interface Wrap<T> {
        \\    func wrapShl(y: UInt64): T
        \\}
        \\
        \\extend Int8 <: Wrap<Int8> {
        \\    public func wrapShl(y: UInt64): Int8 { 0 }
        \\}
        \\
        \\extend Int8 {
        \\    func useSibling(y: UInt64): Int8 { wrapShl(y) }
        \\}
        \\
        \\func primUse(): Int8 { Int8(1).useSibling(2) }
    ;
    const f = try db.addWorkspaceFile("/extend_lookup/members.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("扩展继承查找意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "类型形参静态限定符与显式导入枚举构造器" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const color_src =
        \\package demo.color
        \\
        \\public enum Color {
        \\    | RED
        \\    | GREEN
        \\}
    ;
    const lib_src =
        \\package demo.lib
        \\
        \\public interface Parsable<T> {
        \\    static func fromFloat64(x: Float64): T
        \\}
        \\
        \\public class Num <: Parsable<Num> {
        \\    public init() {}
        \\    public static func fromFloat64(x: Float64): Num { Num() }
        \\}
        \\
        \\public func parse<T>(x: Float64): T where T <: Parsable<T> {
        \\    T.fromFloat64(x)
        \\}
        \\
        \\public class Iter<T> {
        \\    public init() {}
        \\    public func map<R>(f: (T) -> R): Iter<R> { Iter<R>() }
        \\}
        \\
        \\public func useMap(it: Iter<Int64>): Iter<String> {
        \\    it.map<String> { _ => "v" }
        \\}
    ;
    const use_src =
        \\package demo.use
        \\
        \\import demo.color.Color as C
        \\import demo.lib.*
        \\
        \\func pick(): C { RED }
        \\
        \\func run(): Int64 {
        \\    let n = parse<Num>(1.0)
        \\    let it = useMap(Iter<Int64>())
        \\    1
        \\}
    ;
    _ = try db.addWorkspaceFile("/typequal/color.cj", color_src, .{});
    _ = try db.addWorkspaceFile("/typequal/lib.cj", lib_src, .{});
    const f = try db.addWorkspaceFile("/typequal/use.cj", use_src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("类型形参/枚举导入意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "Rune 到 UInt8、Float16 字面量、Int64 比较与 CPointer 类型别名构造" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.literal
        \\
        \\let ascii: UInt8 = 'A'
        \\let half: Float16 = 0.0
        \\
        \\type Ptr = CPointer<Int64>
        \\
        \\func makePtr(): Ptr {
        \\    Ptr()
        \\}
        \\
        \\func nonNegative(idx: Int64): Bool {
        \\    idx >= 0
        \\}
    ;
    const f = try db.addWorkspaceFile("/literal/infer.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("字面量/别名意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "单字符字符串字面量可初始化 Rune、Byte 与 String" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\let ascii: UInt8 = 'A'
        \\let lineBreak: Rune = '\n'
        \\let text: String = 'A'
        \\var byte: UInt8 = 0
        \\
        \\func assignByte(): Unit {
        \\    byte = 'B'
        \\}
        \\
        \\func classify(r: Rune): Int64 {
        \\    match (r) {
        \\        case 'A' => 1
        \\        case _ => 0
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/literal/char_ok.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("单字符字符串字面量意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "rune 字面量与不匹配目标类型不接受单字符字符串字面量" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\func takeU8(x: UInt8): Unit {}
        \\
        \\func bad(): Unit {
        \\    let a: UInt8 = r'A'
        \\    let b: Int64 = 'A'
        \\    let c: Rune = 'ab'
        \\    takeU8('A')
        \\}
    ;
    const f = try db.addWorkspaceFile("/literal/char_bad.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err) errors += 1;
    }
    try std.testing.expect(errors >= 4);
}

test "未初始化 let 只允许初始化一次且分支合流正确" {
    const gpa = std.testing.allocator;

    const dup_src =
        \\func dup(): Unit {
        \\    let a: String
        \\    a = "1"
        \\    a = "2"
        \\}
    ;
    var db_dup = try Database.init(gpa, .{});
    defer db_dup.deinit();
    const f_dup = try db_dup.addWorkspaceFile("/let/dup.cj", dup_src, .{});
    const diags_dup = try db_dup.allDiagnostics(gpa, f_dup);
    defer gpa.free(diags_dup);
    var dup_errors: usize = 0;
    for (diags_dup) |d| {
        if (d.severity == .err) dup_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), dup_errors);

    const branch_src =
        \\func branches(c: Bool): Unit {
        \\    let a: String
        \\    if (c) {
        \\        a = "1"
        \\    } else {
        \\        a = "2"
        \\    }
        \\    let b: String
        \\    if (c) {
        \\        b = "1"
        \\    }
        \\    b = "2"
        \\    let d: String
        \\    while (c) {
        \\        d = "1"
        \\    }
        \\}
    ;
    var db_branch = try Database.init(gpa, .{});
    defer db_branch.deinit();
    const f_branch = try db_branch.addWorkspaceFile("/let/branch.cj", branch_src, .{});
    const diags_branch = try db_branch.allDiagnostics(gpa, f_branch);
    defer gpa.free(diags_branch);
    var branch_errors: usize = 0;
    for (diags_branch) |d| {
        if (d.severity == .err) branch_errors += 1;
    }
    // 仅 while 循环体内对未初始化 let 的赋值（第二次迭代）产生错误，分支合流不误报。
    try std.testing.expectEqual(@as(usize, 1), branch_errors);
}

test "尾随闭包在匹配期淘汰非函数类型形参候选" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\class Lazy {
        \\    init(value: Int64) {}
        \\    init(fun: () -> Int64) {}
        \\}
        \\
        \\class Strict {
        \\    init(value: Int64) {}
        \\}
        \\
        \\func makeLazy(): Lazy {
        \\    Lazy { => 1 }
        \\}
        \\
        \\func makeStrict(): Strict {
        \\    Strict { => 1 }
        \\}
    ;
    const f = try db.addWorkspaceFile("/overload/trailing.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var trailing_errors: usize = 0;
    for (diags) |d| {
        // 只有 `Strict { ... }` 没有函数类型候选，应当报错；`Lazy` 只能命中函数类型构造器。
        if (d.severity == .err) trailing_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), trailing_errors);
}

test "RawArray 构造器在 opencj 全局嵌入 API 下支持空、repeat、位置与集合形式" {
    const src =
        \\package demo.rawarray
        \\
        \\func empty(): RawArray<Int64> {
        \\    RawArray<Int64>()
        \\}
        \\
        \\func repeatValue(): RawArray<Int64> {
        \\    RawArray<Int64>(3, repeat: 0)
        \\}
        \\
        \\func positionalLambda(): RawArray<Int64> {
        \\    RawArray<Int64>(3, { i => i })
        \\}
        \\
        \\func fromArray(): RawArray<Int64> {
        \\    RawArray([1, 2, 3])
        \\}
        \\
        \\func emptyFromExpected(): RawArray<Int64> {
        \\    let a: RawArray<Int64> = RawArray()
        \\    a
        \\}
        \\
        \\func repeatFromExpected(): RawArray<Int64> {
        \\    let a: RawArray<Int64> = RawArray(3, repeat: 0)
        \\    a
        \\}
    ;
    try expectNoDiagsWithFeatures(src, "opencj/global_embed_api");
}

test "内建构造调用在实参位置按形参补全元素类型并逐元素窄化" {
    const src =
        \\package demo.rawarray_arg
        \\
        \\func take(x: RawArray<Int64>): Unit {}
        \\func takeU8(x: RawArray<UInt8>): Unit {}
        \\
        \\func callEmpty(): Unit {
        \\    take(RawArray())
        \\}
        \\
        \\func callRepeat(): Unit {
        \\    take(RawArray(3, repeat: 0))
        \\}
        \\
        \\func callCollection(): Unit {
        \\    take(RawArray([1, 2, 3]))
        \\}
        \\
        \\func callNarrow(): Unit {
        \\    takeU8(RawArray<UInt8>([1, 2, 3]))
        \\}
    ;
    try expectNoDiagsWithFeatures(src, "opencj/global_embed_api");
}

test "RawArray 构造器拒绝多余实参、未知命名实参与多余类型实参" {
    try expectDiagContainsWithFeatures(
        \\func f(): Unit {
        \\    let _ = RawArray<Int64>(3, 0, 1)
        \\}
    , "实参个数不合法", "opencj/global_embed_api");
    try expectDiagContainsWithFeatures(
        \\func f(): Unit {
        \\    let _ = RawArray<Int64>(3, initElement: { i => i })
        \\}
    , "第二个实参必须使用命名参数 repeat", "opencj/global_embed_api");
    try expectDiagContainsWithFeatures(
        \\func f(): Unit {
        \\    let _ = RawArray<Int64>(3, 0)
        \\}
    , "第二个位置实参必须为初始化函数", "opencj/global_embed_api");
    try expectDiagContainsWithFeatures(
        \\func f(): Unit {
        \\    let _ = RawArray<Int64, Int64>()
        \\}
    , "最多提供 1 个类型实参", "opencj/global_embed_api");
}

test "RawArray 默认仅在 std.core 可见" {
    try expectDiagContains(
        \\func f(): RawArray<Int64> {
        \\    RawArray<Int64>()
        \\}
    , "未找到指定的类型名称");
}

test "VArray 构造器只接受一个位置初始化函数或命名 repeat" {
    const src =
        \\func initFn(): VArray<Int64, $3> {
        \\    VArray<Int64, $3>({ i => i })
        \\}
        \\
        \\func repeatValue(): VArray<Int64, $3> {
        \\    VArray<Int64, $3>(repeat: 0)
        \\}
        \\
        \\func fromLiteral(): VArray<Int64, $3> {
        \\    let a: VArray<Int64, $3> = [1, 2, 3]
        \\    a
        \\}
        \\
        \\func ctypeElements(p: VArray<CPointer<Int64>, $3>, s: VArray<CString, $3>): Unit {
        \\    let _ = (p, s)
        \\}
    ;
    try expectNoDiagsWithFeatures(src, "");
}

test "VArray 构造器拒绝零实参、零值实参、item 命名实参与引用元素" {
    try expectDiagContains(
        \\func f(): VArray<Int64, $3> {
        \\    VArray<Int64, $3>()
        \\}
    , "只接受一个实参");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = VArray<Int64, $3>(0)
        \\}
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = VArray<Int64, $3>(item: 0)
        \\}
    , "只接受命名实参 repeat");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = VArray<Int64, $3>({ i => i }, { i => i })
        \\}
    , "只接受一个实参");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _: VArray<String, $3> = VArray<String, $3>(repeat: "a")
        \\}
    , "VArray 元素类型不能包含引用类型");
    try expectDiagContains(
        \\struct Holder {
        \\    Holder(let text: String) {}
        \\}
        \\func f(): Unit {
        \\    let _: VArray<Holder, $3> = VArray<Holder, $3>(repeat: Holder("a"))
        \\}
    , "VArray 元素类型不能包含引用类型");
}

test "CPointer、CFunc 与 CString 构造与类型实参约束" {
    const src =
        \\func nullPtr(): CPointer<Int64> {
        \\    CPointer<Int64>()
        \\}
        \\
        \\func castPtr(p: CPointer<UInt8>): CPointer<Int64> {
        \\    CPointer<Int64>(p)
        \\}
        \\
        \\func fromCFunc(p: CPointer<UInt8>): CPointer<Int64> {
        \\    CPointer<Int64>(CFunc<() -> Unit>(p))
        \\}
        \\
        \\func floatPtr(): CPointer<Float32> {
        \\    CPointer<Float32>()
        \\}
        \\
        \\func cstring(p: CPointer<UInt8>): CString {
        \\    CString(cString: p)
        \\}
    ;
    try expectNoDiagsWithFeatures(src, "");
}

test "CPointer 拒绝非 CType 与 Float16 元素" {
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = CPointer<String>()
        \\}
    , "CPointer 的元素类型必须满足 CType");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = CPointer<Float16>()
        \\}
    , "CPointer 的元素类型必须满足 CType");
    try expectDiagContains(
        \\func f(p: CPointer<Float16>): Unit {}
    , "CPointer 的元素类型必须满足 CType");
}

test "CFunc 拒绝 Unit 形参、局部类型形参、VArray 返回与非 CType 形参" {
    try expectDiagContains(
        \\func f(p: CPointer<UInt8>): Unit {
        \\    let _ = CFunc<(Unit) -> Unit>(p)
        \\}
    , "形参类型不能为 Unit");
    try expectDiagContains(
        \\class A {
        \\    func f(p: CPointer<UInt8>): Unit {
        \\        let _ = CFunc<(This) -> Unit>(p)
        \\    }
        \\}
    , "形参类型不能为局部类型");
    try expectDiagContains(
        \\func f(p: CPointer<UInt8>): Unit {
        \\    let _ = CFunc<() -> VArray<Int32, $3>>(p)
        \\}
    , "返回类型不能为 VArray");
    try expectDiagContains(
        \\func f(p: CPointer<UInt8>): Unit {
        \\    let _ = CFunc<(String) -> Unit>(p)
        \\}
    , "必须满足 CType 约束");
}

test "CFunc 与 CString 构造拒绝缺失或类型不匹配的实参" {
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = CFunc<() -> Unit>()
        \\}
    , "必须恰好提供 1 个 CPointer 实参");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = CString()
        \\}
    , "CString 构造调用必须恰好提供 1 个位置实参");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = CString(CPointer<Int64>())
        \\}
    , "表达式类型与期望类型不兼容");
    try expectDiagContains(
        \\func f(): Unit {
        \\    let _ = CString(p: CPointer<UInt8>())
        \\}
    , "CString 构造器不识别该命名实参");
}

test "CPointer 与 CFunc 类型注解在消解阶段校验 CType 与函数形参约束" {
    try expectDiagContains(
        \\func f(p: CFunc<(Unit) -> Unit>): Unit {}
    , "CFunc 的形参类型不能为 Unit");
    try expectDiagContains(
        \\func f(p: CPointer<Float16>): Unit {}
    , "CPointer 的元素类型必须满足 CType");
}

test "用户类型声明遮蔽内建 CPointer 与 RawArray 名称" {
    const src =
        \\package demo.shadow
        \\
        \\class CPointer<T> {
        \\    CPointer() {}
        \\}
        \\
        \\class RawArray<T> {
        \\    RawArray() {}
        \\}
        \\
        \\func ownPtr(): CPointer<Int64> {
        \\    CPointer<Int64>()
        \\}
        \\
        \\func ownRaw(): RawArray<Int64> {
        \\    RawArray<Int64>()
        \\}
    ;
    try expectNoDiagsWithFeatures(src, "opencj/global_embed_api");
}

test "混合基础类型分支不存在唯一最小公共父类型" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\func joins(c: Bool): Unit {
        \\    let a = if (c) { 1 } else { 2u64 }
        \\    let b = if (c) { 1i16 } else { 2u8 }
        \\    let d = if (c) { 1.0f16 } else { 2.0f32 }
        \\    let e = if (c) { 1 } else { 2 }
        \\}
    ;
    const f = try db.addWorkspaceFile("/join/mixed.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var join_errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err) join_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), join_errors);
}

test "|| 连接的条件不能引入 let 模式变量" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\func probe(opt: Option<Int64>): Unit {
        \\    if (let Some(v) <- opt || true) {
        \\        println(v)
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/condition/or_let.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var or_errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, "||") != null) or_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), or_errors);
}

test "元组字面量逐元素范围校验" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\func probe(): Unit {
        \\    let x: (UInt8, UInt8) = (1000, 2)
        \\    let y: (UInt8, UInt8) = (1, 2)
        \\}
    ;
    const f = try db.addWorkspaceFile("/tuple/range.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    var range_errors: usize = 0;
    for (diags) |d| {
        if (d.severity == .err) range_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), range_errors);
}

test "元组字面量实参窄化到 UInt32 与构造器变长打包" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.tuple_ctor
        \\
        \\class WeightTable<T> {
        \\    WeightTable(let choices: Array<(UInt64, T)>) {}
        \\}
        \\
        \\func direct(): WeightTable<(Int64) -> Int64> {
        \\    WeightTable<(Int64) -> Int64>(
        \\        (4, { x: Int64 => x }),
        \\        (4, { x: Int64 => x })
        \\    )
        \\}
        \\
        \\func arrayLiteral(): WeightTable<(Int64) -> Int64> {
        \\    WeightTable<(Int64) -> Int64>([(4, { x: Int64 => x })])
        \\}
        \\
        \\func whileThenMinus(): Int64 {
        \\    var idx: Int64 = 5
        \\    while (idx >= 0) {
        \\        idx -= 1
        \\    }
        \\    -1
        \\}
    ;
    const f = try db.addWorkspaceFile("/tuple_ctor/infer.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("元组构造器意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "方法尾随闭包无括号调用" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.trailing
        \\
        \\class P {
        \\    public init() {}
        \\    public func indent(body: () -> Unit): P { this }
        \\}
        \\
        \\func apply(p: P): P {
        \\    p.indent { }
        \\}
    ;
    const f = try db.addWorkspaceFile("/trailing/method.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("尾随闭包意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "管道基础调用" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.pipe
        \\
        \\func map<T, R>(f: (T) -> R): (T) -> R { f }
        \\
        \\func apply(x: Int64): String {
        \\    x |> map { v: Int64 => "v" }
        \\}
    ;
    const f = try db.addWorkspaceFile("/pipeline/basic.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("管道基础意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "管道柯里化函数、显式类型实参与重载函数值实参" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.pipe
        \\
        \\interface Items<E> {}
        \\
        \\interface Walk<E> <: Items<E> {}
        \\
        \\struct Coll<T> <: Items<T> {
        \\    public init() {}
        \\}
        \\
        \\func filter<T>(predicate: (T) -> Bool): (Items<T>) -> Walk<T> {
        \\    filter<T>(predicate)
        \\}
        \\
        \\func map<T, R>(transform: (T) -> R): (Items<T>) -> Walk<R> {
        \\    map<T, R>(transform)
        \\}
        \\
        \\func filterMap<T, R>(transform: (T) -> ?R): (Items<T>) -> Walk<R> {
        \\    filterMap<T, R>(transform)
        \\}
        \\
        \\func first<T>(it: Items<T>): ?T {
        \\    first<T>(it)
        \\}
        \\
        \\func reduce<T>(combine: (T, T) -> T): (Items<T>) -> ?T {
        \\    reduce<T>(combine)
        \\}
        \\
        \\func combine(a: Int64, b: Int64): Int64 {
        \\    a + b
        \\}
        \\
        \\func combine(a: String, b: String): String {
        \\    a + b
        \\}
        \\
        \\func filterFirst(c: Coll<String>): ?String {
        \\    c |> filter { n => n == "" } |> first
        \\}
        \\
        \\func explicitMap(m: Coll<(Int64, String)>): ?String {
        \\    m |> map<(Int64, String), String> { pair => pair[1] } |> first
        \\}
        \\
        \\func filteredMap(c: Coll<Int64>): ?Int64 {
        \\    c |> filterMap { n => Some(n) } |> first
        \\}
        \\
        \\func overloadedValueArg(c: Coll<Int64>): ?Int64 {
        \\    c |> reduce(combine)
        \\}
    ;
    const f = try db.addWorkspaceFile("/pipeline/curried.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("管道柯里化意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "foreign 函数作为 CFunc 实参" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.cfunc
        \\
        \\foreign func nativeGet(path: CString): Int64
        \\
        \\func take(f: CFunc<(CString) -> Int64>): Int64 {
        \\    0
        \\}
        \\
        \\func use(): Int64 {
        \\    take(nativeGet)
        \\}
    ;
    const f = try db.addWorkspaceFile("/cfunc/foreign.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("CFunc 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

/// 测试辅助：返回诊断列表中包含指定文本的错误条数。
fn countDiagsContaining(diags: []const common.Diagnostic, needle: []const u8) usize {
    var count: usize = 0;
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, needle) != null) count += 1;
    }
    return count;
}

test "unsafe 上下文：foreign 与 unsafe 函数调用" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\foreign func nativeAdd(a: Int64, b: Int64): Int64
        \\
        \\unsafe func uncheckedValue(): Int64 {
        \\    0
        \\}
        \\
        \\func foreignOutside(): Int64 {
        \\    nativeAdd(1, 2)
        \\}
        \\
        \\func foreignInside(): Int64 {
        \\    unsafe { nativeAdd(1, 2) }
        \\}
        \\
        \\func unsafeOutside(): Int64 {
        \\    uncheckedValue()
        \\}
        \\
        \\func unsafeInside(): Int64 {
        \\    unsafe { uncheckedValue() }
        \\}
    ;
    const f = try db.addWorkspaceFile("/unsafe/foreign.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 2), countDiagsContaining(diags, "必须在 unsafe 上下文中调用"));
    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "unsafe 运算符与 CPointer 下标按成员声明检查" {
    const gpa = std.testing.allocator;
    // `CPointer` 的内建构造与运算符需要嵌入 API 可见。
    var db = try Database.init(gpa, .{ .features = try expectFeatureSet("opencj/global_embed_api") });
    defer db.deinit();

    const src =
        \\package demo.unsafe_op
        \\
        \\class Pair {
        \\    var a: Int64 = 0
        \\}
        \\
        \\extend Pair {
        \\    public unsafe operator func +(rhs: Int64): Pair {
        \\        this
        \\    }
        \\}
        \\
        \\func plusOutside(p: Pair): Pair {
        \\    p + 1
        \\}
        \\
        \\func plusInside(p: Pair): Pair {
        \\    unsafe { p + 1 }
        \\}
        \\
        \\func indexOutside(p: CPointer<Int64>): Int64 {
        \\    p[0]
        \\}
        \\
        \\func readOutside(p: CPointer<Int64>): Int64 {
        \\    p.read()
        \\}
    ;
    const f = try db.addWorkspaceFile("/unsafe/operator.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    // 非 unsafe 上下文下的 `+` 与 `read()` 各一条；`unsafe { ... }` 内无诊断；
    // `p[0]` 报告没有内建下标。
    try std.testing.expectEqual(@as(usize, 2), countDiagsContaining(diags, "必须在 unsafe 上下文中调用"));
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "CPointer 类型没有内建下标索引"));
    try std.testing.expectEqual(@as(usize, 3), diags.len);
}

test "inout 操作数约束在普通函数调用与函数值调用位置生效" {
    const src =
        \\package demo.inout_arg
        \\
        \\func take(p: CPointer<Int64>): Unit {}
        \\
        \\func badLet(): Unit {
        \\    let v: Int64 = 1
        \\    take(inout v)
        \\}
        \\
        \\func okVar(): Unit {
        \\    var v: Int64 = 1
        \\    take(inout v)
        \\}
    ;
    try expectDiagContainsWithFeatures(src, "'inout' 只能修饰用 'var' 定义的变量", "opencj/global_embed_api");
}

test "unsafe 上下文：@C 函数调用与函数体" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\unsafe func uncheckedValue(): Int64 {
        \\    0
        \\}
        \\
        \\@C
        \\func cAdd(a: Int64, b: Int64): Int64 {
        \\    a + b
        \\}
        \\
        \\func cOutside(): Int64 {
        \\    cAdd(1, 2)
        \\}
        \\
        \\func cInside(): Int64 {
        \\    unsafe { cAdd(1, 2) }
        \\}
        \\
        \\@C
        \\func cBodyOutside(): Int64 {
        \\    uncheckedValue()
        \\}
        \\
        \\@C
        \\func cBodyInside(): Int64 {
        \\    unsafe { uncheckedValue() }
        \\}
    ;
    const f = try db.addWorkspaceFile("/unsafe/cfunc.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 2), countDiagsContaining(diags, "必须在 unsafe 上下文中调用"));
    try std.testing.expectEqual(@as(usize, 2), diags.len);
}

test "unsafe 上下文：CFunc 值调用与 unsafe 块嵌套" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\unsafe func unsafeValue(): Int64 {
        \\    1
        \\}
        \\
        \\func callCFuncOutside(f: CFunc<(Int64) -> Int64>): Int64 {
        \\    f(1)
        \\}
        \\
        \\func callCFuncInside(f: CFunc<(Int64) -> Int64>): Int64 {
        \\    unsafe { f(1) }
        \\}
        \\
        \\func constructCFunc(): CFunc<(Int64) -> Int64> {
        \\    CFunc<(Int64) -> Int64>(CPointer<Int64>())
        \\}
        \\
        \\func nestedUnsafe(): Int64 {
        \\    unsafe {
        \\        unsafe {
        \\            unsafeValue()
        \\        }
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/unsafe/cfunc_value.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagsContaining(diags, "必须在 unsafe 上下文中调用"));
    try std.testing.expectEqual(@as(usize, 1), diags.len);
}

test "unsafe 上下文：CPointer 成员与运算符" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\func badPointer(p: CPointer<Int64>): Unit {
        \\    let a = p.read()
        \\    let b = p + 1
        \\    p.write(0)
        \\    let _ = (a, b)
        \\}
        \\
        \\func goodPointer(p: CPointer<Int64>): Unit {
        \\    let a = unsafe { p.read() }
        \\    let b = unsafe { p + 1 }
        \\    unsafe { p.write(0) }
        \\    let _ = (a, b)
        \\}
    ;
    const f = try db.addWorkspaceFile("/unsafe/cpointer_members.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 3), countDiagsContaining(diags, "必须在 unsafe 上下文中调用"));
}

test "unsafe 函数不能作为值引用" {
    try expectDiagContains(
        \\unsafe func unsafeValue(): Int64 {
        \\    1
        \\}
        \\
        \\func apply(f: () -> Int64): Int64 {
        \\    f()
        \\}
        \\
        \\func useAsValue(): Int64 {
        \\    apply(unsafeValue)
        \\}
    , "unsafe 或 @Intrinsic 函数只能被调用");
}

test "嵌套空泛型构造器按外层形参类型实例化" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.nested_ctor
        \\
        \\class Box<T> {
        \\    public init() {}
        \\}
        \\
        \\class Holder<K, V> {
        \\    public func put(key: K, value: V): V { value }
        \\}
        \\
        \\func someEmpty(): ?Box<Int64> {
        \\    Some(Box())
        \\}
        \\
        \\func nested(h: Holder<String, Box<Int64>>): Box<Int64> {
        \\    h.put("x", Box())
        \\}
    ;
    const f = try db.addWorkspaceFile("/nested_ctor/main.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("嵌套构造器意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "扩展方法省略返回类型时按尾表达式推断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.ext_infer
        \\
        \\class W<T> {
        \\    public let v: T
        \\    public init(v: T) { this.v = v }
        \\}
        \\
        \\class R {
        \\    public func pick<T>(w: W<T>): T { w.v }
        \\}
        \\
        \\extend R {
        \\    private func sug<T>(w: W<T>) { this.pick(w) }
        \\    public func get(): Int8 { sug(W<Int8>(1)) }
        \\}
    ;
    const f = try db.addWorkspaceFile("/ext_infer/main.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("扩展推断意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "super 与显式泛型构造器的函数实参" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.super_ctor
        \\
        \\open class Base {
        \\    public init(v: ?Object, p: Int64) {}
        \\}
        \\
        \\class Sub<T> <: Base where T <: Object {
        \\    public init(value: T) {
        \\        super(Some(value), 0)
        \\    }
        \\}
        \\
        \\struct Opt<T> {
        \\    public init(a: Int32, c: () -> Option<T>, d: (T) -> Option<Unit>) {}
        \\}
        \\
        \\class Conn {
        \\    public func close(): Option<Unit> { None }
        \\}
        \\
        \\func make(): Opt<Conn> {
        \\    func newConn(): Option<Conn> { None }
        \\    func closeConn(c: Conn): Option<Unit> { c.close() }
        \\    Opt<Conn>(1, newConn, closeConn)
        \\}
    ;
    const f = try db.addWorkspaceFile("/super_ctor/main.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("super/Options 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "可选链括号边界：括号内 `?` 不外传，字段成员访问按括号整体的 Option 值重新判定接收者" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\class Info {
        \\    public let returnType: Int64 = 1
        \\}
        \\extend<T> Option<T> {
        \\    public func count(): Int64 {
        \\        match (this) {
        \\            case Some(_) => 1
        \\            case None => 0
        \\        }
        \\    }
        \\}
        \\func probeParen(g: ?Info): Int64 {
        \\    (g?.returnType).count()
        \\}
    ;
    const f = try db.addWorkspaceFile("/chain/paren_option.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("括号可选链意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "显式类型实参的 `None<Job>` 保留枚举泛型实参，可选链成员调用命中零参重载" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\open class Job {
        \\    public func poll(): Unit {}
        \\    public func poll(timeout: Int64): Unit {}
        \\}
        \\func probeJob(): Unit {
        \\    let f = None<Job>
        \\    let r: ?Unit = f?.poll()
        \\    let _ = r
        \\}
    ;
    const f = try db.addWorkspaceFile("/chain/none_type_args.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("None 类型实参意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "extend 泛型体内无限定成员调用按宿主类型实参替换，元组返回值与模式绑定一致" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\open class BoxIt<K, V> {
        \\    public func next(): ?(K, V) {
        \\        None
        \\    }
        \\}
        \\open class Box<K, V> {
        \\    public func iterator(): BoxIt<K, V> {
        \\        BoxIt<K, V>()
        \\    }
        \\}
        \\extend<K, V> Box<K, V> {
        \\    public func probe(): Unit {
        \\        let it = iterator()
        \\        let typed: BoxIt<K, V> = it
        \\        let _ = typed
        \\        while (let Some(next) <- it.next()) {
        \\            let pair: (K, V) = next
        \\            let _ = pair
        \\        }
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/chain/extend_self_args.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("extend 隐式接收者意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "迭代器接口继承下的泛型函数实参推导" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.iterable_map
        \\
        \\interface Iterable<E> {
        \\    func iterator(): Iterator<E>
        \\}
        \\
        \\interface Hashable {}
        \\
        \\interface Equatable<T> {}
        \\
        \\extend String <: Hashable & Equatable<String> {}
        \\
        \\abstract class Iterator<T> <: Iterable<T> {
        \\    public func iterator(): Iterator<T> { this }
        \\}
        \\
        \\extend<T> Iterator<T> {
        \\    public func zip<R>(it: Iterator<R>): Iterator<(T, R)> { throw Exception() }
        \\}
        \\
        \\struct HM<K, V> {}
        \\
        \\func collectHashMap<K, V>(it: Iterable<(K, V)>): HM<K, V> where K <: Hashable & Equatable<K> {
        \\    HM<K, V>()
        \\}
        \\
        \\func f(a: Iterator<String>, b: Iterator<String>): ?HM<String, String> {
        \\    collectHashMap(a.zip(b))
        \\}
    ;
    const f = try db.addWorkspaceFile("/iterable_map/main.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("collectHashMap 意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "泛型惰性构造器尾随闭包返回可选值" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.lazy_ctor
        \\
        \\enum Thunk<T> {
        \\    Calculated(T) | Uncalculated(() -> ?T) | EmptyThunk
        \\}
        \\
        \\struct L<T> {
        \\    let thunk: Thunk<T>
        \\    init(value: T) { this.thunk = Calculated(value) }
        \\    init(fun: () -> ?T) { this.thunk = Uncalculated(fun) }
        \\    init() { this.thunk = EmptyThunk }
        \\}
        \\
        \\func flat<T>(body: () -> L<T>): L<T> {
        \\    L<T> {
        \\        let res = body()
        \\        match (res.thunk) {
        \\            case Calculated(v) => v
        \\            case Uncalculated(f) => f()
        \\            case EmptyThunk => None
        \\        }
        \\    }
        \\}
    ;
    const f = try db.addWorkspaceFile("/lazy_ctor/main.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("Lazy 构造器意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "同包定义并调用宏只报一条宏定义与宏调用同包诊断" {
    const gpa = std.testing.allocator;
    // 宏包里既声明又调用同一个宏：包声明一致（不报宏声明必须在宏包），只剩同包错误。
    const src =
        \\macro package probe
        \\
        \\public macro SelfMacro(input: Tokens): Tokens {
        \\    input
        \\}
        \\
        \\@SelfMacro
        \\public class Base {}
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/macro_same_pkg/one.cj", src, .{});

    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "宏定义与宏调用不能位于同一包"));
    // 整批放弃展开：既不报「未接入提供方」，也不产生合成源。
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    const fs = db.file_states.get(f) orelse return error.InvalidFileId;
    var synthetics: usize = 0;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        if (db.source.expansionOrigin(entry.id) != null) synthetics += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), synthetics);
    for (fs.expansions) |slot| {
        const record = slot orelse continue;
        try std.testing.expect(common.FileId.eql(record.product_file, common.FileId.invalid));
        try std.testing.expectEqual(@as(usize, 0), record.diagnostics.len);
    }
    // 解析结果表已落盘：调用点判为同包，不再落到「找不到宏定义」。
    try std.testing.expectEqual(@as(usize, 1), fs.macro_calls.len);
    try std.testing.expect(fs.macro_calls[0].result == .same_package);
}

test "先加调用方后加宏定义文件时刷新同包展开并报同包诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/macro_late_call/a.cj",
        "package late\n\n@Lazy\npublic class Base {}\n",
        .{},
    );
    {
        // 宏声明尚未加入：本包没有宏名，调用落到「找不到宏定义」。
        const diags = try db.allDiagnostics(gpa, caller);
        defer gpa.free(diags);
        try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "找不到宏定义"));
        try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "宏定义与宏调用不能位于同一包"));
    }

    const decl_file = try db.addWorkspaceFile(
        "/macro_late_call/b.cj",
        "package late\n\nmacro Lazy(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );

    // 新文件声明了宏：同包其它文件的展开被刷新，旧的「找不到宏定义」与未接入 info 一起消失。
    {
        const diags = try db.allDiagnostics(gpa, caller);
        defer gpa.free(diags);
        try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "宏定义与宏调用不能位于同一包"));
        try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "找不到宏定义"));
        try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "未接入宏展开提供方，宏调用保持未展开"));
        try std.testing.expectEqual(@as(usize, 1), diags.len);
    }

    // 移除声明文件：同包其它文件回到普通展开，同包诊断消失。
    try db.removeFile(decl_file);
    {
        const diags = try db.allDiagnostics(gpa, caller);
        defer gpa.free(diags);
        try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "宏定义与宏调用不能位于同一包"));
        try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "找不到宏定义"));
    }
}

test "普通包里声明宏报宏声明必须在宏包诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const f = try db.addWorkspaceFile(
        "/macro_plain_pkg/plain.cj",
        "package plain\n\npublic macro Lonely(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );

    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "宏声明必须定义在宏包中"));
    try std.testing.expectEqual(@as(usize, 1), diags.len);
}

test "跨包调用宏不报同包诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macro_cross_pkg/m.cj",
        "macro package demo.cross\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile(
        "/macro_cross_pkg/a.cj",
        "package app\n\nimport demo.cross.*\n\n@Derive\npublic class Base {}\n",
        .{},
    );

    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "宏定义与宏调用不能位于同一包"));
}

test "宏包里声明宏无诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const f = try db.addWorkspaceFile(
        "/macro_pkg_decl/m.cj",
        "macro package demo.decl\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );

    // 宏包里的宏声明合法：无「宏声明必须定义在宏包中」，也无同包错误。
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "内置宏不依赖提供方，普通宏调用才报未接入" {
    const gpa = std.testing.allocator;
    const src =
        \\package builtin_mixed
        \\
        \\@Derive
        \\public class Base {}
        \\
        \\public func line(): Int64 { @sourceLine() }
    ;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const f = try db.addWorkspaceFile("/builtin_mixed/a.cj", src, .{});

    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    // `@sourceLine()` 直接产出字面量：既无「找不到宏定义」，也无内置宏参数类诊断。
    try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "找不到宏定义"));
    try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "内置宏不支持参数"));
    try std.testing.expectEqual(@as(usize, 0), countDiagnosticsWithMessage(diags, "内置宏不支持属性参数"));
    // 只有非内置的 `@Derive` 报未接入提供方。
    try std.testing.expectEqual(@as(usize, 1), countDiagnosticsWithMessage(diags, "未接入宏展开提供方，宏调用保持未展开"));
}

/// 统计指定文案的诊断条数。
fn countDiagnosticsWithMessage(diags: []const common.Diagnostic, message: []const u8) usize {
    var count: usize = 0;
    for (diags) |d| {
        if (std.mem.eql(u8, d.message, message)) count += 1;
    }
    return count;
}

/// 测试用宏展开提供方：对任何根调用返回固定产物文本，用于构造带指定声明形状的产物。
const FixedProductProvider = struct {
    /// `expand` 返回的产物文本。
    product_text: []const u8,

    /// 忽略请求直接返回固定产物；空 `calls` 表示根调用按成功处理。
    ///
    /// 指针内存约定：返回的 `Product` 内部切片借用自本结构体，构造方保证其寿命覆盖展开调用。
    fn expand(ptr: *anyopaque, db: *Database, request: macro_provider.Request) macro_provider.Error!macro_provider.Product {
        _ = db;
        _ = request;
        const self: *FixedProductProvider = @ptrCast(@alignCast(ptr));
        return .{ .product_text = self.product_text };
    }

    /// 返回指向本结构体的 `Provider` 接口；本结构体必须在 `Database` 存续期间存活。
    fn provider(self: *FixedProductProvider) macro_provider.Provider {
        return .{ .ptr = self, .vtable = &.{ .expand = expand } };
    }
};

// 宏展开内核：提供方接口、根调用收集、合成文本组装与位置映射（尚未接入 `Database`）。
pub const macro_provider = @import("macro/Provider.zig");
pub const macro_expansion = @import("macro/Expansion.zig");

test "quickfix：未定义标识符补具名导入并消除诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { helper() }\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const target = try findQuickFixDiag(diags, "sema_undeclared_identifier");

    const schemes = try db.quickFix(gpa, target);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);
    try std.testing.expectEqualStrings("add import for `helper`", schemes[0].description);
    try std.testing.expectEqualStrings("import dep.helper\n", schemes[0].edits[0].new_text);

    try db.updateFile(app, schemes[0].edits);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "quickfix：不成立的导入删除整行并消除诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport no.such.pkg.*\nfunc f() {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const target = try findQuickFixDiag(diags, "sema_import_package_unresolved");

    const schemes = try db.quickFix(gpa, target);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);
    try std.testing.expectEqualStrings("delete import statement", schemes[0].description);

    try db.updateFile(app, schemes[0].edits);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "quickfix：接口成员经分派补齐实现并消除诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/ext/lib.cj", "package ext\npublic interface I {\n    func take(): Unit\n}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.I\npublic class C <: I {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const target = try findQuickFixDiag(diags, "sema_interface_member_must_be_implemented");

    const schemes = try db.quickFix(gpa, target);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);
    try std.testing.expectEqual(@as(usize, 1), schemes[0].edits.len);
    try std.testing.expect(std.mem.indexOf(u8, schemes[0].edits[0].new_text, "public func take(): Unit {}") != null);

    try db.updateFile(app, schemes[0].edits);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "quickfix：无修复规则与不可编辑文件返回空方案" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { let x: Int64 = 1; let y: String = x }\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const type_diag = try findQuickFixDiag(diags, "sema_type_mismatch");
    const type_schemes = try db.quickFix(gpa, type_diag);
    defer freeQuickFix(gpa, type_schemes);
    try std.testing.expectEqual(@as(usize, 0), type_schemes.len);

    const null_schemes = try db.quickFix(gpa, .{
        .id = null,
        .file = app,
        .range = .{ .start = 0, .end = 0 },
        .severity = .err,
        .source = .typeck,
        .message = "",
    });
    defer freeQuickFix(gpa, null_schemes);
    try std.testing.expectEqual(@as(usize, 0), null_schemes.len);

    const external = try db.addExternalFile("/dep/lib.cj", "package dep\nimport no.such.pkg.*\n", .{});
    const external_schemes = try db.quickFix(gpa, .{
        .id = "sema_import_package_unresolved",
        .file = external,
        .range = .{ .start = 0, .end = 0 },
        .severity = .err,
        .source = .name_res,
        .message = "",
    });
    defer freeQuickFix(gpa, external_schemes);
    try std.testing.expectEqual(@as(usize, 0), external_schemes.len);
}

test "quickfix：调用方分配器与数据库分配器不同也按合同释放" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var db = try Database.init(arena.allocator(), .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { helper() }\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const target = try findQuickFixDiag(diags, "sema_undeclared_identifier");

    const schemes = try db.quickFix(gpa, target);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);
    try std.testing.expectEqualStrings("import dep.helper\n", schemes[0].edits[0].new_text);
}

test "quickfix：两个方案分别应用都能消除诊断" {
    const gpa = std.testing.allocator;
    const src = "package app\nfunc f() {\n    func helpe() {}\n    helper()\n}\n";
    for (0..2) |which| {
        var db = try Database.init(gpa, .{});
        defer db.deinit();
        _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func helper() {}\n", .{});
        const app = try db.addWorkspaceFile("/app/main.cj", src, .{});
        const diags = try db.allDiagnostics(gpa, app);
        defer gpa.free(diags);
        const target = try findQuickFixDiag(diags, "sema_undeclared_identifier");

        const schemes = try db.quickFix(gpa, target);
        defer freeQuickFix(gpa, schemes);
        try std.testing.expectEqual(@as(usize, 2), schemes.len);
        try std.testing.expectEqualStrings("add import for `helper`", schemes[0].description);
        try std.testing.expectEqualStrings("replace `helper` with `helpe`", schemes[1].description);
        try std.testing.expectEqualStrings("import dep.helper\n", schemes[0].edits[0].new_text);
        try std.testing.expectEqualStrings("helpe", schemes[1].edits[0].new_text);
        try std.testing.expectEqual(target.range.start, schemes[1].edits[0].range.start);
        try std.testing.expectEqual(target.range.end, schemes[1].edits[0].range.end);

        try db.updateFile(app, schemes[which].edits);
        const after = try db.allDiagnostics(gpa, app);
        defer gpa.free(after);
        try std.testing.expectEqual(@as(usize, 0), after.len);
    }
}

test "quickfix：导入当前包自身的声明被删除整行" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport app.*\nfunc f() {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const target = try findQuickFixDiag(diags, "sema_package_import_self");

    const schemes = try db.quickFix(gpa, target);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);

    try db.updateFile(app, schemes[0].edits);
    try std.testing.expectEqualStrings("package app\nfunc f() {}\n", try db.fileContent(app));
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "quickfix：不可导入的包声明被删除整行" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "internal package org.dep\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport org.dep.*\nfunc f() {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const target = try findQuickFixDiag(diags, "sema_import_package_inaccessible");

    const schemes = try db.quickFix(gpa, target);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);

    try db.updateFile(app, schemes[0].edits);
    try std.testing.expectEqualStrings("package app\nfunc f() {}\n", try db.fileContent(app));
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "quickfix：非抽象类补齐继承的抽象成员" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/app/base.cj",
        "package app\npublic abstract class Base {\n    public abstract func value(): Int64\n}\n",
        .{},
    );
    const app = try db.addWorkspaceFile("/app/impl.cj", "package app\npublic class C <: Base {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const target = try findQuickFixDiag(diags, "sema_class_need_abstract_modifier_or_func_need_impl");

    const schemes = try db.quickFix(gpa, target);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);
    try std.testing.expect(std.mem.indexOf(u8, schemes[0].edits[0].new_text, "public func value(): Int64 {") != null);

    try db.updateFile(app, schemes[0].edits);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "quickfix：包间循环导入的诊断被删除" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\nimport app.*\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.*\nfunc f() {}\n", .{});

    // 循环诊断可能随包构建次序落在任一侧，两个文件都要找。
    var target: ?common.Diagnostic = null;
    for ([_]common.FileId{ app, dep }) |fid| {
        const diags = try db.allDiagnostics(gpa, fid);
        defer gpa.free(diags);
        for (diags) |item| {
            const id = item.id orelse continue;
            if (!std.mem.eql(u8, id, "sema_import_cycle")) continue;
            target = item;
            break;
        }
        if (target != null) break;
    }
    const cycle_diag = target orelse return error.MissingExpectedDiagnostic;

    const schemes = try db.quickFix(gpa, cycle_diag);
    defer freeQuickFix(gpa, schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.len);
    try db.updateFile(cycle_diag.file, schemes[0].edits);

    for ([_]common.FileId{ app, dep }) |fid| {
        const after = try db.allDiagnostics(gpa, fid);
        defer gpa.free(after);
        for (after) |item| {
            const id = item.id orelse continue;
            try std.testing.expect(!std.mem.eql(u8, id, "sema_import_cycle"));
        }
    }
}

test "quickfix：非法输入返回空外层切片" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() {}\n", .{});
    const content = try db.fileContent(app);

    const unknown = try db.quickFix(gpa, .{
        .id = "no_such_rule",
        .file = app,
        .range = .{ .start = 0, .end = 0 },
        .severity = .err,
        .source = .typeck,
        .message = "",
    });
    defer freeQuickFix(gpa, unknown);
    try std.testing.expectEqual(@as(usize, 0), unknown.len);

    const invalid_file = try db.quickFix(gpa, .{
        .id = "sema_undeclared_identifier",
        .file = common.FileId.invalid,
        .range = .{ .start = 0, .end = 0 },
        .severity = .err,
        .source = .name_res,
        .message = "",
    });
    defer freeQuickFix(gpa, invalid_file);
    try std.testing.expectEqual(@as(usize, 0), invalid_file.len);

    const reversed = try db.quickFix(gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = .{ .start = 5, .end = 2 },
        .severity = .err,
        .source = .name_res,
        .message = "",
    });
    defer freeQuickFix(gpa, reversed);
    try std.testing.expectEqual(@as(usize, 0), reversed.len);

    const out_of_bounds = try db.quickFix(gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = .{ .start = 0, .end = @intCast(content.len + 10) },
        .severity = .err,
        .source = .name_res,
        .message = "",
    });
    defer freeQuickFix(gpa, out_of_bounds);
    try std.testing.expectEqual(@as(usize, 0), out_of_bounds.len);
}

/// 在诊断列表里按 `id` 查找第一条诊断（仅用于 quickfix 端到端用例）。
fn findQuickFixDiag(diags: []const common.Diagnostic, id: []const u8) !common.Diagnostic {
    for (diags) |item| {
        const value = item.id orelse continue;
        if (std.mem.eql(u8, value, id)) return item;
    }
    return error.MissingExpectedDiagnostic;
}

/// 按说明、编辑文本、编辑切片、外层切片的次序逐层释放 quickfix 结果。
fn freeQuickFix(gpa: std.mem.Allocator, fixes: []common.QuickFix) void {
    for (fixes) |fix| {
        gpa.free(fix.description);
        for (fix.edits) |edit| gpa.free(edit.new_text);
        gpa.free(fix.edits);
    }
    gpa.free(fixes);
}

test "project issues 回归：大整数字面量与形态误报" {
    try expectDiagContains(
        \\main() { let x = 340282366920938463463374607431768211457 }
    , "超出");
    try expectNoDiagsWithFeatures(
        \\interface I { func f(): Int64 }
        \\class B <: I { public func f() { 1 } }
        \\abstract class A { public func g(): Int64 }
        \\main() { 0 }
    , "");
}

test "project issues 回归：重复接口、内置运算符与未初始化读取" {
    try expectDiagContains(
        \\interface I {}
        \\class A <: I & I {}
    , "重复接口");
    try expectDiagContains(
        \\extend Int8 { operator func <<(x: Int16) { 0 } }
    , "内置");
    try expectDiagContains(
        \\main() { let x: Int64; let y = x }
    , "初始化之前");
}

test {
    _ = diag.Specs;
    _ = decl.Check;
    _ = macro_provider;
    _ = macro_expansion;
    _ = @import("cjo/Provider.zig");
    _ = @import("fix/QuickFix.zig");
    _ = @import("fix/Text.zig");
    _ = @import("fix/Imports.zig");
    _ = @import("fix/Schemes.zig");
    _ = @import("fix/ImportFixes.zig");
    _ = @import("fix/NameFixes.zig");
    _ = @import("fix/ImplFixes.zig");
}

// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `analysis` 与上层 lint 子包之间的可选桥接接口。
//!
//! `analysis` 核心不依赖 lint；调用方（工具或测试）通过 `Database.lint_bridge` 挂载 `lint`
//! 会话提供的回调实现后，解析阶段的词法/语法 lint 钩子、`allDiagnostics` 中的 lint 诊断、
//! `quickFix` 的 lint 规则转发以及文件/包缓存失效通知才生效。未挂载时上述能力全部视为关闭。
//!
//! 解析期 lint 诊断与普通解析诊断分离保存于 `FileQueryState.lint_parse_diagnostics`，并在
//! 缓存中记录产生它时的 `Bridge.ctx`：桥接未挂载时不返回任何 `.linter` 解析诊断；挂载、
//! 卸载或更换 `ctx` 后下一次 `Database.parse` 重新计算或清空该切片，不重建语法树与展开记录。
//!
//! 回调契约：
//! - 回调同步执行，不得在回调内重入 `Database.parse` / `Database.allDiagnostics`（同一文件
//!   会返回 `error.ReentrantQuery`），也不得调用 `updateFile`/`removeFile`/`gcTypes`/
//!   `deinit` 或其他会重置调用方文件状态、包状态、`diag_arena` 的入口；只允许只读查询、
//!   向 `out` 追加诊断以及使用传入的 `alloc`/自身会话缓存。
//! - 回调中不得重置或释放调用方传入的 `alloc` 所属内存池；`parseHook` 的 `alloc` 是本次
//!   `parse` 临时池，诊断被深拷贝后才释放，回调不得把 `out` 中切片保存到该池之外。
//! - 失效通知回调可能在 `parse`（源码版本或桥接状态变化）、`typeCheckItem`（`sema_arena`
//!   阈值重置）、写路径、`gcTypes` 与 `deinit` 中同步触发；实现只能修改自身缓存，不得回调
//!   `Database` 的查询或写入口。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("ids.zig");
const db_mod = @import("db/Database.zig");
const file_state_mod = @import("db/FileState.zig");

const Database = db_mod.Database;
const PackageId = ids.PackageId;
const PlatformError = file_state_mod.PlatformError;

/// analysis 侧调用的 lint 桥接回调集合；`ctx` 由回调实现解释，生命周期由挂载方保证。
///
/// `ctx` 同时作为解析期 lint 诊断的缓存身份标识：`Database` 为每个文件记录产生
/// `lint_parse_diagnostics` 时的 `ctx`，更换桥接（`ctx` 变化）后下一次 `parse` 会重新计算。
/// 同一地址复用不同会话时挂载方需先卸载或通过新会话重新挂载并触发一次解析。
pub const Bridge = struct {
    /// 回调实现上下文，作为各回调函数的首个参数原样回传。
    ctx: *anyopaque,
    /// 为 `Database.parse` 获取词法/语法阶段 lint 钩子；返回 `null` 表示当前不启用 lint。
    ///
    /// 实现可从 `alloc` 分配钩子所需的临时状态，并把词法/语法 lint 诊断（`message` 与
    /// `related[].message` 文本须位于 `alloc`）追加到 `out`；`out` 与 `alloc` 仅在本次
    /// `parse`（或重新计算解析期 lint 诊断）调用期间有效，返回的诊断会被深拷贝到文件内存池。
    /// 回调内不得重入 `Database.parse`/`allDiagnostics` 或重置调用方内存池。
    parseHook: *const fn (
        ctx: *anyopaque,
        db: *Database,
        file: common.FileId,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(common.Diagnostic),
    ) PlatformError!?frontend.LintHook,
    /// 返回单文件 lint 诊断（必要时触发包级 lint 运行）；返回切片借用自 lint 会话缓存，
    /// 调用方不得释放。
    ///
    /// 调用发生在 `Database.allDiagnostics` 收集诊断期间：回调不得再次进入同一文件的
    /// `allDiagnostics`/`parse`（会被重入守卫拒绝），也不得触发会使外层 `diag_arena` 中已
    /// 克隆诊断失效的文件/包失效；返回切片在下次 `invalidateFile`/`forgetFile`/
    /// `invalidatePackage`/`invalidateAll` 或会话 `deinit` 前有效。
    fileDiagnostics: *const fn (
        ctx: *anyopaque,
        db: *Database,
        file: common.FileId,
    ) PlatformError![]const common.Diagnostic,
    /// 转发已通过 analysis 侧前置校验的 lint 规则快速修复请求；返回切片由 `alloc` 分配。
    quickFix: *const fn (
        ctx: *anyopaque,
        db: *Database,
        alloc: std.mem.Allocator,
        diagnostic: common.Diagnostic,
        source_text: []const u8,
    ) PlatformError![]common.QuickFix,
    /// 文件级 lint 缓存失效通知：清空该文件诊断、视图键与 flow 缓存并重置其 arena。
    ///
    /// 可能由 `Database.parse`（源码版本变化）、`typeCheckItem`（`sema_arena` 阈值重置）、
    /// 写路径与 `gcTypes` 触发；回调不得调用 `Database` 查询或写入口。
    invalidateFile: *const fn (ctx: *anyopaque, file: common.FileId) void,
    /// 文件移除通知：释放该文件的全部 lint 缓存条目。
    ///
    /// 由 `Database.removeFile` 与合成源销毁路径经 `Database.notifyLintForgetFile` 统一触发。
    forgetFile: *const fn (ctx: *anyopaque, file: common.FileId) void,
    /// 包级 lint 缓存失效通知：重置该包缓存 arena 并清空缓存指针。
    ///
    /// 预编译包不触发本通知（与包声明失效策略一致）。
    invalidatePackage: *const fn (ctx: *anyopaque, pkg: PackageId) void,
    /// 全部 lint 缓存失效通知：重置所有包与文件的 lint 缓存（用于 `gcTypes` 与 `Database.deinit`）。
    invalidateAll: *const fn (ctx: *anyopaque) void,
};

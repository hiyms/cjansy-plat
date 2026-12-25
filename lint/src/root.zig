// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 子包入口：汇总配置、规则注册、阶段调度、诊断发射与查询上下文。

pub const api = @import("api.zig");
pub const config = @import("config.zig");
pub const context = @import("context.zig");
pub const directive = @import("directive.zig");
const fix_api = @import("fix/api.zig");

pub const hook = @import("hook.zig");
pub const fix = struct {
    pub const api = fix_api;
    pub const imports = @import("fix/imports.zig");
    pub const schemes = @import("fix/schemes.zig");
    pub const Applicability = fix_api.Applicability;
    pub const quickFix = fix_api.quickFix;
};
pub const flow = @import("flow.zig");
pub const ranges = @import("ranges.zig");
pub const registry = @import("registry.zig");
pub const runner = @import("runner.zig");
pub const session = @import("session.zig");
pub const sink = @import("sink.zig");

/// 按阶段归类的规则模块；后续批次继续追加其它阶段子模块。
pub const rules = struct {
    pub const decl = @import("rules/decl.zig");
    pub const expand = @import("rules/expand.zig");
    pub const flow = @import("rules/flow.zig");
    pub const lex = @import("rules/lex.zig");
    pub const naming = @import("rules/naming.zig");
    pub const package = @import("rules/package.zig");
    pub const parse = @import("rules/parse.zig");
    pub const resolve = @import("rules/resolve.zig");
    pub const typeck = @import("rules/typeck.zig");
    pub const var_ = @import("rules/var.zig");
};

pub const Phase = api.Phase;
pub const Level = api.Level;
pub const Category = api.Category;
pub const RuleMeta = api.RuleMeta;
pub const Rule = api.Rule;
pub const RuleContext = api.RuleContext;
pub const LintDiagnostic = api.LintDiagnostic;
pub const Fix = api.Fix;
pub const FixEntry = api.FixEntry;
pub const RuleFailure = api.RuleFailure;
pub const LintResult = api.LintResult;
pub const PackageLintCache = api.PackageLintCache;
pub const PackageLintState = session.PackageLintState;
pub const Session = session.Session;
pub const FileLintState = context.FileLintState;
pub const FileLintCache = context.FileLintCache;
pub const Config = config.Config;
pub const LintContext = context.LintContext;
pub const Sink = sink.Sink;
pub const FlowView = context.FlowView;
pub const FileInfo = context.FileInfo;
pub const FloatLiteralInfo = context.FloatLiteralInfo;
pub const VariantInfo = context.VariantInfo;
pub const LintViewKey = context.LintViewKey;
pub const FlowCacheKey = context.FlowCacheKey;
pub const ConstEnv = context.ConstEnv;
pub const CallableDef = context.CallableDef;
pub const Cfg = flow.Cfg;
pub const DefUse = flow.DefUse;
pub const ConstDomainState = flow.ConstDomainState;
pub const SideEffectFact = flow.SideEffectFact;
pub const PatternUsefulness = flow.PatternUsefulness;

test {
    _ = api;
    _ = config;
    _ = context;
    _ = directive;
    _ = fix;
    _ = fix.api;
    _ = fix.imports;
    _ = fix.schemes;
    _ = flow;
    _ = hook;
    _ = ranges;
    _ = registry;
    _ = runner;
    _ = session;
    _ = sink;
    _ = rules;
    _ = rules.decl;
    _ = rules.expand;
    _ = rules.flow;
    _ = rules.lex;
    _ = rules.naming;
    _ = rules.package;
    _ = rules.parse;
    _ = rules.resolve;
    _ = rules.typeck;
    _ = rules.var_;
}

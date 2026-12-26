// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 函数级控制流与数据流基础设施聚合入口。

pub const cfg = @import("flow/cfg.zig");
pub const const_domain = @import("flow/const_domain.zig");
pub const def_use = @import("flow/def_use.zig");
pub const flow = @import("flow/flow.zig");
pub const pattern = @import("flow/pattern.zig");
pub const side_effect = @import("flow/side_effect.zig");

pub const Cfg = cfg.Cfg;
pub const Block = cfg.Block;
pub const Branch = cfg.Branch;
pub const DefUse = def_use.DefUse;
pub const LocalFacts = def_use.LocalFacts;
pub const ConstDomainState = const_domain.ConstDomainState;
pub const BlockState = const_domain.BlockState;
pub const BranchDecision = const_domain.BranchDecision;
pub const LocalConst = const_domain.LocalConst;
pub const ConstEnv = const_domain.ConstEnv;
pub const EvalSession = const_domain.EvalSession;
pub const Budget = const_domain.Budget;
pub const ExprEvaluator = const_domain.ExprEvaluator;
pub const SideEffectFact = side_effect.SideEffectFact;
pub const SideEffectKind = side_effect.SideEffectKind;
pub const MatchResult = pattern.MatchResult;
pub const PatternUsefulness = pattern.PatternUsefulness;
pub const PatternContext = pattern.PatternContext;
pub const MatchCaseDecision = pattern.MatchCaseDecision;
pub const CallableDef = flow.CallableDef;
pub const FlowArtifacts = flow.FlowArtifacts;

test {
    _ = cfg;
    _ = const_domain;
    _ = def_use;
    _ = flow;
    _ = pattern;
    _ = side_effect;
}

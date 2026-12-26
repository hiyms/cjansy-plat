// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 内置规则与集合静态表、按标识与 cjc kind 查询、集合展开与活跃规则计算。

const std = @import("std");
const api = @import("api.zig");
const config_mod = @import("config.zig");
const decl_rules = @import("rules/decl.zig");
const expand_rules = @import("rules/expand.zig");
const flow_rules = @import("rules/flow.zig");
const lex_rules = @import("rules/lex.zig");
const naming_rules = @import("rules/naming.zig");
const package_rules = @import("rules/package.zig");
const parse_rules = @import("rules/parse.zig");
const resolve_rules = @import("rules/resolve.zig");
const typeck_rules = @import("rules/typeck.zig");
const var_rules = @import("rules/var.zig");

const Config = config_mod.Config;
const LintError = api.LintError;
const Rule = api.Rule;
const Set = api.Set;

/// 内置集合的完整标识；全部以 `opencj::set_` 开头且只包含一个 `::`。
pub const SetName = struct {
    pub const default = "opencj::set_default";
    pub const dead_code = "opencj::set_dead_code";
    pub const refactor = "opencj::set_refactor";
    pub const readability = "opencj::set_readability";
};

const confusing_newline_callbacks: Rule.Callbacks = .{};
const redundant_modifier_callbacks: Rule.Callbacks = .{};
const unsecure_unicode_callbacks: Rule.Callbacks = .{};
const ignore_open_callbacks: Rule.Callbacks = .{ .onDecl = decl_rules.onDecl };
const conflict_import_callbacks: Rule.Callbacks = .{ .onResolve = resolve_rules.onResolveImports };
const shadowed_import_callbacks: Rule.Callbacks = .{ .onResolve = resolve_rules.onResolveImports };
const macro_usage_callbacks: Rule.Callbacks = .{ .onExpand = expand_rules.onExpand };
const capture_shadow_callbacks: Rule.Callbacks = .{ .onTypeck = typeck_rules.onTypeckCaptureShadow };
const declaration_usage_callbacks: Rule.Callbacks = .{ .onTypeck = typeck_rules.onTypeckDeclarationUsage };
const unreachable_pattern_callbacks: Rule.Callbacks = .{ .onTypeck = typeck_rules.onTypeckUnreachablePattern };
const float_literal_callbacks: Rule.Callbacks = .{ .onTypeck = typeck_rules.onTypeckFloatLiteral };
const useless_exception_callbacks: Rule.Callbacks = .{ .onTypeck = typeck_rules.onTypeckUselessException };
const typealias_type_params_callbacks: Rule.Callbacks = .{ .onTypeck = typeck_rules.onTypeckTypeAliasTypeParams };
const unused_import_callbacks: Rule.Callbacks = .{ .onPackage = package_rules.onPackage };
const unused_variable_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnusedVariable };
const unused_function_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnusedFunction };
const unused_function_main_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnusedFunctionMain };
const unused_expression_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnusedExpression };
const unused_operator_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnusedOperatorResult };
const unreachable_block_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnreachableBlockInExpression };
const unreachable_expression_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnreachableExpression };
const unreachable_expression_hint_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnreachableExpressionHint };
const unreachable_subexpression_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnreachableSubexpression };
const unreachable_function_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnreachableFunction };
const unreachable_pattern_chir_callbacks: Rule.Callbacks = .{ .onFlow = flow_rules.onFlowUnreachablePatternChir };
const const_naming_callbacks: Rule.Callbacks = .{ .onPackage = naming_rules.onPackageConstNaming };
const type_naming_callbacks: Rule.Callbacks = .{ .onPackage = naming_rules.onPackageTypeNaming };
const lower_camel_naming_callbacks: Rule.Callbacks = .{ .onPackage = naming_rules.onPackageLowerCamelNaming };
const redundant_var_callbacks: Rule.Callbacks = .{ .onFlow = var_rules.onFlowRedundantVar };

/// 内置规则静态表；各规则批次按规则标识追加条目，`.lex` 与 `.parse` 规则不设置阶段回调。
const builtin_rules_storage = [_]Rule{
    .{
        .meta = .{
            .id = api.RuleId.style_confusing_newline.text(),
            .cjc_kind = "parse_nl_warning",
            .cjc_warn_group = "parser",
            .category = .style,
            .sets = &.{ SetName.default, SetName.readability },
            .min_phase = .parse,
            .fixable = true,
        },
        .callbacks = &confusing_newline_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.style_redundant_modifier.text(),
            .cjc_kind = "parse_redundant_modifier",
            .cjc_warn_group = "parser",
            .category = .style,
            .sets = &.{ SetName.default, SetName.refactor, SetName.readability },
            .min_phase = .parse,
            .fixable = true,
        },
        .callbacks = &redundant_modifier_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.style_unsecure_unicode.text(),
            .cjc_kind = "lex_unsecure_unicode",
            .cjc_warn_group = "parser",
            .category = .style,
            .sets = &.{ SetName.default, SetName.readability },
            .min_phase = .lex,
            .fixable = true,
        },
        .callbacks = &unsecure_unicode_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_ignore_open.text(),
            .cjc_kind = "sema_ignore_open",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.refactor, SetName.readability },
            .min_phase = .decl,
            .fixable = true,
        },
        .callbacks = &ignore_open_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_conflict_import.text(),
            .cjc_kind = "package_conflict_import",
            .cjc_warn_group = "package-import",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.refactor, SetName.readability },
            .min_phase = .resolve,
            .fixable = true,
        },
        .callbacks = &conflict_import_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_shadowed_import.text(),
            .cjc_kind = "package_shadowed_import",
            .cjc_warn_group = "package-import",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.refactor, SetName.readability },
            .min_phase = .resolve,
            .fixable = true,
        },
        .callbacks = &shadowed_import_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.deprecated_macro_usage.text(),
            .cjc_kind = "macro_is_deprecated_warning",
            .cjc_warn_group = "deprecated",
            .category = .deprecated,
            .sets = &.{ SetName.default, SetName.refactor },
            .min_phase = .expand,
        },
        .callbacks = &macro_usage_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_capture_shadow_variable.text(),
            .cjc_kind = "sema_capture_has_shadow_variable",
            .cjc_warn_group = "semantics",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.refactor, SetName.readability },
            .min_phase = .typeck,
        },
        .callbacks = &capture_shadow_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.deprecated_declaration_usage.text(),
            .cjc_kind = "sema_deprecated_warning",
            .cjc_warn_group = "deprecated",
            .category = .deprecated,
            .sets = &.{ SetName.default, SetName.refactor },
            .min_phase = .typeck,
        },
        .callbacks = &declaration_usage_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_unreachable_pattern_sema.text(),
            .cjc_kind = "sema_unreachable_pattern",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .typeck,
            .fixable = true,
        },
        .callbacks = &unreachable_pattern_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_float_literal_too_small.text(),
            .cjc_kind = "sema_float_literal_too_small",
            .cjc_warn_group = "ungrouped",
            .category = .suspicious,
            .sets = &.{SetName.default},
            .min_phase = .typeck,
        },
        .callbacks = &float_literal_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_useless_exception_type.text(),
            .cjc_kind = "sema_useless_exception_type",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .typeck,
            .fixable = true,
        },
        .callbacks = &useless_exception_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.unused_typealias_type_parameters.text(),
            .cjc_kind = "typealias_unused_type_parameters",
            .cjc_warn_group = "unused",
            .category = .unused,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .typeck,
            .fixable = true,
        },
        .callbacks = &typealias_type_params_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.unused_import.text(),
            .cjc_kind = "sema_unused_import",
            .cjc_warn_group = "unused",
            .category = .unused,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .package,
            .fixable = true,
        },
        .callbacks = &unused_import_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.unused_variable.text(),
            .cjc_kind = "chir_dce_unused_variable",
            .cjc_warn_group = "unused",
            .category = .unused,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &unused_variable_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.unused_function.text(),
            .cjc_kind = "chir_dce_unused_function",
            .cjc_warn_group = "unused",
            .category = .unused,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &unused_function_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.unused_function_main.text(),
            .cjc_kind = "chir_dce_unused_function_main",
            .cjc_warn_group = "unused-main",
            .cjc_warn_group_aliases = &.{"unused"},
            .category = .unused,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
        },
        .callbacks = &unused_function_main_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.unused_expression.text(),
            .cjc_kind = "chir_dce_unused_expression",
            .cjc_warn_group = "unused",
            .category = .unused,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &unused_expression_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.unused_operator_result.text(),
            .cjc_kind = "chir_dce_unused_operator",
            .cjc_warn_group = "unused",
            .category = .unused,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &unused_operator_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_unreachable_block_in_expression.text(),
            .cjc_kind = "chir_dce_unreachable_block_in_expression",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &unreachable_block_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_unreachable_expression.text(),
            .cjc_kind = "chir_dce_unreachable_expression",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
        },
        .callbacks = &unreachable_expression_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_unreachable_expression_hint.text(),
            .cjc_kind = "chir_dce_unreachable_expression_hint",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &unreachable_expression_hint_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_unreachable_subexpression.text(),
            .cjc_kind = "chir_dce_unreachable",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
        },
        .callbacks = &unreachable_subexpression_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_unreachable_function.text(),
            .cjc_kind = "chir_dce_unreachable_function",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
        },
        .callbacks = &unreachable_function_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_unreachable_pattern_chir.text(),
            .cjc_kind = "chir_unreachable_pattern",
            .cjc_warn_group = "unused",
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.dead_code },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &unreachable_pattern_chir_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.style_const_naming.text(),
            .cjc_kind = null,
            .cjc_warn_group = null,
            .category = .style,
            .sets = &.{ SetName.default, SetName.readability },
            .min_phase = .package,
            .fixable = true,
        },
        .callbacks = &const_naming_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.style_type_naming.text(),
            .cjc_kind = null,
            .cjc_warn_group = null,
            .category = .style,
            .sets = &.{ SetName.default, SetName.readability },
            .min_phase = .package,
            .fixable = true,
        },
        .callbacks = &type_naming_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.style_lower_camel_naming.text(),
            .cjc_kind = null,
            .cjc_warn_group = null,
            .category = .style,
            .sets = &.{ SetName.default, SetName.readability },
            .min_phase = .package,
            .fixable = true,
        },
        .callbacks = &lower_camel_naming_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
    .{
        .meta = .{
            .id = api.RuleId.suspicious_redundant_var.text(),
            .cjc_kind = null,
            .cjc_warn_group = null,
            .category = .suspicious,
            .sets = &.{ SetName.default, SetName.refactor },
            .min_phase = .flow,
            .fixable = true,
        },
        .callbacks = &redundant_var_callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    },
};

/// 内置集合静态表；集合成员可引用类别或具体规则标识，不允许嵌套集合。
const builtin_sets_storage = [_]Set{
    .{
        .name = SetName.default,
        .members = &.{
            .{ .category = .unused },
            .{ .category = .suspicious },
            .{ .category = .deprecated },
            .{ .category = .style },
        },
    },
    .{
        .name = SetName.dead_code,
        .members = &.{
            .{ .category = .unused },
            .{ .rule = api.RuleId.suspicious_unreachable_block_in_expression.text() },
            .{ .rule = api.RuleId.suspicious_unreachable_pattern_chir.text() },
            .{ .rule = api.RuleId.suspicious_unreachable_pattern_sema.text() },
            .{ .rule = api.RuleId.suspicious_unreachable_expression.text() },
            .{ .rule = api.RuleId.suspicious_unreachable_expression_hint.text() },
            .{ .rule = api.RuleId.suspicious_unreachable_subexpression.text() },
            .{ .rule = api.RuleId.suspicious_unreachable_function.text() },
            .{ .rule = api.RuleId.suspicious_useless_exception_type.text() },
        },
    },
    .{
        .name = SetName.refactor,
        .members = &.{
            .{ .category = .deprecated },
            .{ .rule = api.RuleId.suspicious_conflict_import.text() },
            .{ .rule = api.RuleId.suspicious_shadowed_import.text() },
            .{ .rule = api.RuleId.suspicious_capture_shadow_variable.text() },
            .{ .rule = api.RuleId.suspicious_ignore_open.text() },
            .{ .rule = api.RuleId.style_redundant_modifier.text() },
            .{ .rule = api.RuleId.suspicious_redundant_var.text() },
        },
    },
    .{
        .name = SetName.readability,
        .members = &.{
            .{ .category = .style },
            .{ .rule = api.RuleId.suspicious_capture_shadow_variable.text() },
            .{ .rule = api.RuleId.suspicious_conflict_import.text() },
            .{ .rule = api.RuleId.suspicious_shadowed_import.text() },
            .{ .rule = api.RuleId.suspicious_ignore_open.text() },
        },
    },
};

/// 统计 `::` 在文本中出现的次数，用于编译期校验标识格式。
fn countDoubleColon(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i + 1 < text.len) : (i += 1) {
        if (text[i] == ':' and text[i + 1] == ':') {
            count += 1;
            i += 1;
        }
    }
    return count;
}

comptime {
    @setEvalBranchQuota(50000);
    const rules = builtin_rules_storage;
    const sets = builtin_sets_storage;

    // 规则模块导出的标识必须与 api.RuleId 单一来源一致；flow 与 lex 模块不直接引用
    // api.RuleId，因此在这里用编译期检查防止两侧拼写漂移。
    const module_rule_ids = [_]struct { actual: []const u8, expected: []const u8 }{
        .{ .actual = lex_rules.rule_id, .expected = api.RuleId.style_unsecure_unicode.text() },
        .{ .actual = parse_rules.confusing_newline_rule_id, .expected = api.RuleId.style_confusing_newline.text() },
        .{ .actual = parse_rules.redundant_modifier_rule_id, .expected = api.RuleId.style_redundant_modifier.text() },
        .{ .actual = decl_rules.rule_id, .expected = api.RuleId.suspicious_ignore_open.text() },
        .{ .actual = resolve_rules.conflict_import_rule_id, .expected = api.RuleId.suspicious_conflict_import.text() },
        .{ .actual = resolve_rules.shadowed_import_rule_id, .expected = api.RuleId.suspicious_shadowed_import.text() },
        .{ .actual = expand_rules.rule_id, .expected = api.RuleId.deprecated_macro_usage.text() },
        .{ .actual = typeck_rules.capture_rule_id, .expected = api.RuleId.suspicious_capture_shadow_variable.text() },
        .{ .actual = typeck_rules.declaration_usage_rule_id, .expected = api.RuleId.deprecated_declaration_usage.text() },
        .{ .actual = typeck_rules.unreachable_pattern_rule_id, .expected = api.RuleId.suspicious_unreachable_pattern_sema.text() },
        .{ .actual = typeck_rules.float_literal_rule_id, .expected = api.RuleId.suspicious_float_literal_too_small.text() },
        .{ .actual = typeck_rules.useless_exception_rule_id, .expected = api.RuleId.suspicious_useless_exception_type.text() },
        .{ .actual = typeck_rules.typealias_type_params_rule_id, .expected = api.RuleId.unused_typealias_type_parameters.text() },
        .{ .actual = package_rules.rule_id, .expected = api.RuleId.unused_import.text() },
        .{ .actual = flow_rules.unused_variable_rule_id, .expected = api.RuleId.unused_variable.text() },
        .{ .actual = flow_rules.unused_function_rule_id, .expected = api.RuleId.unused_function.text() },
        .{ .actual = flow_rules.unused_function_main_rule_id, .expected = api.RuleId.unused_function_main.text() },
        .{ .actual = flow_rules.unused_expression_rule_id, .expected = api.RuleId.unused_expression.text() },
        .{ .actual = flow_rules.unused_operator_result_rule_id, .expected = api.RuleId.unused_operator_result.text() },
        .{ .actual = flow_rules.unreachable_block_in_expression_rule_id, .expected = api.RuleId.suspicious_unreachable_block_in_expression.text() },
        .{ .actual = flow_rules.unreachable_expression_rule_id, .expected = api.RuleId.suspicious_unreachable_expression.text() },
        .{ .actual = flow_rules.unreachable_expression_hint_rule_id, .expected = api.RuleId.suspicious_unreachable_expression_hint.text() },
        .{ .actual = flow_rules.unreachable_subexpression_rule_id, .expected = api.RuleId.suspicious_unreachable_subexpression.text() },
        .{ .actual = flow_rules.unreachable_function_rule_id, .expected = api.RuleId.suspicious_unreachable_function.text() },
        .{ .actual = flow_rules.unreachable_pattern_chir_rule_id, .expected = api.RuleId.suspicious_unreachable_pattern_chir.text() },
        .{ .actual = naming_rules.const_rule_id, .expected = api.RuleId.style_const_naming.text() },
        .{ .actual = naming_rules.type_rule_id, .expected = api.RuleId.style_type_naming.text() },
        .{ .actual = naming_rules.lower_camel_rule_id, .expected = api.RuleId.style_lower_camel_naming.text() },
        .{ .actual = var_rules.rule_id, .expected = api.RuleId.suspicious_redundant_var.text() },
    };
    for (module_rule_ids) |entry| {
        if (!std.mem.eql(u8, entry.actual, entry.expected))
            @compileError("规则模块导出的规则标识与 api.RuleId 不一致");
    }

    const rule_field_names = @typeInfo(api.RuleId).@"enum".field_names;
    if (rules.len != rule_field_names.len) @compileError("内置规则表条数与 api.RuleId 不一致");
    for (rule_field_names) |field_name| {
        const expected_id = @field(api.RuleId, field_name).text();
        var found = false;
        for (rules) |rule| {
            if (std.mem.eql(u8, rule.meta.id, expected_id)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError("api.RuleId 登记的规则未出现在内置规则表");
    }
    for (rules, 0..) |rule, i| {
        if (rule.meta.id.len == 0) @compileError("规则标识不能为空");
        if (countDoubleColon(rule.meta.id) != 1) @compileError("规则标识必须只包含一个 ::");
        const category_prefix = rule.meta.category.name();
        if (!std.mem.startsWith(u8, rule.meta.id, category_prefix) or
            rule.meta.id.len <= category_prefix.len + 1 or
            rule.meta.id[category_prefix.len] != '_')
            @compileError("规则标识必须以类别名加 _ 起头且包含非空规则名");
        if (rule.meta.min_phase == .lex or rule.meta.min_phase == .parse) {
            if (rule.callbacks.init != null or rule.callbacks.onDecl != null or
                rule.callbacks.onResolve != null or rule.callbacks.onExpand != null or rule.callbacks.onTypeck != null or
                rule.callbacks.onPackage != null or rule.callbacks.onFlow != null or rule.callbacks.finish != null)
                @compileError("lex 与 parse 规则不能设置阶段回调");
        } else {
            const has_phase_callback = switch (rule.meta.min_phase) {
                .decl => rule.callbacks.onDecl != null,
                .resolve => rule.callbacks.onResolve != null,
                .expand => rule.callbacks.onExpand != null,
                .typeck => rule.callbacks.onTypeck != null,
                .package => rule.callbacks.onPackage != null,
                .flow => rule.callbacks.onFlow != null,
                .lex, .parse => unreachable,
            };
            if (!has_phase_callback) @compileError("规则的 min_phase 必须具有对应阶段回调");
        }
        if (rule.meta.cjc_kind) |kind| {
            if (kind.len == 0) @compileError("规则 cjc_kind 不能为空");
            const group = rule.meta.cjc_warn_group orelse @compileError("有 cjc_kind 的规则必须设置 cjc_warn_group");
            if (group.len == 0) @compileError("规则 cjc_warn_group 不能为空");
        } else if (rule.meta.cjc_warn_group != null) {
            @compileError("无 cjc_kind 的规则不能设置 cjc_warn_group");
        }
        if (rule.meta.cjc_warn_group_aliases.len > 0 and rule.meta.cjc_warn_group == null)
            @compileError("设置 cjc_warn_group_aliases 的规则必须设置 cjc_warn_group");
        for (rule.meta.cjc_warn_group_aliases) |alias| {
            if (alias.len == 0) @compileError("规则 cjc_warn_group_aliases 不能包含空串");
        }
        if (rule.meta.default_level != .warning) @compileError("内置规则默认级别必须为 warning");
        if (!rule.meta.default_enabled) @compileError("内置规则默认必须启用");
        for (rules[i + 1 ..]) |other| {
            if (std.mem.eql(u8, rule.meta.id, other.meta.id)) @compileError("规则标识重复");
            if (rule.meta.cjc_kind) |kind| {
                if (other.meta.cjc_kind) |other_kind| {
                    if (std.mem.eql(u8, kind, other_kind)) @compileError("规则 cjc_kind 重复");
                }
            }
        }
        var has_default = false;
        for (rule.meta.sets) |set_name| {
            var found = false;
            for (sets) |set| {
                if (std.mem.eql(u8, set.name, set_name)) {
                    found = true;
                    if (!setContainsMember(&set, rule)) @compileError("RuleMeta.sets 与集合成员不互逆");
                    break;
                }
            }
            if (!found) @compileError("规则引用了未登记集合");
            if (std.mem.eql(u8, set_name, SetName.default)) has_default = true;
        }
        if (!has_default) @compileError("每条内置规则必须属于默认集合");
    }

    for (sets, 0..) |set, i| {
        if (countDoubleColon(set.name) != 1) @compileError("集合标识必须只包含一个 ::");
        if (!std.mem.startsWith(u8, set.name, "opencj::set_") or set.name.len == "opencj::set_".len)
            @compileError("集合标识必须以 opencj::set_ 起头且包含非空名称");
        if (set.members.len == 0) @compileError("集合成员不能为空");
        for (sets[i + 1 ..]) |other| {
            if (std.mem.eql(u8, set.name, other.name)) @compileError("集合标识重复");
        }
        for (set.members) |member| {
            switch (member) {
                .category => {},
                .rule => |id| {
                    var found = false;
                    for (rules) |rule| {
                        if (std.mem.eql(u8, rule.meta.id, id)) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) @compileError("集合引用了未登记规则");
                },
            }
        }
        for (rules) |rule| {
            var listed = false;
            for (rule.meta.sets) |set_name| {
                if (std.mem.eql(u8, set_name, set.name)) {
                    listed = true;
                    break;
                }
            }
            if (listed != setContainsMember(&set, rule)) @compileError("RuleMeta.sets 与集合成员不互逆");
        }
    }

    const default_set = bySetName(SetName.default) orelse @compileError("缺少默认集合");
    var default_count: usize = 0;
    for (rules) |rule| {
        if (setContainsMember(&default_set, rule)) default_count += 1;
    }
    if (default_count != rules.len) @compileError("默认集合必须覆盖全部内置规则");
}

/// 判断集合成员表是否直接命中给定规则；类别成员按规则类别匹配，规则成员按标识匹配。
fn setContainsMember(set: *const Set, rule: Rule) bool {
    for (set.members) |member| {
        switch (member) {
            .category => |category| {
                if (rule.meta.category == category) return true;
            },
            .rule => |id| {
                if (std.mem.eql(u8, id, rule.meta.id)) return true;
            },
        }
    }
    return false;
}

/// 按规则标识排序生成默认规则集表，使其与默认集合展开结果逐项一致。
const default_rule_set_storage = blk: {
    @setEvalBranchQuota(20000);
    var sorted: [builtin_rules_storage.len]Rule = builtin_rules_storage;
    var i: usize = 1;
    while (i < sorted.len) : (i += 1) {
        const item = sorted[i];
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, item.meta.id, sorted[j - 1].meta.id)) : (j -= 1) {
            sorted[j] = sorted[j - 1];
        }
        sorted[j] = item;
    }
    break :blk sorted;
};

/// 返回全部内置规则的只读静态切片。
pub fn builtinRules() []const Rule {
    return builtin_rules_storage[0..];
}

/// 返回全部内置集合的只读静态切片。
pub fn builtinSets() []const Set {
    return builtin_sets_storage[0..];
}

/// 按规则标识查找规则；未登记返回 `null`。
pub fn byId(id: []const u8) ?Rule {
    for (builtin_rules_storage) |rule| {
        if (std.mem.eql(u8, rule.meta.id, id)) return rule;
    }
    return null;
}

/// 按 cjc 诊断 kind 查找规则；未登记返回 `null`。
pub fn byCjcKind(kind: []const u8) ?Rule {
    for (builtin_rules_storage) |rule| {
        if (rule.meta.cjc_kind) |rule_kind| {
            if (std.mem.eql(u8, rule_kind, kind)) return rule;
        }
    }
    return null;
}

/// 按集合标识查找内置集合；未登记返回 `null`。
pub fn bySetName(name: []const u8) ?Set {
    for (builtin_sets_storage) |set| {
        if (std.mem.eql(u8, set.name, name)) return set;
    }
    return null;
}

/// 判断给定规则是否属于指定集合；集合成员中的类别按该类别全部规则展开。
pub fn setContains(set: *const Set, registry: *const RuleRegistry, rule_id: []const u8) bool {
    const rule = registry.byId(rule_id) orelse return false;
    for (set.members) |member| {
        switch (member) {
            .category => |category| {
                if (rule.meta.category == category) return true;
            },
            .rule => |id| {
                if (std.mem.eql(u8, id, rule.meta.id)) return true;
            },
        }
    }
    return false;
}

/// 把集合成员按规则标识展开并去重，返回按标识排序的规则切片；内存由 `alloc` 分配，调用者释放。
pub fn expandSet(
    alloc: std.mem.Allocator,
    set: *const Set,
    registry: *const RuleRegistry,
) LintError![]const Rule {
    const all_rules = try registry.allRules(alloc);
    defer alloc.free(all_rules);

    var list: std.ArrayListUnmanaged(Rule) = .empty;
    errdefer list.deinit(alloc);

    for (set.members) |member| {
        switch (member) {
            .category => |category| {
                for (all_rules) |rule| {
                    if (rule.meta.category == category) try appendUniqueRule(alloc, &list, rule);
                }
            },
            .rule => |id| {
                if (registry.byId(id)) |rule| try appendUniqueRule(alloc, &list, rule);
            },
        }
    }

    std.mem.sort(Rule, list.items, {}, ruleLessThan);
    return list.toOwnedSlice(alloc);
}

/// 返回默认规则集：全部内置规则，默认均为 `.warning`，按规则标识排序且与默认集合展开一致。
pub fn defaultRuleSet() []const Rule {
    return default_rule_set_storage[0..];
}

/// 根据配置计算本次会话的活跃规则列表；内存由 `alloc` 分配，调用者释放。
///
/// 路径覆盖需诊断文件路径，`activeRules` 无文件上下文，按 `path = null` 计算基础活跃集合。
/// 当前 `Session` 调度时由 `runner.runPhaseWithRules` 按规则逐条判定配置级别，不经过本入口；
/// 函数保留供调用方与测试过滤规则使用。
pub fn activeRules(
    alloc: std.mem.Allocator,
    rules: []const Rule,
    config: *const Config,
) LintError![]const Rule {
    var list: std.ArrayListUnmanaged(Rule) = .empty;
    errdefer list.deinit(alloc);
    for (rules) |rule| {
        if (config.effectiveLevel(&rule.meta, null) == null) continue;
        try list.append(alloc, rule);
    }
    return list.toOwnedSlice(alloc);
}

/// 规则注册表：内置静态表加可选的外部规则切片。
pub const RuleRegistry = struct {
    builtin: []const Rule,
    dynamic: []const Rule = &.{},

    /// 以内置规则表初始化；不拥有 `builtin` 与 `dynamic` 的内存。
    pub fn init(builtin: []const Rule) RuleRegistry {
        return .{ .builtin = builtin };
    }

    /// 按规则标识查找；动态规则优先，未登记返回 `null`。
    pub fn byId(self: *const RuleRegistry, id: []const u8) ?Rule {
        for (self.dynamic) |rule| {
            if (std.mem.eql(u8, rule.meta.id, id)) return rule;
        }
        for (self.builtin) |rule| {
            if (std.mem.eql(u8, rule.meta.id, id)) return rule;
        }
        return null;
    }

    /// 按 cjc 诊断 kind 查找；动态规则优先，未登记返回 `null`。
    pub fn byCjcKind(self: *const RuleRegistry, kind: []const u8) ?Rule {
        for (self.dynamic) |rule| {
            if (rule.meta.cjc_kind) |rule_kind| {
                if (std.mem.eql(u8, rule_kind, kind)) return rule;
            }
        }
        for (self.builtin) |rule| {
            if (rule.meta.cjc_kind) |rule_kind| {
                if (std.mem.eql(u8, rule_kind, kind)) return rule;
            }
        }
        return null;
    }

    /// 校验规则注册表可执行性：动态规则只允许纯诊断规则，禁止设置 `fixable = true`，
    /// 因为 quickFix 方案表只覆盖内置规则；违反时返回 `error.InvalidRuleState`。
    pub fn validate(self: *const RuleRegistry) LintError!void {
        for (self.dynamic) |rule| {
            if (rule.meta.fixable) return error.InvalidRuleState;
        }
    }

    /// 校验注册表后返回合并后的只读规则切片；内存由 `alloc` 分配，调用者释放。
    pub fn allRules(self: *const RuleRegistry, alloc: std.mem.Allocator) LintError![]const Rule {
        try self.validate();
        if (self.dynamic.len == 0) return alloc.dupe(Rule, self.builtin);
        if (self.builtin.len == 0) return alloc.dupe(Rule, self.dynamic);
        const out = try alloc.alloc(Rule, self.builtin.len + self.dynamic.len);
        @memcpy(out[0..self.dynamic.len], self.dynamic);
        @memcpy(out[self.dynamic.len..], self.builtin);
        return out;
    }

    /// 汇总当前配置下本注册表全部活跃规则的元数据版本号之和，供缓存键判定规则版本变化。
    pub fn versionSum(self: *const RuleRegistry, config: *const Config) u64 {
        var sum: u64 = 0;
        for (self.builtin) |rule| {
            if (config.effectiveLevel(&rule.meta, null) != null) sum +%= rule.meta.version;
        }
        for (self.dynamic) |rule| {
            if (config.effectiveLevel(&rule.meta, null) != null) sum +%= rule.meta.version;
        }
        return sum;
    }
};

/// 在集合展开列表中去重追加规则。
fn appendUniqueRule(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged(Rule), rule: Rule) LintError!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing.meta.id, rule.meta.id)) return;
    }
    try list.append(alloc, rule);
}

/// 按规则标识排序的比较函数。
fn ruleLessThan(_: void, a: Rule, b: Rule) bool {
    return std.mem.lessThan(u8, a.meta.id, b.meta.id);
}

test "内置集合表与动态规则的表查询、展开及活跃规则过滤" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try std.testing.expectEqual(@as(usize, 29), builtinRules().len);
    try std.testing.expectEqual(@as(usize, 4), builtinSets().len);
    try std.testing.expectEqual(@as(usize, 29), defaultRuleSet().len);
    try std.testing.expect(bySetName(SetName.default) != null);
    try std.testing.expect(bySetName(SetName.dead_code) != null);
    try std.testing.expect(bySetName(SetName.refactor) != null);
    try std.testing.expect(bySetName(SetName.readability) != null);
    try std.testing.expect(bySetName("opencj::set_missing") == null);
    const unsecure = byId("opencj::style_unsecure_unicode").?;
    try std.testing.expectEqual(api.Category.style, unsecure.meta.category);
    try std.testing.expectEqual(api.Phase.lex, unsecure.meta.min_phase);
    try std.testing.expectEqualStrings("lex_unsecure_unicode", unsecure.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("parser", unsecure.meta.cjc_warn_group.?);
    try std.testing.expectEqual(byCjcKind("lex_unsecure_unicode").?.meta.id, unsecure.meta.id);
    try std.testing.expect(byCjcKind("chir_dce_missing") == null);
    const confusing_newline = byId("opencj::style_confusing_newline").?;
    try std.testing.expectEqual(api.Phase.parse, confusing_newline.meta.min_phase);
    try std.testing.expectEqualStrings("parse_nl_warning", confusing_newline.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("parser", confusing_newline.meta.cjc_warn_group.?);
    try std.testing.expectEqual(confusing_newline.meta.id, byCjcKind("parse_nl_warning").?.meta.id);
    const redundant_modifier = byId("opencj::style_redundant_modifier").?;
    try std.testing.expectEqual(api.Phase.parse, redundant_modifier.meta.min_phase);
    try std.testing.expectEqualStrings("parse_redundant_modifier", redundant_modifier.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("parser", redundant_modifier.meta.cjc_warn_group.?);
    try std.testing.expectEqual(redundant_modifier.meta.id, byCjcKind("parse_redundant_modifier").?.meta.id);
    const ignore_open = byId("opencj::suspicious_ignore_open").?;
    try std.testing.expectEqual(api.Phase.decl, ignore_open.meta.min_phase);
    try std.testing.expectEqualStrings("sema_ignore_open", ignore_open.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("unused", ignore_open.meta.cjc_warn_group.?);
    try std.testing.expectEqual(ignore_open.meta.id, byCjcKind("sema_ignore_open").?.meta.id);
    const conflict_import = byId("opencj::suspicious_conflict_import").?;
    try std.testing.expectEqual(api.Phase.resolve, conflict_import.meta.min_phase);
    try std.testing.expectEqualStrings("package_conflict_import", conflict_import.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("package-import", conflict_import.meta.cjc_warn_group.?);
    try std.testing.expectEqual(conflict_import.meta.id, byCjcKind("package_conflict_import").?.meta.id);
    const shadowed_import = byId("opencj::suspicious_shadowed_import").?;
    try std.testing.expectEqual(api.Phase.resolve, shadowed_import.meta.min_phase);
    try std.testing.expectEqualStrings("package_shadowed_import", shadowed_import.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("package-import", shadowed_import.meta.cjc_warn_group.?);
    try std.testing.expectEqual(shadowed_import.meta.id, byCjcKind("package_shadowed_import").?.meta.id);
    const macro_usage = byId("opencj::deprecated_macro_usage").?;
    try std.testing.expectEqual(api.Phase.expand, macro_usage.meta.min_phase);
    try std.testing.expectEqualStrings("macro_is_deprecated_warning", macro_usage.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("deprecated", macro_usage.meta.cjc_warn_group.?);
    try std.testing.expectEqual(macro_usage.meta.id, byCjcKind("macro_is_deprecated_warning").?.meta.id);
    try std.testing.expect(ignore_open.callbacks.onDecl != null);
    try std.testing.expect(conflict_import.callbacks.onResolve != null);
    try std.testing.expect(shadowed_import.callbacks.onResolve != null);
    try std.testing.expect(macro_usage.callbacks.onExpand != null);
    const capture_shadow = byId("opencj::suspicious_capture_shadow_variable").?;
    try std.testing.expectEqual(api.Phase.typeck, capture_shadow.meta.min_phase);
    try std.testing.expectEqualStrings("sema_capture_has_shadow_variable", capture_shadow.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("semantics", capture_shadow.meta.cjc_warn_group.?);
    try std.testing.expectEqual(capture_shadow.meta.id, byCjcKind("sema_capture_has_shadow_variable").?.meta.id);
    try std.testing.expect(capture_shadow.callbacks.onTypeck != null);
    const declaration_usage = byId("opencj::deprecated_declaration_usage").?;
    try std.testing.expectEqual(api.Phase.typeck, declaration_usage.meta.min_phase);
    try std.testing.expectEqualStrings("sema_deprecated_warning", declaration_usage.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("deprecated", declaration_usage.meta.cjc_warn_group.?);
    try std.testing.expectEqual(declaration_usage.meta.id, byCjcKind("sema_deprecated_warning").?.meta.id);
    try std.testing.expect(declaration_usage.callbacks.onTypeck != null);
    const unreachable_pattern = byId("opencj::suspicious_unreachable_pattern_sema").?;
    try std.testing.expectEqual(api.Phase.typeck, unreachable_pattern.meta.min_phase);
    try std.testing.expectEqualStrings("sema_unreachable_pattern", unreachable_pattern.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("unused", unreachable_pattern.meta.cjc_warn_group.?);
    try std.testing.expectEqual(unreachable_pattern.meta.id, byCjcKind("sema_unreachable_pattern").?.meta.id);
    try std.testing.expect(unreachable_pattern.callbacks.onTypeck != null);
    const float_literal = byId("opencj::suspicious_float_literal_too_small").?;
    try std.testing.expectEqual(api.Phase.typeck, float_literal.meta.min_phase);
    try std.testing.expectEqualStrings("sema_float_literal_too_small", float_literal.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("ungrouped", float_literal.meta.cjc_warn_group.?);
    try std.testing.expectEqual(float_literal.meta.id, byCjcKind("sema_float_literal_too_small").?.meta.id);
    try std.testing.expect(float_literal.callbacks.onTypeck != null);
    const useless_exception = byId("opencj::suspicious_useless_exception_type").?;
    try std.testing.expectEqual(api.Phase.typeck, useless_exception.meta.min_phase);
    try std.testing.expectEqualStrings("sema_useless_exception_type", useless_exception.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("unused", useless_exception.meta.cjc_warn_group.?);
    try std.testing.expectEqual(useless_exception.meta.id, byCjcKind("sema_useless_exception_type").?.meta.id);
    try std.testing.expect(useless_exception.callbacks.onTypeck != null);
    const typealias_type_params = byId("opencj::unused_typealias_type_parameters").?;
    try std.testing.expectEqual(api.Phase.typeck, typealias_type_params.meta.min_phase);
    try std.testing.expectEqualStrings("typealias_unused_type_parameters", typealias_type_params.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("unused", typealias_type_params.meta.cjc_warn_group.?);
    try std.testing.expectEqual(typealias_type_params.meta.id, byCjcKind("typealias_unused_type_parameters").?.meta.id);
    try std.testing.expect(typealias_type_params.callbacks.onTypeck != null);
    const unused_import = byId("opencj::unused_import").?;
    try std.testing.expectEqual(api.Phase.package, unused_import.meta.min_phase);
    try std.testing.expectEqualStrings("sema_unused_import", unused_import.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("unused", unused_import.meta.cjc_warn_group.?);
    try std.testing.expectEqual(unused_import.meta.id, byCjcKind("sema_unused_import").?.meta.id);
    try std.testing.expect(unused_import.callbacks.onPackage != null);
    const builtin_registry = RuleRegistry.init(builtinRules());
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, unsecure.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.readability).?, &builtin_registry, unsecure.meta.id));
    try std.testing.expect(!setContains(&bySetName(SetName.dead_code).?, &builtin_registry, unsecure.meta.id));
    try std.testing.expect(!setContains(&bySetName(SetName.refactor).?, &builtin_registry, unsecure.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, confusing_newline.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.readability).?, &builtin_registry, confusing_newline.meta.id));
    try std.testing.expect(!setContains(&bySetName(SetName.refactor).?, &builtin_registry, confusing_newline.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, redundant_modifier.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.refactor).?, &builtin_registry, redundant_modifier.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.readability).?, &builtin_registry, redundant_modifier.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, ignore_open.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.refactor).?, &builtin_registry, ignore_open.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.readability).?, &builtin_registry, ignore_open.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, conflict_import.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.refactor).?, &builtin_registry, conflict_import.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.readability).?, &builtin_registry, conflict_import.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, shadowed_import.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.refactor).?, &builtin_registry, shadowed_import.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.readability).?, &builtin_registry, shadowed_import.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, macro_usage.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.refactor).?, &builtin_registry, macro_usage.meta.id));
    try std.testing.expect(!setContains(&bySetName(SetName.readability).?, &builtin_registry, macro_usage.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, capture_shadow.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.refactor).?, &builtin_registry, capture_shadow.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.readability).?, &builtin_registry, capture_shadow.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, declaration_usage.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.refactor).?, &builtin_registry, declaration_usage.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, unreachable_pattern.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.dead_code).?, &builtin_registry, unreachable_pattern.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, float_literal.meta.id));
    try std.testing.expect(!setContains(&bySetName(SetName.dead_code).?, &builtin_registry, float_literal.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, useless_exception.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.dead_code).?, &builtin_registry, useless_exception.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, typealias_type_params.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.dead_code).?, &builtin_registry, typealias_type_params.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.default).?, &builtin_registry, unused_import.meta.id));
    try std.testing.expect(setContains(&bySetName(SetName.dead_code).?, &builtin_registry, unused_import.meta.id));
    try std.testing.expect(!setContains(&bySetName(SetName.readability).?, &builtin_registry, unused_import.meta.id));
    try std.testing.expect(byId("opencj::style_const_naming") != null);
    try std.testing.expect(byId("opencj::style_type_naming") != null);
    try std.testing.expect(byId("opencj::style_lower_camel_naming") != null);
    try std.testing.expect(byId("opencj::suspicious_redundant_var") != null);
    try std.testing.expect(byId("opencj::unused_variable") != null);
    const unused_variable = byId("opencj::unused_variable").?;
    try std.testing.expectEqual(api.Phase.flow, unused_variable.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unused_variable", unused_variable.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("unused", unused_variable.meta.cjc_warn_group.?);
    try std.testing.expectEqual(unused_variable.meta.id, byCjcKind("chir_dce_unused_variable").?.meta.id);
    try std.testing.expect(unused_variable.callbacks.onFlow != null);
    const unused_function = byId("opencj::unused_function").?;
    try std.testing.expectEqual(api.Phase.flow, unused_function.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unused_function", unused_function.meta.cjc_kind.?);
    try std.testing.expect(unused_function.callbacks.onFlow != null);
    const unused_function_main = byId("opencj::unused_function_main").?;
    try std.testing.expectEqual(api.Phase.flow, unused_function_main.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unused_function_main", unused_function_main.meta.cjc_kind.?);
    try std.testing.expect(unused_function_main.callbacks.onFlow != null);
    const unused_expression = byId("opencj::unused_expression").?;
    try std.testing.expectEqual(api.Phase.flow, unused_expression.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unused_expression", unused_expression.meta.cjc_kind.?);
    try std.testing.expect(unused_expression.callbacks.onFlow != null);
    const unused_operator = byId("opencj::unused_operator_result").?;
    try std.testing.expectEqual(api.Phase.flow, unused_operator.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unused_operator", unused_operator.meta.cjc_kind.?);
    try std.testing.expect(unused_operator.callbacks.onFlow != null);
    const unreachable_block = byId("opencj::suspicious_unreachable_block_in_expression").?;
    try std.testing.expectEqual(api.Phase.flow, unreachable_block.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unreachable_block_in_expression", unreachable_block.meta.cjc_kind.?);
    try std.testing.expect(unreachable_block.callbacks.onFlow != null);
    const unreachable_expression = byId("opencj::suspicious_unreachable_expression").?;
    try std.testing.expectEqual(api.Phase.flow, unreachable_expression.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unreachable_expression", unreachable_expression.meta.cjc_kind.?);
    try std.testing.expect(unreachable_expression.callbacks.onFlow != null);
    const unreachable_expression_hint = byId("opencj::suspicious_unreachable_expression_hint").?;
    try std.testing.expectEqual(api.Phase.flow, unreachable_expression_hint.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unreachable_expression_hint", unreachable_expression_hint.meta.cjc_kind.?);
    try std.testing.expect(unreachable_expression_hint.callbacks.onFlow != null);
    const unreachable_subexpression = byId("opencj::suspicious_unreachable_subexpression").?;
    try std.testing.expectEqual(api.Phase.flow, unreachable_subexpression.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unreachable", unreachable_subexpression.meta.cjc_kind.?);
    try std.testing.expect(unreachable_subexpression.callbacks.onFlow != null);
    const unreachable_function = byId("opencj::suspicious_unreachable_function").?;
    try std.testing.expectEqual(api.Phase.flow, unreachable_function.meta.min_phase);
    try std.testing.expectEqualStrings("chir_dce_unreachable_function", unreachable_function.meta.cjc_kind.?);
    try std.testing.expect(unreachable_function.callbacks.onFlow != null);
    const unreachable_pattern_chir = byId("opencj::suspicious_unreachable_pattern_chir").?;
    try std.testing.expectEqual(api.Phase.flow, unreachable_pattern_chir.meta.min_phase);
    try std.testing.expectEqualStrings("chir_unreachable_pattern", unreachable_pattern_chir.meta.cjc_kind.?);
    try std.testing.expect(unreachable_pattern_chir.callbacks.onFlow != null);

    const meta = api.RuleMeta{
        .id = api.RuleId.unused_variable.text(),
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{ SetName.default, SetName.dead_code },
        .min_phase = .flow,
    };
    const callbacks: api.Rule.Callbacks = .{};
    const rule = Rule{
        .meta = meta,
        .callbacks = &callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    };
    const dynamic_rules = [_]Rule{rule};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &dynamic_rules };

    try std.testing.expect(registry.byId(meta.id) != null);
    try std.testing.expect(registry.byCjcKind("chir_dce_unused_variable") != null);
    try std.testing.expect(registry.byId("opencj::unused_missing") == null);
    const all_rules = try registry.allRules(alloc);
    try std.testing.expectEqual(@as(usize, 1), all_rules.len);

    const default_set = bySetName(SetName.default).?;
    try std.testing.expect(setContains(&default_set, &registry, meta.id));
    const expanded = try expandSet(alloc, &default_set, &registry);
    try std.testing.expectEqual(@as(usize, 1), expanded.len);
    try std.testing.expectEqualStrings(meta.id, expanded[0].meta.id);

    const builtin_default = try expandSet(alloc, &bySetName(SetName.default).?, &builtin_registry);
    try std.testing.expectEqual(@as(usize, 29), builtin_default.len);
    const expected_default_order = [_][]const u8{
        declaration_usage.meta.id,
        macro_usage.meta.id,
        confusing_newline.meta.id,
        "opencj::style_const_naming",
        "opencj::style_lower_camel_naming",
        redundant_modifier.meta.id,
        "opencj::style_type_naming",
        unsecure.meta.id,
        capture_shadow.meta.id,
        conflict_import.meta.id,
        float_literal.meta.id,
        ignore_open.meta.id,
        "opencj::suspicious_redundant_var",
        shadowed_import.meta.id,
        unreachable_block.meta.id,
        unreachable_expression.meta.id,
        unreachable_expression_hint.meta.id,
        unreachable_function.meta.id,
        unreachable_pattern_chir.meta.id,
        unreachable_pattern.meta.id,
        unreachable_subexpression.meta.id,
        useless_exception.meta.id,
        unused_expression.meta.id,
        unused_function.meta.id,
        unused_function_main.meta.id,
        unused_import.meta.id,
        unused_operator.meta.id,
        typealias_type_params.meta.id,
        unused_variable.meta.id,
    };
    for (expected_default_order, builtin_default) |expected_id, default_rule_item| {
        try std.testing.expectEqualStrings(expected_id, default_rule_item.meta.id);
    }

    const enabled_rules = try activeRules(alloc, &dynamic_rules, &Config{});
    try std.testing.expectEqual(@as(usize, 1), enabled_rules.len);
    const disabled = Config{ .enabled = false };
    const disabled_rules = try activeRules(alloc, &dynamic_rules, &disabled);
    try std.testing.expectEqual(@as(usize, 0), disabled_rules.len);
}

test "RuleRegistry.validate 拒绍动态规则设置 fixable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const meta = api.RuleMeta{
        .id = "opencj::unused_dynamic_fixable",
        .cjc_kind = null,
        .cjc_warn_group = null,
        .category = .unused,
        .sets = &.{SetName.default},
        .min_phase = .flow,
        .fixable = true,
    };
    const callbacks: api.Rule.Callbacks = .{};
    const rule = Rule{ .meta = meta, .callbacks = &callbacks };
    const dynamic_rules = [_]Rule{rule};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &dynamic_rules };
    try std.testing.expectError(error.InvalidRuleState, registry.validate());
    try std.testing.expectError(error.InvalidRuleState, registry.allRules(alloc));

    const non_fixable_callbacks: api.Rule.Callbacks = .{};
    const allowed_meta = api.RuleMeta{
        .id = "opencj::unused_dynamic_plain",
        .cjc_kind = null,
        .cjc_warn_group = null,
        .category = .unused,
        .sets = &.{SetName.default},
        .min_phase = .flow,
    };
    const allowed_rules = [_]Rule{.{ .meta = allowed_meta, .callbacks = &non_fixable_callbacks }};
    try (RuleRegistry{ .builtin = &.{}, .dynamic = &allowed_rules }).validate();
}

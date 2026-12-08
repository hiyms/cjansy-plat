// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 统一类型应用检查（`TypeApply`）：合并类型位置与表达式位置的泛型实参个数、非泛型实参与裸泛型校验。

const std = @import("std");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;
const TypeId = ids.TypeId;
const TypeListId = ids.TypeListId;

/// 类型实参来源。
pub const ArgSource = union(enum) {
    explicit,
    expected_type: TypeId,
    enclosing_generic,
    infer,
};

/// 类型应用记录。
pub const Applied = struct {
    def: DefId,
    args: TypeListId,
    source: ArgSource,
};

/// 类型应用检查结果。
pub const CheckResult = enum(u8) {
    ok,
    /// 非泛型目标声明却提供了类型实参。
    non_generic_type_args,
    /// 泛型目标声明提供的显式类型实参个数不匹配。
    wrong_type_arg_count,
    /// 泛型类型在不允许省略类型实参的位置裸用。
    bare_generic,
};

/// 判定给定形参个数与实参个数是否合法。
pub inline fn checkArity(
    expected_params: usize,
    given_args: usize,
    allow_inferred_empty: bool,
) CheckResult {
    if (expected_params == 0) {
        return if (given_args == 0) .ok else .non_generic_type_args;
    }
    if (given_args == 0) {
        return if (allow_inferred_empty) .ok else .bare_generic;
    }
    return if (given_args == expected_params) .ok else .wrong_type_arg_count;
}

/// 对目标定义 `def_id` 执行统一类型应用实参个数检查。
pub fn checkTypeApplication(
    db: *Database,
    def_id: DefId,
    given_args: usize,
    allow_inferred_empty: bool,
) PlatformError!CheckResult {
    const entry = db.getDef(def_id) catch return .ok;
    const expected_params = entry.type_param_names.len;
    return checkArity(expected_params, given_args, allow_inferred_empty);
}

test "TypeApply 实参个数与裸泛型判定" {
    try std.testing.expectEqual(CheckResult.ok, checkArity(0, 0, false));
    try std.testing.expectEqual(CheckResult.non_generic_type_args, checkArity(0, 1, false));
    try std.testing.expectEqual(CheckResult.non_generic_type_args, checkArity(0, 2, true));
    try std.testing.expectEqual(CheckResult.bare_generic, checkArity(1, 0, false));
    try std.testing.expectEqual(CheckResult.ok, checkArity(1, 0, true));
    try std.testing.expectEqual(CheckResult.wrong_type_arg_count, checkArity(2, 1, false));
    try std.testing.expectEqual(CheckResult.ok, checkArity(2, 2, false));
}

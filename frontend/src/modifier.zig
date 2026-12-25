// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明修饰符的统一映射：词法标签、CST 标签与标识符上下文关键字到 `common.Modifier`，供语法解析与 HIR 降低共用。

const std = @import("std");
const common = @import("common");

/// 标识符形态修饰符的分类结果。
pub const IdentModifier = enum {
    none,
    common,
    specific,
    late,
};

/// 按长度快速筛选标识符修饰符类别，避免对常规标识符执行多次字符串比较。
pub inline fn classifyIdent(text: []const u8) IdentModifier {
    return switch (text.len) {
        4 => if (std.mem.eql(u8, text, "late")) .late else .none,
        6 => if (std.mem.eql(u8, text, "common")) .common else .none,
        8 => if (std.mem.eql(u8, text, "specific")) .specific else .none,
        else => .none,
    };
}

/// 将 CST 标签映射为关键字类修饰符；`identifier` 形态与其余标签返回 `null`。
pub fn fromSyntaxKind(kind: common.SyntaxKind) ?common.Modifier {
    return switch (kind) {
        .kw_public => .public,
        .kw_private => .private,
        .kw_protected => .protected,
        .kw_internal => .internal,
        .kw_static => .static,
        .kw_open => .open,
        .kw_sealed => .sealed,
        .kw_abstract => .abstract,
        .kw_override => .override,
        .kw_redef => .redef,
        .kw_unsafe => .unsafe,
        .kw_mut => .mut,
        .kw_operator => .operator,
        .kw_const => .const_,
        .kw_common => .common,
        .kw_specific => .specific,
        else => null,
    };
}

/// 将词法标签映射为关键字类修饰符；`identifier` 形态与其余标签返回 `null`。
pub fn fromTokenTag(tag: common.TokenTag) ?common.Modifier {
    const kind = common.toSyntaxKind(tag) orelse return null;
    return fromSyntaxKind(kind);
}

/// 从语法节点叶子标签提取修饰符：仅关键字标签直接映射，`identifier` 形态恒返回 `null`。
///
/// `common`/`specific` 已由词法阶段产出 `kw_common`/`kw_specific`（外部标识符形态也由解析器
/// 改写为对应标签）；`late` 仍以 `.identifier` 形态出现，由降低器在宏声明位置按语法位置识别。
/// 不按标识符文本分类，避免把主构造器名、形参名等 `common`/`specific`/`late` 误判为修饰符。
pub fn fromLeaf(kind: common.SyntaxKind) ?common.Modifier {
    return fromSyntaxKind(kind);
}

test "修饰符映射覆盖关键字标签且不按标识符文本分类" {
    try std.testing.expectEqual(common.Modifier.public, fromTokenTag(.kw_public).?);
    try std.testing.expectEqual(common.Modifier.common, fromTokenTag(.kw_common).?);
    try std.testing.expectEqual(@as(?common.Modifier, null), fromTokenTag(.identifier));
    try std.testing.expectEqual(common.Modifier.common, fromLeaf(.kw_common).?);
    try std.testing.expectEqual(common.Modifier.specific, fromLeaf(.kw_specific).?);
    try std.testing.expectEqual(@as(?common.Modifier, null), fromLeaf(.identifier));
    try std.testing.expectEqual(common.Modifier.const_, fromSyntaxKind(.kw_const).?);
    // 解析阶段仍用 classifyIdent 识别上下文标识符（含 late 修饰符与主构造器名消歧）。
    try std.testing.expectEqual(IdentModifier.late, classifyIdent("late"));
    try std.testing.expectEqual(IdentModifier.common, classifyIdent("common"));
    try std.testing.expectEqual(IdentModifier.specific, classifyIdent("specific"));
    try std.testing.expectEqual(IdentModifier.none, classifyIdent("other"));
}

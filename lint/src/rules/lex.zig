// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 词法阶段规则：不安全 Unicode 码点检测与 `opencj::style_unsecure_unicode` 诊断发射。

const std = @import("std");
const common = @import("common");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const directive_mod = @import("../directive.zig");
const registry_mod = @import("../registry.zig");
const sink_mod = @import("../sink.zig");

const Config = config_mod.Config;
const LintError = api.LintError;
const DirectiveStore = directive_mod.DirectiveStore;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 规则标识，同时作为 `common.Diagnostic.id` 与 `common.DiagnosticSource.linter` 的取值。
pub const rule_id = "opencj::style_unsecure_unicode";

/// 判定给定 Unicode 码点是否属于不安全字符集合。
///
/// 集合覆盖控制图形、私用区、特殊区与附加码点、标签字符、双向格式控制、预置格式控制、
/// 埃及圣书标、印度系辅音连写控制与历史 virama、蒙古与通用变体选择符、表意文字描述字符、
/// 音乐与速记格式控制以及已废弃的替代格式字符。ASCII 与其余合法码点返回 `false`。
pub fn isUnsecureCodepoint(cp: u21) bool {
    if (cp < 0x80) return false;

    // 控制图形、私用区、特殊区与标签字符。
    if (cp >= 0x2400 and cp <= 0x243F) return true;
    if (cp >= 0xE000 and cp <= 0xF8FF) return true;
    if (cp >= 0xF0000 and cp <= 0xFFFFD) return true;
    if (cp >= 0x100000 and cp <= 0x10FFFD) return true;
    if (cp >= 0xFFF0 and cp <= 0xFFFB) return true;
    if (cp >= 0xE0000 and cp <= 0xE007F) return true;

    // 双向格式、预置格式、埃及圣书标与表意文字描述字符。
    if (cp == 0x061C or cp == 0x200E or cp == 0x200F) return true;
    if (cp >= 0x202A and cp <= 0x202E) return true;
    if (cp >= 0x2066 and cp <= 0x2069) return true;
    if (cp >= 0x0600 and cp <= 0x0605) return true;
    if (cp >= 0x13430 and cp <= 0x13438) return true;
    if (cp >= 0x2FF0 and cp <= 0x2FFB) return true;

    // 蒙古与通用变体选择符。
    if (cp >= 0x180B and cp <= 0x180E) return true;
    if (cp >= 0xFE00 and cp <= 0xFE0F) return true;
    if (cp >= 0xE0100 and cp <= 0xE01EF) return true;

    // 音乐、速记格式控制与废弃替代格式。
    if (cp >= 0x1D173 and cp <= 0x1D17A) return true;
    if (cp >= 0x1BCA0 and cp <= 0x1BCA3) return true;
    if (cp >= 0x206A and cp <= 0x206F) return true;

    return switch (cp) {
        // 附加码点与其他不安全字符。
        0xFFFC, 0xFFFD => true,
        0x06DD, 0x070F, 0x0890, 0x0891, 0x110BD, 0x110CD => true,
        0x2D7F, 0x1680, 0x303E, 0xE0001 => true,

        // 印度系辅音连写控制与历史 virama。
        0x0F84, 0x103A, 0x193B, 0xABED, 0x11134 => true,
        0x1107F, 0x094D, 0x09CD, 0x0A4D, 0x0ACD, 0x0B4D, 0x0BCD, 0x0C4D, 0x0CCD => true,
        0x0D3B, 0x0D3C, 0x0D4D, 0x0DCA, 0x0E3A, 0x0E4E, 0x0EBA, 0x1039 => true,
        0x1714, 0x1715, 0x1734, 0x17D1, 0x17D2, 0x1A60, 0x1A7A, 0x1B44 => true,
        0x1BAA, 0x1BAB, 0x1BF2, 0x1BF3, 0xA806, 0xA82C, 0xA8C4, 0xA953 => true,
        0xA9C0, 0xAAF6, 0x10A3F, 0x11046, 0x11070, 0x110B9, 0x11133 => true,
        0x111C0, 0x11235, 0x112EA, 0x1134D, 0x11442, 0x114C2, 0x115BF => true,
        0x1163F, 0x116B6, 0x1172B, 0x11839, 0x1193D, 0x1193E, 0x119E0 => true,
        0x11A34, 0x11A47, 0x11A99, 0x11C3F, 0x11D44, 0x11D45, 0x11D97 => true,

        else => false,
    };
}

/// 检查单个已解码码点并发射 `opencj::style_unsecure_unicode` 诊断。
///
/// 安全码点直接返回；不安全码点按 `byte_range`（该码点 UTF-8 编码的字节区间）发射
/// `unsecure character:\u{<HEX>}`，十六进制码点使用大写并至少补足 4 位。`sink` 负责
/// 级别判定、去重与消息内存托管，调用方不释放诊断消息。
pub fn checkUnsecureUnicode(
    sink: *Sink,
    file: common.FileId,
    cp: u21,
    byte_range: common.TextRange,
) LintError!void {
    if (!isUnsecureCodepoint(cp)) return;

    var message_buffer: [40]u8 = undefined;
    const message = std.fmt.bufPrint(
        &message_buffer,
        "unsecure character:\\u{{{X:0>4}}}",
        .{cp},
    ) catch unreachable;

    try sink.emit(.{
        .rule_id = rule_id,
        .file = file,
        .range = byte_range,
        .message = message,
    });
}

test "isUnsecureCodepoint 覆盖全部不安全集合与相邻安全码点" {
    const unsafe = [_]u21{
        0x2400,  0x243F,  0xE000,  0xF8FF,  0xF0000, 0xFFFFD, 0x100000, 0x10FFFD,
        0xFFF0,  0xFFFB,  0xFFFC,  0xFFFD,  0xE0000, 0xE007F, 0x061C,   0x200E,
        0x200F,  0x202A,  0x202E,  0x2066,  0x2069,  0x206A,  0x206F,   0x0600,
        0x0605,  0x06DD,  0x070F,  0x0890,  0x0891,  0x110BD, 0x110CD,  0x13430,
        0x13438, 0x1107F, 0x094D,  0x09CD,  0x0A4D,  0x0ACD,  0x0B4D,   0x0BCD,
        0x0C4D,  0x0CCD,  0x0D3B,  0x0D3C,  0x0D4D,  0x0DCA,  0x0E3A,   0x0E4E,
        0x0EBA,  0x1039,  0x1714,  0x1715,  0x1734,  0x17D1,  0x17D2,   0x1A60,
        0x1A7A,  0x1B44,  0x1BAA,  0x1BAB,  0x1BF2,  0x1BF3,  0xA806,   0xA82C,
        0xA8C4,  0xA953,  0xA9C0,  0xAAF6,  0x10A3F, 0x11046, 0x11070,  0x110B9,
        0x11133, 0x111C0, 0x11235, 0x112EA, 0x1134D, 0x11442, 0x114C2,  0x115BF,
        0x1163F, 0x116B6, 0x1172B, 0x11839, 0x1193D, 0x1193E, 0x119E0,  0x11A34,
        0x11A47, 0x11A99, 0x11C3F, 0x11D44, 0x11D45, 0x11D97, 0x0F84,   0x103A,
        0x193B,  0xABED,  0x11134, 0x180B,  0x180E,  0xFE00,  0xFE0F,   0xE0100,
        0xE01EF, 0xE0020, 0xE0001, 0x2D7F,  0x1680,  0x2FF0,  0x2FFB,   0x303E,
        0x1D173, 0x1D17A, 0x1BCA0, 0x1BCA3,
    };
    for (unsafe) |cp| {
        try std.testing.expect(isUnsecureCodepoint(cp));
    }

    const safe = [_]u21{
        'A',    0x7F,    0x0080, 0x00A0,   0x00C0,   0x07FF, 0x2440, 0x2D7E,
        0x1681, 0x2029,  0x2065, 0x2070,   0xD7FF,   0xF900, 0xFFEF, 0xFFFE,
        0xFFFF, 0x1F600, 0x4E2D, 0x10FFFE, 0x10FFFF,
    };
    for (safe) |cp| {
        try std.testing.expect(!isUnsecureCodepoint(cp));
    }
}

test "checkUnsecureUnicode 发射规则标识、区间与至少四位大写十六进制文案" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const config: Config = .{};
    const directives: DirectiveStore = .{};
    const registry = RuleRegistry.init(registry_mod.builtinRules());
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = arena.allocator(),
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    const file = common.FileId{ .index = 3, .generation = 1 };

    try checkUnsecureUnicode(&sink, file, 0x4E2D, .{ .start = 0, .end = 3 });
    try checkUnsecureUnicode(&sink, file, 0xFFFD, .{ .start = 4, .end = 7 });
    try checkUnsecureUnicode(&sink, file, 0x1F600, .{ .start = 7, .end = 11 });
    try checkUnsecureUnicode(&sink, file, 0xE0001, .{ .start = 12, .end = 16 });

    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings(rule_id, out.items[0].id.?);
    try std.testing.expectEqual(file, out.items[0].file);
    try std.testing.expectEqual(common.TextRange{ .start = 4, .end = 7 }, out.items[0].range);
    try std.testing.expectEqual(common.Severity.warning, out.items[0].severity);
    try std.testing.expect(common.DiagnosticSource.eql(.{ .linter = rule_id }, out.items[0].source));
    try std.testing.expectEqualStrings("unsecure character:\\u{FFFD}", out.items[0].message);

    try std.testing.expectEqual(file, out.items[1].file);
    try std.testing.expectEqual(common.TextRange{ .start = 12, .end = 16 }, out.items[1].range);
    try std.testing.expectEqualStrings("unsecure character:\\u{E0001}", out.items[1].message);
}

test "规则元数据登记到内置表并可经集合展开" {
    const rule = registry_mod.byId(rule_id) orelse return error.MissingBuiltinRule;
    try std.testing.expectEqualStrings("lex_unsecure_unicode", rule.meta.cjc_kind.?);
    try std.testing.expectEqualStrings("parser", rule.meta.cjc_warn_group.?);
    try std.testing.expectEqual(common.Severity.warning, rule.meta.default_level.toSeverity().?);
    try std.testing.expectEqual(@as(@TypeOf(rule.meta.category), .style), rule.meta.category);
    try std.testing.expectEqual(@as(usize, 2), rule.meta.sets.len);
    try std.testing.expectEqualStrings(registry_mod.SetName.default, rule.meta.sets[0]);
    try std.testing.expectEqualStrings(registry_mod.SetName.readability, rule.meta.sets[1]);
    try std.testing.expect(rule.callbacks.init == null);
    try std.testing.expect(rule.callbacks.finish == null);
}

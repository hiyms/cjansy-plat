// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 编译器属性位字解码；按修订属性位布局解释 64 位位字数组。

const Format = @import("Format.zig").Format;
const std = @import("std");

/// 归一化后的声明属性集合。
pub const Attributes = struct {
    visibility: Format.Visibility = .internal,
    is_static: bool = false,
    is_open: bool = false,
    is_sealed: bool = false,
    is_abstract: bool = false,
    is_override: bool = false,
    is_redef: bool = false,
    is_mut: bool = false,
    is_unsafe: bool = false,
    is_operator: bool = false,
    is_foreign: bool = false,
    is_c: bool = false,
    is_generic: bool = false,
    is_default: bool = false,
    is_macro_func: bool = false,
    is_constructor: bool = false,
    is_primary_constructor: bool = false,
    is_enum_constructor: bool = false,
    is_finalizer: bool = false,
    is_global: bool = false,
    is_intrinsic: bool = false,
    is_annotation_class: bool = false,
    is_experiment_only: bool = false,
    is_common: bool = false,
    is_from_common_part: bool = false,
    is_specific: bool = false,
};

/// 读取 `bit` 位；位下标越界或未登记时返回 `false`。
fn hasBit(words: []const u64, bit: ?u16) bool {
    const index = bit orelse return false;
    const word_index: usize = index / 64;
    if (word_index >= words.len) return false;
    const shift: u6 = @intCast(index % 64);
    return (words[word_index] >> shift) & 1 == 1;
}

/// 按给定布局解码原始位字数组。
pub fn decode(layout: *const Format.AttributeLayout, words: []const u64) Attributes {
    var attrs = Attributes{};
    if (hasBit(words, layout.public_bit)) {
        attrs.visibility = .public;
    } else if (hasBit(words, layout.private_bit)) {
        attrs.visibility = .private;
    } else if (hasBit(words, layout.protected_bit)) {
        attrs.visibility = .protected;
    } else if (hasBit(words, layout.internal_bit)) {
        attrs.visibility = .internal;
    }
    attrs.is_static = hasBit(words, layout.static_bit);
    attrs.is_open = hasBit(words, layout.open_bit);
    attrs.is_sealed = hasBit(words, layout.sealed_bit);
    attrs.is_abstract = hasBit(words, layout.abstract_bit);
    attrs.is_override = hasBit(words, layout.override_bit);
    attrs.is_redef = hasBit(words, layout.redef_bit);
    attrs.is_mut = hasBit(words, layout.mut_bit);
    attrs.is_unsafe = hasBit(words, layout.unsafe_bit);
    attrs.is_operator = hasBit(words, layout.operator_bit);
    attrs.is_foreign = hasBit(words, layout.foreign_bit);
    attrs.is_c = hasBit(words, layout.c_bit);
    attrs.is_generic = hasBit(words, layout.generic_bit);
    attrs.is_default = hasBit(words, layout.default_bit);
    attrs.is_macro_func = hasBit(words, layout.macro_func_bit);
    attrs.is_constructor = hasBit(words, layout.constructor_bit);
    attrs.is_primary_constructor = hasBit(words, layout.primary_constructor_bit);
    attrs.is_enum_constructor = hasBit(words, layout.enum_constructor_bit);
    attrs.is_finalizer = hasBit(words, layout.finalizer_bit);
    attrs.is_global = hasBit(words, layout.global_bit);
    attrs.is_intrinsic = hasBit(words, layout.intrinsic_bit);
    attrs.is_annotation_class = hasBit(words, layout.is_annotation_bit);
    attrs.is_experiment_only = hasBit(words, layout.experiment_only_bit);
    attrs.is_common = hasBit(words, layout.common_bit);
    attrs.is_from_common_part = hasBit(words, layout.from_common_part_bit);
    attrs.is_specific = hasBit(words, layout.specific_bit);
    return attrs;
}

test "属性位解码区分旧版与新版布局" {
    const old_words = [_]u64{ 0, 0 };
    var words = old_words;
    words[42 / 64] |= @as(u64, 1) << (42 % 64);
    const old_attrs = decode(&Format.revisions[0].attrs, &words);
    try std.testing.expect(old_attrs.is_c);
    try std.testing.expectEqual(Format.Visibility.internal, old_attrs.visibility);

    const modern_attrs = decode(&Format.revisions[3].attrs, &words);
    try std.testing.expect(modern_attrs.is_c);

    var pub_words = [_]u64{ 0, 0 };
    pub_words[10 / 64] |= @as(u64, 1) << (10 % 64);
    try std.testing.expectEqual(Format.Visibility.public, decode(&Format.revisions[3].attrs, &pub_words).visibility);
}

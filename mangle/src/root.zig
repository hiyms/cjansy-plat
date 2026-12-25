// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉符号编码与解码库入口。
//!
//! - `mangler`：由声明描述生成 `_C...` 符号，支持名字压缩。
//! - `demangler`：解析 `_C...` 符号并渲染包名、路径、参数与返回类型。
//! - `compress` / `decompress`：`Y<序号编码>` 名字引用的压缩与还原。
//! - `symbol_parse`：压缩与解压缩共用的符号扫描与判定函数。
//! - `ty`：类型描述与类型编码。
//! - `mode`：数据类型与 `this` 的模态编码。
//! - `number`：作用域序号编码与私有文件标识。
//! - `std_pkg`：`std` 包名与两字符短名的双向映射。
//! - `consts`：全部字面前缀、长度常量与运算符成对编码表。

const std = @import("std");

pub const consts = @import("consts.zig");
pub const std_pkg = @import("std_pkg.zig");
pub const number = @import("number.zig");
pub const mode = @import("mode.zig");
pub const ty = @import("ty.zig");
pub const compress = @import("compress.zig");
pub const decompress = @import("decompress.zig");
pub const symbol_parse = @import("symbol_parse.zig");
pub const mangler = @import("mangler.zig");
pub const demangler = @import("demangler.zig");

/// 声明描述与符号编码。
pub const Mangler = mangler.Mangler;
pub const Decl = mangler.Decl;
pub const Body = mangler.Body;
pub const Segment = mangler.Segment;
pub const Name = mangler.Name;
pub const Accessor = mangler.Accessor;
pub const Extend = mangler.Extend;
pub const InitTarget = mangler.InitTarget;
pub const InitFunction = mangler.InitFunction;
pub const operatorCode = consts.operatorCode;

/// 类型描述与类型编码。
pub const Type = ty.Type;
pub const Primitive = ty.Primitive;
pub const Nominal = ty.Nominal;
pub const NominalPrefix = ty.NominalPrefix;
pub const TypeFunc = ty.Func;
pub const TypeOptions = ty.Options;
pub const Generics = ty.Generics;

/// 模态描述。
pub const ModalInfo = mode.Info;
pub const Degree = mode.Degree;

/// 符号解析。
pub const Demangler = demangler.Demangler;
pub const DemangleInfo = demangler.Info;
pub const DemangleKind = demangler.Kind;
pub const DemangleOptions = demangler.Options;
pub const Demangled = demangler.Demangled;

/// 解析一个符号并渲染可读名字。
pub const demangle = demangler.demangle;

/// 按类型解析一个符号。
pub const demangleType = demangler.demangleType;

/// 用给定选项解析一个符号。
pub const demangleWithOptions = demangler.demangleWithOptions;

/// 用给定选项按类型解析一个符号。
pub const demangleTypeWithOptions = demangler.demangleTypeWithOptions;

test "参考实现中的符号往返" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "_CN7default3Box5touchHWLEv",
        "_CN7default3Box2pApsHWlElQlE",
        "_CN7default1AclHCNY_1AE",
        "_CN6pkg_re4mainHRNat5ArrayIRNat6StringEEE10test_inputHY2_E12test_input_3Hl",
        "_CVNad10LoggerImpl3logHCNax6TokensERNat6StringEb$Nad10LoggerImplE$CNbl6LoggerE",
        "_CGV9pkg1.pkg28global_aHv",
    };
    for (cases) |mangled| {
        var result = try demangle(gpa, mangled);
        defer result.deinit();
        try std.testing.expect(result.is_valid);
    }
}

test "生成的符号可被解密回路径与参数" {
    var builder = Mangler.init(std.testing.allocator);
    defer builder.deinit();

    const int64_type = Type{ .kind = .{ .primitive = .int64 } };
    const params = [_]Type{int64_type};
    const symbol = try builder.mangleDecl(.{
        .package = "default",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .identifier = "touch",
        .body = .{ .function = .{ .params = &params } },
    });
    try std.testing.expectEqualStrings("_CN7default3Box5touchHl", symbol);

    const gpa = std.testing.allocator;
    var result = try demangle(gpa, symbol);
    defer result.deinit();
    try std.testing.expect(result.is_valid);
    try std.testing.expectEqualStrings("default", result.package);
    try std.testing.expectEqualStrings("Box::touch(Int64)", result.full_name);
    try std.testing.expect(result.is_function_like);
}

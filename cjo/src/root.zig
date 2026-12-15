// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `cjo` 模块入口：`.cjo` 格式解码、多文件集合与跨包声明引用解析。

const format_mod = @import("Format.zig");
const attrs_mod = @import("Attrs.zig");
const package_path_mod = @import("PackagePath.zig");
const file_mod = @import("File.zig");
const set_mod = @import("Set.zig");

pub const Format = format_mod.Format;
pub const Attrs = attrs_mod;
pub const Attributes = attrs_mod.Attributes;
pub const PackagePath = package_path_mod.PackagePath;
pub const File = file_mod.File;
pub const Decl = file_mod.Decl;
pub const DeclMeta = file_mod.DeclMeta;
pub const Type = file_mod.Type;
pub const DeclRef = file_mod.DeclRef;
pub const DeclDetail = file_mod.DeclDetail;
pub const NominalDetail = file_mod.NominalDetail;
pub const ExtendDetail = file_mod.ExtendDetail;
pub const FuncDetail = file_mod.FuncDetail;
pub const PropDetail = file_mod.PropDetail;
pub const VarDetail = file_mod.VarDetail;
pub const ParamDetail = file_mod.ParamDetail;
pub const TypeAliasDetail = file_mod.TypeAliasDetail;
pub const BuiltinDetail = file_mod.BuiltinDetail;
pub const Generic = file_mod.Generic;
pub const GenericConstraint = file_mod.GenericConstraint;
pub const Annotation = file_mod.Annotation;
pub const AnnotationArg = file_mod.AnnotationArg;
pub const Literal = file_mod.Literal;
pub const ImportSpec = file_mod.ImportSpec;
pub const Set = set_mod.Set;

test {
    _ = format_mod;
    _ = attrs_mod;
    _ = package_path_mod;
    _ = file_mod;
    _ = set_mod;
}

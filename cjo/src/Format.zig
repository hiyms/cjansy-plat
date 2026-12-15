// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `cjo` 格式常量、修订表、属性位布局、枚举归一化与错误集合。

const std = @import("std");

/// 版本三元组与修订配置。
pub const Format = struct {
    /// FlatBuffers 文件标识字节。
    pub const file_identifier = [4]u8{ 'C', 'J', 'O', 'F' };
    /// 当前读取端实现对应的最新版本。
    pub const current: Version = .{ .major = 0, .minor = 3, .patch = 1 };

    /// 格式版本三元组；兼容性只比较 `major` 与 `minor`。
    pub const Version = struct {
        major: u8,
        minor: u8,
        patch: u8,

        /// 返回 `true` 表示版本不低于给定 `major.minor`；不同 major 视为不可比并返回 `false`。
        pub fn atLeast(self: Version, major: u8, minor: u8) bool {
            if (self.major != major) return false;
            return self.minor >= minor;
        }

        /// 返回 `true` 表示版本不高于给定 `major.minor`。
        pub fn atMost(self: Version, major: u8, minor: u8) bool {
            if (self.major != major) return false;
            return self.minor <= minor;
        }

        /// 返回 `true` 表示 `major` 与 `minor` 完全相同。
        pub fn isExactly(self: Version, major: u8, minor: u8) bool {
            return self.major == major and self.minor == minor;
        }
    };

    /// 声明种类；允许 patch 级追加未知取值。
    pub const DeclKind = enum(u16) {
        invalid = 0,
        class_ = 1,
        interface_ = 2,
        func_ = 3,
        prop_ = 4,
        var_ = 5,
        var_with_pattern = 6,
        func_param = 7,
        struct_ = 8,
        enum_ = 9,
        extend_ = 10,
        type_alias = 11,
        generic_param = 12,
        built_in = 13,
        this_param = 14,
        _,

        /// 按原始多态整数值构造声明种类。
        pub fn fromRaw(raw: u16) DeclKind {
            return @fromBackingInt(raw);
        }
    };

    /// 语义类型种类；允许 patch 级追加未知取值。
    pub const TypeKind = enum(u16) {
        invalid = 0,
        unit = 1,
        int8 = 2,
        int16 = 3,
        int32 = 4,
        int64 = 5,
        int_native = 6,
        uint8 = 7,
        uint16 = 8,
        uint32 = 9,
        uint64 = 10,
        uint_native = 11,
        float16 = 12,
        float32 = 13,
        float64 = 14,
        rune = 15,
        nothing = 16,
        bool_ = 17,
        tuple = 18,
        enum_ = 19,
        func_ = 20,
        struct_ = 21,
        array = 22,
        varray = 23,
        cpointer = 24,
        cstring = 25,
        class_ = 26,
        interface_ = 27,
        type_alias = 28,
        generic = 29,
        _,

        /// 按原始多态整数值构造类型种类。
        pub fn fromRaw(raw: u16) TypeKind {
            return @fromBackingInt(raw);
        }
    };

    /// 包种类；允许 patch 级追加未知取值。
    pub const PackageKind = enum(u8) {
        normal = 0,
        macro = 1,
        foreign = 2,
        mock = 3,
        _,

        /// 按原始整数值构造包种类。
        pub fn fromRaw(raw: u8) PackageKind {
            return @fromBackingInt(raw);
        }
    };

    /// 包访问级别。
    pub const PackageAccess = enum {
        public,
        protected,
        internal,
    };

    /// 声明可见性。
    pub const Visibility = enum(u8) {
        private,
        internal,
        protected,
        public,

        /// 合并两个可见性，返回更严格的一项。
        pub fn min(a: Visibility, b: Visibility) Visibility {
            return if (@backingInt(a) <= @backingInt(b)) a else b;
        }
    };

    /// 内置声明种类。
    pub const BuiltinType = enum {
        raw_array,
        varray,
        cpointer,
        cstring,
        cfunc,
        copy,
    };

    /// 注解种类。
    pub const AnnoKind = enum {
        deprecated,
        test_registration,
        frozen,
        custom,
        java_mirror,
        java_impl,
        objc_mirror,
        objc_impl,
        foreign_name,
        java_has_default,
        annotation,
        java,
        objc,
        arkts,
        raw_value,
        has_this,

        /// 按原始整数值构造注解种类；未知取值返回 `null`。
        pub fn fromRaw(raw: u16) ?AnnoKind {
            return std.enums.fromInt(AnnoKind, raw);
        }
    };

    /// 编译器 `Attribute` 位位置表。旧版 SDK 与当前布局在高位属性上存在差异，因此按修订分别登记。
    pub const AttributeLayout = struct {
        public_bit: ?u16 = null,
        private_bit: ?u16 = null,
        protected_bit: ?u16 = null,
        internal_bit: ?u16 = null,
        static_bit: ?u16 = null,
        open_bit: ?u16 = null,
        sealed_bit: ?u16 = null,
        abstract_bit: ?u16 = null,
        override_bit: ?u16 = null,
        redef_bit: ?u16 = null,
        mut_bit: ?u16 = null,
        const_bit: ?u16 = null,
        unsafe_bit: ?u16 = null,
        operator_bit: ?u16 = null,
        foreign_bit: ?u16 = null,
        c_bit: ?u16 = null,
        generic_bit: ?u16 = null,
        default_bit: ?u16 = null,
        macro_func_bit: ?u16 = null,
        constructor_bit: ?u16 = null,
        primary_constructor_bit: ?u16 = null,
        enum_constructor_bit: ?u16 = null,
        finalizer_bit: ?u16 = null,
        global_bit: ?u16 = null,
        intrinsic_bit: ?u16 = null,
        is_annotation_bit: ?u16 = null,
        experiment_only_bit: ?u16 = null,
        common_bit: ?u16 = null,
        from_common_part_bit: ?u16 = null,
        specific_bit: ?u16 = null,
    };

    /// 修订能力位，记录字段缺省语义与新增枚举取值。
    pub const Capabilities = struct {
        /// 支持 `Mode`、`tyMode`、`retTyMode` 与 `tyModes` 字段。
        modes: bool = false,
        /// 支持 `DeclKind.ThisParam`。
        this_param_decl: bool = false,
        /// 支持 `Anno.target`。
        anno_target: bool = false,
        /// 支持 `BuiltInInfo.body`。
        builtin_body: bool = false,
        /// 支持 `allDependentStdPkgs`。
        dependent_std_pkgs: bool = false,
        /// 支持 `AnnoKind.RawValue`、`ArkTS` 与 `HasThis`。
        extended_anno_kinds: bool = false,
        /// 支持 `Attribute::EXPERIMENT_ONLY`。
        experiment_only_attr: bool = false,
    };

    /// 单个格式修订的完整解码配置。
    pub const Revision = struct {
        major: u8,
        minor: u8,
        patch: u8,
        /// 修订标识，仅用于工具输出与诊断。
        label: []const u8,
        /// 编译器属性位布局。
        attrs: AttributeLayout,
        /// 缺省语义与能力。
        capabilities: Capabilities,
    };

    const layout_legacy = AttributeLayout{
        .public_bit = 10,
        .private_bit = 11,
        .protected_bit = 12,
        .internal_bit = 14,
        .static_bit = 9,
        .open_bit = 19,
        .sealed_bit = 18,
        .abstract_bit = 17,
        .override_bit = 15,
        .redef_bit = 16,
        .mut_bit = 23,
        .const_bit = null,
        .unsafe_bit = 22,
        .operator_bit = 20,
        .foreign_bit = 21,
        .c_bit = 42,
        .generic_bit = 7,
        .default_bit = 8,
        .macro_func_bit = 38,
        .constructor_bit = 31,
        .primary_constructor_bit = 30,
        .enum_constructor_bit = 32,
        .finalizer_bit = 33,
        .global_bit = 4,
        .intrinsic_bit = 54,
        .is_annotation_bit = 63,
        .experiment_only_bit = null,
        .common_bit = 70,
        .from_common_part_bit = 71,
        .specific_bit = 73,
    };

    const layout_modern = AttributeLayout{
        .public_bit = 10,
        .private_bit = 11,
        .protected_bit = 12,
        .internal_bit = 14,
        .static_bit = 9,
        .open_bit = 19,
        .sealed_bit = 18,
        .abstract_bit = 17,
        .override_bit = 15,
        .redef_bit = 16,
        .mut_bit = 23,
        .const_bit = null,
        .unsafe_bit = 22,
        .operator_bit = 20,
        .foreign_bit = 21,
        .c_bit = 42,
        .generic_bit = 7,
        .default_bit = 8,
        .macro_func_bit = 38,
        .constructor_bit = 31,
        .primary_constructor_bit = 30,
        .enum_constructor_bit = 32,
        .finalizer_bit = 33,
        .global_bit = 4,
        .intrinsic_bit = 52,
        .is_annotation_bit = 61,
        .experiment_only_bit = 95,
        .common_bit = 68,
        .from_common_part_bit = 69,
        .specific_bit = 71,
    };

    const caps_0_1 = Capabilities{};
    const caps_0_2 = Capabilities{
        .modes = true,
        .this_param_decl = true,
        .anno_target = true,
        .builtin_body = true,
        .dependent_std_pkgs = true,
    };
    const caps_0_3 = Capabilities{
        .modes = true,
        .this_param_decl = true,
        .anno_target = true,
        .builtin_body = true,
        .dependent_std_pkgs = true,
        .extended_anno_kinds = true,
        .experiment_only_attr = true,
    };

    /// 已登记的修订表；静态生命周期，`File.revision` 指向其中一项。
    pub const revisions = [_]Revision{
        .{
            .major = 0,
            .minor = 1,
            .patch = 0,
            .label = "0.1-legacy",
            .attrs = layout_legacy,
            .capabilities = caps_0_1,
        },
        .{
            .major = 0,
            .minor = 1,
            .patch = 0,
            .label = "0.1-modern",
            .attrs = layout_modern,
            .capabilities = caps_0_1,
        },
        .{
            .major = 0,
            .minor = 2,
            .patch = 0,
            .label = "0.2",
            .attrs = layout_modern,
            .capabilities = caps_0_2,
        },
        .{
            .major = 0,
            .minor = 3,
            .patch = 1,
            .label = "0.3",
            .attrs = layout_modern,
            .capabilities = caps_0_3,
        },
    };

    /// 按版本三元组与生产者 cjc 版本选择修订配置。
    pub fn revisionFor(version: Version, compiler_version: []const u8) Error!*const Revision {
        if (version.major != 0) return error.UnsupportedMajorVersion;
        if (version.minor > 3) return error.UnsupportedMinorVersion;
        if (version.minor == 0) return &revisions[0];
        if (version.minor == 1) {
            if (usesLegacyLayout(compiler_version)) return &revisions[0];
            return &revisions[1];
        }
        if (version.minor == 2) return &revisions[2];
        return &revisions[3];
    }

    /// 判定生产者版本是否使用旧版属性位布局。
    fn usesLegacyLayout(compiler_version: []const u8) bool {
        if (compiler_version.len == 0) return false;
        const dash_in_version = std.mem.indexOfScalar(u8, compiler_version, '-') orelse compiler_version.len;
        const numeric = compiler_version[0..dash_in_version];
        var it = std.mem.splitScalar(u8, numeric, '.');
        const major_text = it.next() orelse return false;
        const minor_text = it.next() orelse return false;
        const patch_text = it.next() orelse return false;
        const major = std.fmt.parseInt(u32, major_text, 10) catch return false;
        const minor = std.fmt.parseInt(u32, minor_text, 10) catch return false;
        _ = std.fmt.parseInt(u32, patch_text, 10) catch return false;
        if (major < 1 or (major == 1 and minor < 3)) return true;
        if (major > 1 or minor > 3) return false;
        if (dash_in_version == compiler_version.len) return false;
        const rest = compiler_version[dash_in_version + 1 ..];
        const alpha = std.mem.indexOf(u8, rest, "alpha.") orelse return false;
        const digits_start = alpha + "alpha.".len;
        const digits = rest[digits_start..];
        var date: u64 = 0;
        var count: usize = 0;
        for (digits) |ch| {
            if (ch < '0' or ch > '9') break;
            if (count >= 8) break;
            date = date * 10 + (ch - '0');
            count += 1;
        }
        if (count < 8) return false;
        return date <= 20260903;
    }

    /// 格式与版本校验错误集合。
    pub const Error = error{
        TruncatedFile,
        InvalidFileIdentifier,
        InvalidFlatBuffer,
        MissingCjoVersion,
        UnsupportedMajorVersion,
        UnsupportedMinorVersion,
        InvalidPackageHeader,
        InvalidDeclRecord,
        InvalidTypeRecord,
        InvalidDeclRef,
        InvalidAnnotation,
        InvalidLiteral,
        InvalidAttribute,
        DuplicatePackage,
        DuplicateExportId,
        UnknownPackage,
        UnknownExportId,
        UnknownDeclIndex,
        UnknownTypeIndex,
        MissingDependency,
        PackageAlreadyLoaded,
        PackageCycle,
        UnsupportedDeclKind,
        UnsupportedTypeKind,
        ExperimentalDeclUnavailable,
        InvalidSelectorResult,
        InvalidPackageState,
    };

    /// 格式操作统一错误集合。
    pub const Result = Error || std.mem.Allocator.Error;
};

test "修订选择覆盖旧版与新版 SDK" {
    const legacy = try Format.revisionFor(.{ .major = 0, .minor = 1, .patch = 0 }, "1.3.0-alpha.20260903");
    try std.testing.expectEqualStrings("0.1-legacy", legacy.label);
    const modern = try Format.revisionFor(.{ .major = 0, .minor = 1, .patch = 0 }, "1.3.0-alpha.20261103001050");
    try std.testing.expectEqualStrings("0.1-modern", modern.label);
    try std.testing.expectEqualStrings("0.3", (try Format.revisionFor(.{ .major = 0, .minor = 3, .patch = 1 }, "1.3.0")).label);
    try std.testing.expectError(error.UnsupportedMajorVersion, Format.revisionFor(.{ .major = 1, .minor = 0, .patch = 0 }, "2.0"));
    try std.testing.expectError(error.UnsupportedMinorVersion, Format.revisionFor(.{ .major = 0, .minor = 4, .patch = 0 }, "1.4.0"));
}

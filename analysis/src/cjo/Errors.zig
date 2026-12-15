// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 把 `cjo` 格式错误映射到 `analysis` 的 `PlatformError`。

const file_state = @import("../db/FileState.zig");

/// 把任意 `cjo` 解码错误映射到既有平台错误成员。
pub fn map(err: anyerror) file_state.PlatformError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedMajorVersion, error.UnsupportedMinorVersion, error.MissingCjoVersion => error.UnsupportedFormatVersion,
        error.UnknownPackage => error.UnknownPackage,
        error.MissingDependency => error.MissingDependency,
        error.UnknownExportId => error.UnknownSymbol,
        error.PackageAlreadyLoaded => error.PackageAlreadyLoaded,
        error.PackageCycle => error.PackageCycle,
        error.InvalidTypeRecord, error.UnknownTypeIndex, error.UnsupportedTypeKind => error.InvalidTypeRecord,
        error.InvalidDeclRecord, error.UnknownDeclIndex, error.InvalidDeclRef, error.UnsupportedDeclKind, error.ExperimentalDeclUnavailable => error.InvalidDefRecord,
        error.InvalidAnnotation, error.InvalidLiteral => error.InvalidAnnotationRecord,
        error.InvalidAttribute => error.InvalidDefRecord,
        error.InvalidPackageHeader, error.InvalidFileIdentifier, error.TruncatedFile, error.InvalidFlatBuffer, error.DuplicatePackage, error.DuplicateExportId, error.InvalidSelectorResult => error.InvalidPackageState,
        else => error.InvalidPackageState,
    };
}

// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! analysis 侧快速修复方案容器统一入口：从 `common` 转发并保持与 `common.QuickFixScheme`
//! API 同名的导出，避免在 `analysis/src/fix` 内出现另一套命名或别名。

const common = @import("common");

/// 装配期的单个候选修复方案。
pub const QuickFixScheme = common.QuickFixScheme;

/// 装配期的候选修复方案列表。
pub const QuickFixSchemeList = common.QuickFixSchemeList;

/// 设置方案说明：复制传入文本并替换旧的自有说明。
pub const setQuickFixDescription = common.setQuickFixDescription;

/// 接管一段已由调用方分配的方案说明并替换旧的自有说明。
pub const setQuickFixDescriptionOwned = common.setQuickFixDescriptionOwned;

/// 释放单个方案并重置为空值；重复调用安全。
pub const deinitQuickFixScheme = common.deinitQuickFixScheme;

/// 释放装配期方案列表并重置为空；重复调用安全。
pub const deinitQuickFixSchemes = common.deinitQuickFixSchemes;

/// 把装配期的方案列表冻结为 `common.QuickFix` 切片。
pub const freezeQuickFixSchemes = common.freezeQuickFixSchemes;

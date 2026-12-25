// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 导入删除修复入口：无状态逻辑位于 `common.import_edit`，本模块仅作 lint 侧转发。

const common = @import("common");

/// 嵌套分组的最大层数；更深的导入结构不参与删除修复。
pub const max_group_depth = common.import_edit.max_group_depth;

/// 在顶层导入表中按嵌套下标路径删除目标导入项并返回空文本编辑；无匹配返回 `null`。
pub const deleteImportByPath = common.import_edit.deleteImportByPath;

/// 按诊断区间在顶层导入表中定位并生成删除编辑；无匹配区间返回 `null`。
pub const deleteImportAtRange = common.import_edit.deleteImportAtRange;

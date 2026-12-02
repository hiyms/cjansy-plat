// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 文件标识与版本过期判定。单独成文件，使 `File` 与 `Source` 都能引用而不产生循环导入。

const std = @import("std");

/// 文件标识。
///
/// `index` 是槽位数组下标，`generation` 是槽位的代次。删除文件时代次递增，旧标识
/// 永远不会指向新文件，因此上层可以安全地把 FileId 存进诊断、断点、符号表等长期
/// 缓存。`FileId` 是 8 字节的值类型，按下标寻址是 O(1)。
pub const FileId = struct {
    index: u32,
    generation: u32,

    /// 占位值，不属于任何槽位。
    pub const invalid: FileId = .{ .index = std.math.maxInt(u32), .generation = 0 };

    /// 判定两个文件标识是否指向同一槽位且代次相同。
    pub inline fn eql(a: FileId, b: FileId) bool {
        return a.index == b.index and a.generation == b.generation;
    }
};

/// 判定给定文件标识与版本号相对于当前文件标识与版本号是否过期。
pub inline fn isOutdated(target: FileId, version: u32, current: FileId, current_version: u32) bool {
    return version != current_version or !FileId.eql(target, current);
}

const std = @import("std");

pub const types = @import("types.zig");

pub const Ref = struct {
    ptr: [*]const u8,
    len: usize,
    offset: u32,

    pub inline fn uoffset(ref: Ref) Ref {
        return ref.add(ref.decodeScalar(u32));
    }

    pub inline fn soffset(ref: Ref) Ref {
        return ref.sub(ref.decodeScalar(i32));
    }

    pub inline fn add(ref: Ref, offset: u32) Ref {
        var result: u64 = @intCast(ref.offset);
        result +|= offset;
        if (result > ref.len)
            @panic("unsigned offset overflow");
        return .{ .ptr = ref.ptr, .len = ref.len, .offset = @intCast(result) };
    }

    pub inline fn sub(ref: Ref, offset: i32) Ref {
        var result: i64 = @intCast(ref.offset);
        result -|= offset;
        if (result < 0)
            @panic("signed offset underflow");

        if (result > ref.len)
            @panic("signed offset overflow");

        return .{ .ptr = ref.ptr, .len = ref.len, .offset = @intCast(result) };
    }

    pub inline fn decodeScalar(ref: Ref, comptime T: type) T {
        const data = ref.ptr[ref.offset..ref.len][0..@sizeOf(T)];
        return switch (@typeInfo(T)) {
            .int => |info| switch (info.bits) {
                8, 16, 32, 64 => std.mem.readInt(T, data, .little),
                else => @compileError("only 8, 16, 32, and 64-bit integers are supported"),
            },
            .float => |info| switch (info.bits) {
                32 => @bitCast(std.mem.readInt(u32, data, .little)),
                64 => @bitCast(std.mem.readInt(u64, data, .little)),
                else => @compileError("only 32 and 64bit floats are supported"),
            },
            .bool => data[0] != 0,
            else => @compileError("expected scalar value"),
        };
    }

    pub inline fn decodeEnum(ref: Ref, comptime T: type) T {
        const info = switch (@typeInfo(T)) {
            .@"enum" => |info| info,
            else => @compileError("invalid enum type"),
        };

        return @fromBackingInt(ref.decodeScalar(info.tag_type));
    }

    pub inline fn format(self: Ref, writer: *std.Io.Writer) !void {
        try writer.print("{*}[0x{x:0>8}]", .{ self.ptr, self.offset });
    }
};

/// Used to differentiate the kinds of declarations
pub const Kind = enum {
    Table,
    Struct,
    BitFlags,
    Vector,
    Union,
    Enum,
};

pub const String = [:0]const u8;

pub fn Vector(comptime T: type) type {
    return struct {
        pub const @"#kind" = Kind.Vector;
        const item_size = getVectorElementSize(T);

        const Self = @This();

        @"#ref": Ref,

        pub inline fn len(self: Self) usize {
            return self.@"#ref".decodeScalar(u32);
        }

        pub fn get(self: Self, index: usize) T {
            const i: u32 = @truncate(index);
            const item_ref = self.@"#ref".add(@sizeOf(u32) + item_size * i);
            return switch (@typeInfo(T)) {
                .int, .float, .bool => item_ref.decodeScalar(T),
                .pointer => decodeString(item_ref),
                .@"enum" => item_ref.decodeEnum(T),
                .@"struct" => switch (@field(T, "#kind")) {
                    Kind.Table => decodeTable(T, item_ref),
                    Kind.Struct => decodeStruct(T, item_ref),
                    Kind.BitFlags => decodeBitFlags(T, item_ref),
                    Kind.Vector => @compileError("cannot nest vectors"),
                    Kind.Union, Kind.Enum => @compileError("invalid struct declaration"),
                },
                else => @compileError("invalid vector type"),
            };
        }

        pub const Iterator = struct {
            vector: Self,
            index: usize = 0,

            pub fn next(self: *Iterator) ?T {
                if (self.index >= self.vector.len())
                    return null;
                defer self.index += 1;
                return self.vector.get(self.index);
            }
        };

        pub inline fn iterator(self: Self) Iterator {
            return .{ .vector = self };
        }
    };
}

fn getVectorElementSize(comptime T: type) u32 {
    return switch (@typeInfo(T)) {
        .int, .float, .bool => @sizeOf(T),
        .pointer => @sizeOf(u32),
        .@"enum" => |info| @sizeOf(info.tag_type),
        .@"struct" => switch (@field(T, "#kind")) {
            Kind.Table => @sizeOf(u32),
            Kind.Vector => @compileError("cannot nest vectors"),
            Kind.Struct => @as(*const types.Struct, @field(T, "#type")).bytesize,
            Kind.BitFlags => {
                const bit_flags: *const types.BitFlags = @field(T, "#type");
                return bit_flags.backing_integer.getSize();
            },
            Kind.Union, Kind.Enum => @compileError("invalid vector type"),
        },

        else => @compileError("unexpected type"),
    };
}

pub inline fn decodeScalarField(comptime T: type, comptime id: u16, table_ref: Ref, comptime default: T) T {
    const field_ref = getFieldRef(table_ref, id) orelse
        return default;
    return field_ref.decodeScalar(T);
}

pub inline fn decodeEnumField(comptime T: type, comptime id: u16, table_ref: Ref, comptime default: T) T {
    const field_ref = getFieldRef(table_ref, id) orelse
        return default;
    return field_ref.decodeEnum(T);
}

pub inline fn decodeBitFlagsField(comptime T: type, comptime id: u16, table_ref: Ref, comptime default: T) T {
    const field_ref = getFieldRef(table_ref, id) orelse
        return default;
    return decodeBitFlags(T, field_ref);
}

pub fn decodeStructField(comptime T: type, comptime id: u16, table_ref: Ref) ?T {
    const field_ref = getFieldRef(table_ref, id) orelse
        return null;

    return decodeStruct(T, field_ref);
}

pub inline fn decodeTableField(comptime T: type, comptime id: u16, table_ref: Ref) ?T {
    const field_ref = getFieldRef(table_ref, id) orelse
        return null;
    return decodeTable(T, field_ref);
}

pub inline fn decodeUnionField(comptime T: type, comptime tag_id: u16, comptime ref_id: u16, table_ref: Ref) T {
    const tag_type: type = switch (@typeInfo(T)) {
        .@"union" => |info| info.tag_type,
        else => @compileError("expected tagged union type"),
    } orelse @compileError("expected tagged union type");

    const tag_info = switch (@typeInfo(tag_type)) {
        .@"enum" => |info| info,
        else => @compileError("expected enum tag type"),
    };

    const tag_field_ref = getFieldRef(table_ref, tag_id) orelse
        return @unionInit(T, "NONE", {});

    const tag_value = tag_field_ref.decodeScalar(tag_info.tag_type);

    if (tag_value == 0)
        return @unionInit(T, "NONE", {});

    const ref_field_ref = getFieldRef(table_ref, ref_id) orelse
        return @unionInit(T, "NONE", {});

    const ref_ref = ref_field_ref.uoffset();

    inline for (tag_info.field_names, tag_info.field_values) |tag_name, tag_field_value| {
        if (tag_field_value > 0 and tag_field_value == tag_value) {
            const FieldT = @FieldType(T, tag_name);
            const value: FieldT = switch (@typeInfo(FieldT)) {
                .pointer => decodeString(ref_field_ref),
                .@"struct" => blk: {
                    if (@hasDecl(FieldT, "#kind") and FieldT.@"#kind" == Kind.Struct)
                        break :blk decodeStruct(FieldT, ref_ref);
                    break :blk .{ .@"#ref" = ref_ref };
                },
                else => @compileError("unsupported union member type"),
            };
            return @unionInit(T, tag_name, value);
        }
    }

    return @unionInit(T, "NONE", {});
}

pub inline fn decodeVectorField(comptime T: type, comptime id: u16, table_ref: Ref) ?Vector(T) {
    const field_ref = getFieldRef(table_ref, id) orelse
        return null;
    return decodeVector(T, field_ref);
}

pub inline fn decodeStringField(comptime id: u16, table_ref: Ref) ?String {
    const field_ref = getFieldRef(table_ref, id) orelse
        return null;
    return decodeString(field_ref);
}

inline fn decodeBitFlags(comptime T: type, ref: Ref) T {
    if (@field(T, "#kind") != Kind.BitFlags)
        @compileError("expected bit flags type");

    const info = switch (@typeInfo(T)) {
        .@"struct" => |info| info,
        else => @compileError("expected bit flags type"),
    };

    const bit_flags: *const types.BitFlags = comptime @field(T, "#type");

    if (bit_flags.fields.len != info.field_names.len)
        @compileError("invalid bit flag fields");

    const value: u64 = switch (bit_flags.backing_integer) {
        .u8 => ref.decodeScalar(u8),
        .u16 => ref.decodeScalar(u16),
        .u32 => ref.decodeScalar(u32),
        .u64 => ref.decodeScalar(u64),
        else => @compileError("invalid bit flags backing integer"),
    };

    var result: T = .{};
    inline for (info.field_names, info.field_types, bit_flags.fields) |field_name, field_type, flag| {
        if (field_type != bool)
            @compileError("invalid bit flag fields");

        @field(result, field_name) = value & flag.value != 0;
    }

    return result;
}

inline fn decodeTable(comptime T: type, ref: Ref) T {
    if (@field(T, "#kind") != Kind.Table)
        @compileError("expected table type");

    return T{ .@"#ref" = ref.uoffset() };
}

inline fn decodeVector(comptime T: type, ref: Ref) Vector(T) {
    return Vector(T){ .@"#ref" = ref.uoffset() };
}

fn decodeString(ref: Ref) String {
    const str_ref = ref.uoffset();
    const str_len: usize = str_ref.decodeScalar(u32);
    // 长度用 usize 运算：`u32` 相加会回绕，从而导出越界切片。
    const start = std.math.add(usize, @as(usize, str_ref.offset), @sizeOf(u32)) catch
        @panic("string offset overflow");
    const end = std.math.add(usize, start, str_len) catch
        @panic("string length overflow");
    if (end > str_ref.len)
        @panic("string out of bounds");

    return str_ref.ptr[start..end :0];
}

fn decodeStruct(comptime T: type, ref: Ref) T {
    if (@field(T, "#kind") != Kind.Struct)
        @compileError("expected struct type");

    const struct_t: *const types.Struct = comptime @field(T, "#type");

    var result: T = undefined;
    inline for (struct_t.fields) |field| {
        const F = @FieldType(T, field.name);
        const field_ref = ref.add(field.offset);
        @field(result, field.name) = decodeStructValue(F, field.type, field_ref);
    }

    return result;
}

fn decodeStructValue(comptime F: type, comptime field_type: types.Struct.Field.Type, field_ref: Ref) F {
    switch (field_type) {
        .bool, .int, .float => {
            return field_ref.decodeScalar(F);
        },
        .array => |array_type| {
            const E = get_element_type: switch (@typeInfo(F)) {
                .array => |array_info| {
                    if (array_info.len != array_type.len)
                        @compileError("invalid array (unequal length)");
                    break :get_element_type array_info.child;
                },
                else => @compileError("expected array type"),
            };

            var array_result: F = undefined;
            for (&array_result, 0..) |*element, i| {
                const element_ref = field_ref.add(@as(u32, @intCast(i)) * array_type.element_size);
                element.* = decodeStructValue(E, array_type.element, element_ref);
            }
            return array_result;
        },
        .@"struct" => {
            return decodeStruct(F, field_ref);
        },
    }
}

fn getFieldRef(table_ref: Ref, comptime id: u16) ?Ref {
    const vtable_ref = table_ref.soffset();
    const vtable_size = vtable_ref.decodeScalar(u16);

    const vtable_entry_index = 2 + id;
    const vtable_entry_start = vtable_entry_index * @sizeOf(u16);
    const vtable_entry_end = vtable_entry_start + @sizeOf(u16);
    if (vtable_entry_end > vtable_size)
        return null;

    const field_offset = vtable_ref.add(vtable_entry_start).decodeScalar(u16);
    if (field_offset == 0)
        return null;

    return table_ref.add(field_offset);
}

/// 校验上限：深度上限挡住超深嵌套链，节点预算挡住共享 DAG 的指数放大。
/// 深度 64 远大于 `StdAstFormat.fbs` 的实际嵌套（当前约 20 层）；节点预算按输入大小给额，
/// 每 KiB 输入允许 256 个节点（平均每 4 字节输入最多校验一个节点）。
pub const max_depth: usize = 64;
pub const nodes_per_kilobyte: usize = 256;

/// 从 `data` 解码根表。
///
/// 接受任意对齐的 `[]const u8`：标量统一用 `std.mem.readInt` 读取，不需要指针对齐。
/// 校验失败返回 `ValidationError`，不会因越界或溢出 panic。
pub fn decodeRoot(comptime T: type, data: []const u8) ValidationError!T {
    if (data.len < 8)
        return error.BufferTooSmall;
    // `Ref.offset` 是 u32，缓冲区必须能整段寻址。
    if (data.len > std.math.maxInt(u32))
        return error.BufferTooLarge;

    const start = Ref{
        .ptr = data.ptr,
        .len = data.len,
        .offset = 0,
    };

    try validateRoot(T, data);

    return .{ .@"#ref" = start.uoffset() };
}

// Validation errors
pub const ValidationError = error{
    BufferTooSmall,
    BufferTooLarge,
    InvalidAlignment,
    InvalidOffset,
    Required,
    InvalidRef,
    InvalidVTableSize,
    InvalidEnumValue,
    InvalidUnionTag,
    StringNotNullTerminated,
    VectorLengthInvalid,
    InvalidUnion,
    InvalidBitFlags,
    InvalidString,
    TooDeep,
    TooManyNodes,
};

fn validateRoot(comptime T: type, data: []const u8) ValidationError!void {
    const schema: *const types.Schema = @field(T, "#root");
    const table_t: *const types.Table = @field(T, "#type");

    if (data.len < 8)
        return error.BufferTooSmall;

    const start = Ref{
        .ptr = data.ptr,
        .len = data.len,
        .offset = 0,
    };

    // Validate root offset
    const root_table_ref = try validateUOffset(start);

    // Validate the root table
    var validator = Validator.init(schema, data.len);
    try validateTableRef(&validator, table_t, root_table_ref);
}

fn validateUOffset(ref: Ref) ValidationError!Ref {
    if (ref.offset % 4 != 0)
        return error.InvalidAlignment;

    try validateScalar(@sizeOf(u32), ref);

    const result = std.math.add(usize, @as(usize, ref.offset), ref.decodeScalar(u32)) catch
        return error.InvalidOffset;

    if (result >= ref.len)
        return error.InvalidOffset;

    return .{ .ptr = ref.ptr, .len = ref.len, .offset = @intCast(result) };
}

fn validateSOffset(ref: Ref) ValidationError!Ref {
    if (ref.offset % 4 != 0)
        return error.InvalidAlignment;

    try validateScalar(@sizeOf(i32), ref);

    var result: i64 = @intCast(ref.offset);
    result -= ref.decodeScalar(i32);

    if (result < 0 or result >= ref.len)
        return error.InvalidOffset;

    return .{ .ptr = ref.ptr, .len = ref.len, .offset = @intCast(result) };
}

/// 把 `ref` 在缓冲区范围内前进 `offset` 字节。
///
/// 校验专用：`Ref.add` 在越界时会 panic，而校验器必须把畸形输入的越界变成错误。
inline fn tryAdd(ref: Ref, offset: usize) ValidationError!Ref {
    const result = std.math.add(usize, @as(usize, ref.offset), offset) catch
        return error.InvalidOffset;

    if (result > ref.len)
        return error.InvalidOffset;

    return .{ .ptr = ref.ptr, .len = ref.len, .offset = @intCast(result) };
}

/// 校验状态：携带 schema、节点预算与当前嵌套深度。
const Validator = struct {
    schema: *const types.Schema,
    budget: usize,
    depth: usize,

    fn init(schema: *const types.Schema, data_len: usize) Validator {
        return .{
            .schema = schema,
            .budget = nodes_per_kilobyte * (data_len / 1024 + 1),
            .depth = 0,
        };
    }

    /// 消耗一个节点额度；超出输入大小允许的预算时返回 `error.TooManyNodes`。
    fn spend(self: *Validator) ValidationError!void {
        if (self.budget == 0)
            return error.TooManyNodes;

        self.budget -= 1;
    }

    /// 进入一层嵌套；超过 `max_depth` 返回 `error.TooDeep`。
    fn enter(self: *Validator) ValidationError!void {
        if (self.depth >= max_depth)
            return error.TooDeep;

        self.depth += 1;
    }

    fn exit(self: *Validator) void {
        self.depth -= 1;
    }
};

const VTable = struct {
    table_ref: Ref,
    table_size: u16,
    vtable_ref: Ref,
    vtable_size: u16,

    pub fn parse(table_ref: Ref) ValidationError!VTable {
        // Validate table alignment
        if (table_ref.offset % 4 != 0)
            return error.InvalidAlignment;

        // Validate vtable offset
        const vtable_ref = try validateSOffset(table_ref);

        // Validate vtable size
        if (@as(usize, vtable_ref.offset) + 2 * @sizeOf(u16) > vtable_ref.len)
            return error.InvalidOffset;

        const vtable_size = vtable_ref.decodeScalar(u16);
        const table_size = (try tryAdd(vtable_ref, @sizeOf(u16))).decodeScalar(u16);

        if (vtable_size < @sizeOf(u16) * 2 or vtable_size % 2 != 0)
            return error.InvalidVTableSize;

        if (@as(usize, vtable_ref.offset) + @as(usize, vtable_size) > vtable_ref.len)
            return error.InvalidVTableSize;

        if (table_size < 4)
            return error.InvalidVTableSize;

        // 表体必须整段落在缓冲区内：否则字段偏移无法可靠校验。
        if (@as(usize, table_ref.offset) + @as(usize, table_size) > table_ref.len)
            return error.InvalidOffset;

        return .{
            .table_ref = table_ref,
            .table_size = table_size,
            .vtable_ref = vtable_ref,
            .vtable_size = vtable_size,
        };
    }

    pub fn getFieldRef(self: VTable, field_id: u16) ValidationError!?Ref {
        const vtable_entry_index = 2 + field_id;
        const vtable_entry_start = vtable_entry_index * @sizeOf(u16);
        const vtable_entry_end = vtable_entry_start + @sizeOf(u16);
        if (vtable_entry_end > self.vtable_size)
            return null;

        const field_offset = (try tryAdd(self.vtable_ref, vtable_entry_start)).decodeScalar(u16);
        if (field_offset == 0)
            return null;

        if (field_offset < @sizeOf(u32) or field_offset >= self.table_size)
            return error.InvalidOffset;

        return try tryAdd(self.table_ref, field_offset);
    }
};

fn validateTableRef(self: *Validator, table_t: *const types.Table, ref: Ref) ValidationError!void {
    try self.spend();
    try self.enter();
    defer self.exit();

    const vtable = try VTable.parse(ref);

    var field_id: u16 = 0;
    for (table_t.fields) |field| {
        switch (field.type) {
            .@"union" => |union_ref| {
                defer field_id += 2;

                const field_tag_ref = try vtable.getFieldRef(field_id) orelse
                    if (field.required) {
                        return error.Required;
                    } else continue;

                if (@as(usize, field_tag_ref.offset) + @sizeOf(u8) > ref.len)
                    return error.InvalidOffset;

                const tag_value = field_tag_ref.decodeScalar(u8);
                if (tag_value == 0)
                    continue;

                const union_t = try self.schema.getUnion(union_ref);
                if (tag_value > union_t.options.len)
                    return error.InvalidUnionTag;

                const option = union_t.options[tag_value - 1];
                const field_ref = try vtable.getFieldRef(field_id + 1) orelse
                    return error.InvalidUnion;

                switch (option.kind orelse .table) {
                    .table => {
                        const option_t = try self.schema.getTable(option.table);
                        const field_table_ref = try validateUOffset(field_ref);
                        try validateTableRef(self, option_t, field_table_ref);
                    },
                    .@"struct" => {
                        const option_t = try self.schema.getStruct(option.struct_ref.?);
                        const field_struct_ref = try validateUOffset(field_ref);
                        try validateStruct(self, option_t, field_struct_ref);
                    },
                    .string => try validateString(self, field_ref),
                }
            },
            .vector => |vector_t| {
                if (vector_t.element == .@"union") {
                    defer field_id += 2;
                    const union_t = try self.schema.getUnion(vector_t.element.@"union");

                    const tag_field_ref = try vtable.getFieldRef(field_id);
                    const values_field_ref = try vtable.getFieldRef(field_id + 1);
                    if (tag_field_ref == null and values_field_ref == null) continue;
                    const tags = tag_field_ref orelse return error.InvalidUnion;
                    const values = values_field_ref orelse return error.InvalidUnion;
                    try validateUnionVector(self, union_t, tags, values);
                    continue;
                }

                defer field_id += 1;
                const field_ref = try vtable.getFieldRef(field_id) orelse
                    if (field.required) {
                        return error.Required;
                    } else continue;
                try validateVector(self, vector_t, field_ref);
            },
            else => {
                defer field_id += 1;

                const field_ref = try vtable.getFieldRef(field_id) orelse
                    if (field.required) {
                        return error.Required;
                    } else continue;

                switch (field.type) {
                    .bool => try validateScalar(1, field_ref),
                    .int => |int_t| try validateScalar(int_t.getSize(), field_ref),
                    .float => |float_t| try validateScalar(float_t.getSize(), field_ref),
                    .@"enum" => |enum_ref| {
                        const field_t = try self.schema.getEnum(enum_ref);
                        try validateEnum(field_t, field_ref);
                    },
                    .bit_flags => |bit_flags_ref| {
                        const field_t = try self.schema.getBitFlags(bit_flags_ref);
                        try validateBitFlags(field_t, field_ref);
                    },
                    .string => try validateString(self, field_ref),
                    .table => |table_ref| {
                        const field_t = try self.schema.getTable(table_ref);
                        const field_table_ref = try validateUOffset(field_ref);
                        try validateTableRef(self, field_t, field_table_ref);
                    },
                    .@"union" => unreachable,
                    .vector => |vector_t| try validateVector(self, vector_t, field_ref),
                    .@"struct" => |struct_ref| {
                        const struct_t = try self.schema.getStruct(struct_ref);
                        try validateStruct(self, struct_t, field_ref);
                    },
                }
            },
        }
    }
}

/// 校验从 `ref.offset` 开始的 `size` 字节落在缓冲区内（长度用 usize 运算，不回绕）。
inline fn validateScalar(size: usize, ref: Ref) ValidationError!void {
    const start: usize = ref.offset;
    if (start > ref.len or size > ref.len - start)
        return error.InvalidOffset;
}

fn validateEnum(enum_t: *const types.Enum, ref: Ref) ValidationError!void {
    try validateScalar(enum_t.backing_integer.getSize(), ref);
    const value = decodeInteger(enum_t.backing_integer, ref);
    try validateEnumValue(enum_t, value);
}

fn validateEnumValue(enum_t: *const types.Enum, value: i64) !void {
    if (enum_t.open orelse false)
        return;

    for (enum_t.values) |enum_value|
        if (enum_value.value == value)
            return;

    return error.InvalidEnumValue;
}

fn decodeInteger(int_t: types.Integer, ref: Ref) i64 {
    return switch (int_t) {
        .i8 => ref.decodeScalar(i8),
        .u8 => ref.decodeScalar(u8),
        .i16 => ref.decodeScalar(i16),
        .u16 => ref.decodeScalar(u16),
        .i32 => ref.decodeScalar(i32),
        .u32 => ref.decodeScalar(u32),
        .i64 => ref.decodeScalar(i64),
        .u64 => @intCast(ref.decodeScalar(u64)),
    };
}

fn validateBitFlags(bit_flags_t: *const types.BitFlags, ref: Ref) ValidationError!void {
    try validateScalar(bit_flags_t.backing_integer.getSize(), ref);
    var value: u64 = switch (bit_flags_t.backing_integer) {
        .u8 => ref.decodeScalar(u8),
        .u16 => ref.decodeScalar(u16),
        .u32 => ref.decodeScalar(u32),
        .u64 => ref.decodeScalar(u64),
        else => return error.InvalidBitFlags,
    };

    for (bit_flags_t.fields) |field|
        value &= std.math.maxInt(u64) ^ field.value;

    if (value != 0)
        return error.InvalidBitFlags;
}

/// 校验内嵌结构体：先确认整个结构体落在缓冲区内，再逐字段校验标量、定长数组与内嵌结构。
///
/// 结构体是内联存储的，字段偏移由 schema 给出；畸形 schema 或截断的结构体会在调用方
/// （表字段或向量元素）给出越界之后到这里才暴露，因此需逐字段复核。
fn validateStruct(self: *Validator, struct_t: *const types.Struct, ref: Ref) ValidationError!void {
    try self.spend();
    try self.enter();
    defer self.exit();

    try validateScalar(struct_t.bytesize, ref);

    var cursor: usize = 0;
    for (struct_t.fields) |field| {
        const field_offset: usize = field.offset;
        if (field_offset < cursor or field_offset >= struct_t.bytesize)
            return error.InvalidOffset;

        cursor = field_offset;
        try validateStructFieldType(self, field.type, try tryAdd(ref, field_offset));
    }
}

/// 校验结构体字段（含递归的定长数组与内嵌结构体）。
fn validateStructFieldType(self: *Validator, field_type: types.Struct.Field.Type, ref: Ref) ValidationError!void {
    switch (field_type) {
        .bool => try validateScalar(1, ref),
        .int => |int_t| try validateScalar(int_t.getSize(), ref),
        .float => |float_t| try validateScalar(float_t.getSize(), ref),
        .array => |array_t| {
            const byte_len = std.math.mul(usize, array_t.element_size, array_t.len) catch
                return error.InvalidOffset;
            try validateScalar(byte_len, ref);

            var i: usize = 0;
            while (i < array_t.len) : (i += 1) {
                try self.spend();
                const element_ref = try tryAdd(ref, i * @as(usize, array_t.element_size));
                try validateStructFieldType(self, array_t.element, element_ref);
            }
        },
        .@"struct" => |struct_ref| {
            const struct_t = try self.schema.getStruct(struct_ref);
            try validateStruct(self, struct_t, ref);
        },
    }
}

fn validateString(self: *Validator, item_ref: Ref) ValidationError!void {
    try self.spend();

    const str_ref = try validateUOffset(item_ref);

    try validateScalar(@sizeOf(u32), str_ref);

    // 长度用 usize 运算：`u32` 相加会回绕，`str_len = 0xFFFFFFF8` 曾在 `u32` 上通过校验。
    const str_len: usize = str_ref.decodeScalar(u32);
    const str_start = std.math.add(usize, @as(usize, str_ref.offset), @sizeOf(u32)) catch
        return error.InvalidOffset;
    const str_end = std.math.add(usize, str_start, str_len) catch
        return error.InvalidOffset;

    if (str_end >= str_ref.len) // >= because we need room for null terminator
        return error.InvalidOffset;

    // Validate null terminator
    if (str_ref.ptr[str_end] != 0)
        return error.InvalidString;
}

fn validateVector(self: *Validator, vector_t: types.Vector, ref: Ref) ValidationError!void {
    try self.spend();

    const vec_ref = try validateUOffset(ref);

    try validateScalar(@sizeOf(u32), vec_ref);
    const vec_len: usize = vec_ref.decodeScalar(u32);
    const element_size: usize = vector_t.element_size;

    // `element_size * vec_len` 必须在 usize 上做溢出检查：两个 u32 的乘积会回绕，
    // 从而让伪造的长度通过校验，并在逐元素循环里越界。
    const byte_len = std.math.mul(usize, element_size, vec_len) catch
        return error.VectorLengthInvalid;
    if (byte_len > vec_ref.len - @as(usize, vec_ref.offset) - @sizeOf(u32))
        return error.VectorLengthInvalid;

    var i: usize = 0;
    while (i < vec_len) : (i += 1) {
        try self.spend();
        const element_ref = try tryAdd(vec_ref, @sizeOf(u32) + element_size * i);

        switch (vector_t.element) {
            .bool, .int, .float => {},
            .@"enum" => |enum_ref| {
                const field_t = try self.schema.getEnum(enum_ref);
                try validateEnum(field_t, element_ref);
            },
            .@"struct" => |struct_ref| {
                const struct_t = try self.schema.getStruct(struct_ref);
                try validateStruct(self, struct_t, element_ref);
            },
            .bit_flags => |bit_flags_ref| {
                const field_t = try self.schema.getBitFlags(bit_flags_ref);
                try validateBitFlags(field_t, element_ref);
            },
            .table => |table_ref| {
                const field_t = try self.schema.getTable(table_ref);
                const element_table_ref = try validateUOffset(element_ref);
                try validateTableRef(self, field_t, element_table_ref);
            },
            .@"union" => return error.InvalidUnion,
            .string => try validateString(self, element_ref),
        }
    }
}

/// 校验 union 向量：标签向量与偏移向量长度相同，逐元素按标签分派到 table、struct 或 string。
fn validateUnionVector(
    self: *Validator,
    union_t: *const types.Union,
    tag_field_ref: Ref,
    values_field_ref: Ref,
) ValidationError!void {
    try self.spend();

    const tags_ref = try validateUOffset(tag_field_ref);
    try validateScalar(@sizeOf(u32), tags_ref);
    const count: usize = tags_ref.decodeScalar(u32);
    if (count > tags_ref.len - @as(usize, tags_ref.offset) - @sizeOf(u32))
        return error.VectorLengthInvalid;

    const vals_ref = try validateUOffset(values_field_ref);
    try validateScalar(@sizeOf(u32), vals_ref);
    const val_count: usize = vals_ref.decodeScalar(u32);
    if (val_count != count)
        return error.InvalidUnion;
    const val_bytes = std.math.mul(usize, @sizeOf(u32), count) catch
        return error.VectorLengthInvalid;
    if (val_bytes > vals_ref.len - @as(usize, vals_ref.offset) - @sizeOf(u32))
        return error.VectorLengthInvalid;

    var i: usize = 0;
    while (i < count) : (i += 1) {
        try self.spend();
        const tag_slot = try tryAdd(tags_ref, @sizeOf(u32) + i);
        const tag = tag_slot.decodeScalar(u8);
        if (tag == 0)
            continue;
        if (tag > union_t.options.len)
            return error.InvalidUnionTag;

        const option = union_t.options[tag - 1];
        const val_slot = try tryAdd(vals_ref, @sizeOf(u32) + @sizeOf(u32) * i);
        switch (option.kind orelse .table) {
            .table => {
                const option_t = try self.schema.getTable(option.table);
                const value_ref = try validateUOffset(val_slot);
                try validateTableRef(self, option_t, value_ref);
            },
            .@"struct" => {
                const option_t = try self.schema.getStruct(option.struct_ref.?);
                const value_ref = try validateUOffset(val_slot);
                try validateStruct(self, option_t, value_ref);
            },
            .string => try validateString(self, val_slot),
        }
    }
}

fn writeScalar(comptime T: type, slot: *[@sizeOf(T)]u8, value: T) void {
    switch (@typeInfo(T)) {
        .bool => slot[0] = if (value) 1 else 0,
        .int => std.mem.writeInt(T, slot, value, .little),
        .float => |float| switch (float.bits) {
            32 => std.mem.writeInt(u32, slot, @bitCast(value), .little),
            64 => std.mem.writeInt(u64, slot, @bitCast(value), .little),
            else => @compileError("invalid float type"),
        },
        .@"enum" => |enum_t| std.mem.writeInt(enum_t.tag_type, slot, @backingInt(value), .little),
        else => @compileError("invalid scalar type"),
    }
}

fn writeStruct(comptime S: type, slot: []u8, value: S) void {
    const struct_t: *const types.Struct = @field(S, "#type");
    inline for (struct_t.fields) |field| {
        const F = @FieldType(S, field.name);
        const field_value: F = @field(value, field.name);
        const field_slot = slot[field.offset..];
        writeStructValue(F, field.type, field_slot, field_value);
    }
}

fn writeStructValue(comptime F: type, comptime field_type: types.Struct.Field.Type, field_slot: []u8, field_value: F) void {
    switch (field_type) {
        .bool, .int, .float => writeScalar(F, field_slot[0..@sizeOf(F)], field_value),
        .array => |array_type| {
            const E = get_element_type: switch (@typeInfo(F)) {
                .array => |array_info| {
                    if (array_info.len != array_type.len)
                        @compileError("invalid array (unequal length)");
                    break :get_element_type array_info.child;
                },
                else => @compileError("expected array type"),
            };

            for (field_value, 0..) |element_value, i| {
                const element_slot = field_slot[i * array_type.element_size ..];
                writeStructValue(E, array_type.element, element_slot, element_value);
            }
        },
        .@"struct" => writeStruct(F, field_slot, field_value),
    }
}

fn writeBitFlags(comptime T: type, slot: []u8, value: T) void {
    const bit_flags_t: *const types.BitFlags = @field(T, "#type");
    const flags = getBitFlagsValue(T, value);
    switch (bit_flags_t.backing_integer) {
        .u8 => std.mem.writeInt(u8, slot[0..1], @truncate(flags), .little),
        .u16 => std.mem.writeInt(u16, slot[0..2], @truncate(flags), .little),
        .u32 => std.mem.writeInt(u32, slot[0..4], @truncate(flags), .little),
        .u64 => std.mem.writeInt(u64, slot[0..8], @truncate(flags), .little),
        else => @compileError("invalid bit flags type"),
    }
}

pub fn getBitFlagsValue(comptime T: type, flags: T) u64 {
    const bit_flags_t: *const types.BitFlags = @field(T, "#type");

    var value: u64 = 0;
    inline for (bit_flags_t.fields) |flag| {
        if (@field(flags, flag.name)) {
            value |= flag.value;
        }
    }

    return value;
}

pub const Builder = struct {
    // Use the platform page size so each block aligns naturally with the
    // allocator.  The original value of 32 caused O(n²) scaling for large
    // buffers because every 32 bytes created a new block, and both
    // toSOffset (linear search) and prepend (insert-at-0 shift) iterate
    // the full block list.
    pub const block_size: u32 = @intCast(std.heap.page_size_min);

    allocator: std.mem.Allocator,
    offset: i64,
    blocks: std.ArrayList([]align(8) u8),
    vtable: std.ArrayList(i64),
    field_refs: std.ArrayList(i64),
    vector_refs: std.ArrayList(i64),
    struct_buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) !Builder {
        var blocks = std.ArrayList([]align(8) u8).empty;
        errdefer blocks.deinit(allocator);

        const block = try allocator.alignedAlloc(u8, .@"8", Builder.block_size);
        errdefer allocator.free(block);
        // 块必须清零：对齐回退会在输出区间内留下空洞，`write` 会整段输出，
        // 不清零就会把未初始化的堆内容（旧数据）带进序列化结果。
        @memset(block, 0);

        try blocks.append(allocator, block);

        return .{
            .allocator = allocator,
            .offset = 0,
            .blocks = blocks,
            .vtable = std.ArrayList(i64).empty,
            .field_refs = std.ArrayList(i64).empty,
            .vector_refs = std.ArrayList(i64).empty,
            .struct_buffer = std.ArrayList(u8).empty,
        };
    }

    pub fn deinit(self: *Builder) void {
        for (self.blocks.items) |block|
            self.allocator.free(block);
        self.blocks.deinit(self.allocator);
        self.vtable.deinit(self.allocator);
        self.field_refs.deinit(self.allocator);
        self.vector_refs.deinit(self.allocator);
        self.struct_buffer.deinit(self.allocator);
        self.offset = 0;
    }

    inline fn capacity(self: *const Builder) i64 {
        return @intCast(self.blocks.items.len * block_size);
    }

    fn alloc(
        self: *Builder,
        comptime size: u32,
        comptime alignment: u32,
    ) !*align(alignment) [size]u8 {
        comptime {
            if (size > Builder.block_size) @compileError("alloc size too large");
        }

        // 对齐回退留下的空洞与从未写过的字节都落在块中，块在 `init`/`prepend` 时已清零。
        self.offset = std.mem.alignBackward(i64, self.offset, alignment);
        self.offset -= size;

        var head_offset = self.capacity() + self.offset;
        while (head_offset < 0) : (head_offset += block_size)
            try self.prepend();

        const head = self.blocks.items[0];
        return @alignCast(head[@intCast(head_offset)..][0..size]);
    }

    inline fn fromSOffset(self: *const Builder, soffset: i64) Ref {
        const uoffset: u32 = @intCast(self.capacity() + soffset);
        const block_index = @divTrunc(uoffset, block_size);
        const block_offset = @mod(uoffset, block_size);
        const block = self.blocks.items[block_index];
        return Ref{
            .ptr = block.ptr,
            .len = block.len,
            .offset = block_offset,
        };
    }

    inline fn toSOffset(self: *const Builder, ref: Ref) i64 {
        var offset: i64 = 0;
        for (0..self.blocks.items.len) |i| {
            const j = self.blocks.items.len - i - 1;
            const block = self.blocks.items[j];
            if (block.ptr == ref.ptr) {
                return offset - (block_size - ref.offset);
            } else {
                offset -= block_size;
            }
        }

        @panic("invalid ref");
    }

    fn prepend(self: *Builder) !void {
        const block = try self.allocator.alignedAlloc(u8, .@"8", Builder.block_size);
        errdefer self.allocator.free(block);
        // 同 `init`：块必须清零，否则对齐空洞会把旧堆数据带进输出。
        @memset(block, 0);
        try self.blocks.insert(self.allocator, 0, block);
    }

    inline fn getUOffset(self: *const Builder, ref: Ref) u32 {
        const soffset = self.toSOffset(ref);
        if (soffset < self.offset)
            @panic("invalid ref");

        return @intCast(soffset - self.offset);
    }

    fn writeBytes(self: *Builder, value: []const u8, offset: i64) !void {
        const total_size = self.capacity();
        var written: usize = 0;

        const offset_start: usize = @intCast(total_size + offset);

        const offset_end = offset_start + value.len;
        const block_index_start = try std.math.divFloor(usize, offset_start, block_size);
        const block_index_end = try std.math.divCeil(usize, offset_end, block_size);

        for (block_index_start..block_index_end) |block_index| {
            const block = self.blocks.items[block_index];
            const block_start = block_index * block_size;
            const chunk_start = @mod(@max(offset_start, block_start), block_size);
            const chunk_end = @min(block_size, offset_end - block_start);
            const chunk_len = chunk_end - chunk_start;

            @memcpy(block[chunk_start..chunk_end], value[written .. written + chunk_len]);
            written += chunk_len;
        }

        std.debug.assert(written == value.len);
    }

    fn writeString(self: *Builder, value: []const u8) !i64 {
        const value_len: i64 = @intCast(value.len);

        self.offset = std.mem.alignBackward(i64, self.offset - value_len - 1, @sizeOf(u32));
        self.offset -= @sizeOf(u32);

        while (self.capacity() + self.offset < 0)
            try self.prepend();

        const head_start: usize = @intCast(self.capacity() + self.offset);
        writeScalar(u32, self.blocks.items[0][head_start..][0..@sizeOf(u32)], @truncate(value.len));

        const value_offset = self.offset + @sizeOf(u32);
        try self.writeBytes(value, value_offset);
        try self.writeBytes(&.{0}, value_offset + value_len);

        return self.offset;
    }

    fn Unwrap(comptime T: type) type {
        return switch (@typeInfo(T)) {
            .optional => |info| info.child,
            else => T,
        };
    }

    fn Wrap(comptime T: type) type {
        return switch (@typeInfo(T)) {
            .optional => T,
            else => ?T,
        };
    }

    fn wrap(value: anytype) Wrap(@TypeOf(value)) {
        return switch (@typeInfo(@TypeOf(value))) {
            .optional => value,
            else => @as(?@TypeOf(value), value),
        };
    }

    fn getUnionRef(comptime T: type, value: T) ?struct { tag: u8, ref: Ref } {
        const field_names = switch (@typeInfo(T)) {
            .@"union" => |info| info.field_names,
            else => @compileError("expected union type"),
        };

        if (value == .NONE)
            return null;

        inline for (field_names[1..], 1..) |field_name, tag| {
            if (std.mem.eql(u8, field_name, @tagName(value))) {
                const active_field = @field(value, field_name);
                return .{ .tag = tag, .ref = @field(active_field, "#ref") };
            }
        }

        return null;
    }

    pub fn writeTable(self: *Builder, comptime T: type, fields: @field(T, "#constructor")) !T {
        if (@field(T, "#kind") != Kind.Table)
            @compileError("invalid table type");

        const t: *const types.Table = @field(T, "#type");

        var field_id: u16 = 0;
        for (t.fields) |field| {
            switch (field.type) {
                .@"union" => field_id += 2,
                .vector => |vector| field_id += if (vector.element == .@"union") 2 else 1,
                else => field_id += 1,
            }
        }

        // The first thing we need to do is iterate over the fields,
        // write out any string and vector values, and save refs to them.
        try self.field_refs.resize(self.allocator, field_id);
        defer self.field_refs.clearRetainingCapacity();
        @memset(self.field_refs.items, 0);

        field_id = 0;
        inline for (t.fields) |field| {
            defer switch (field.type) {
                .@"union" => field_id += 2,
                .vector => |vector| field_id += if (vector.element == .@"union") 2 else 1,
                else => field_id += 1,
            };

            if (!field.deprecated) {
                switch (field.type) {
                    .string => if (wrap(@field(fields, field.name))) |value| {
                        self.field_refs.items[field_id] = try self.writeString(value);
                    },
                    .vector => |vector_t| if (wrap(@field(fields, field.name))) |value| {
                        const vector_len: u32 = @truncate(vector_t.element_size * value.len);

                        switch (vector_t.element) {
                            .bool, .int, .float, .@"enum", .bit_flags, .@"union" => {
                                self.offset = std.mem.alignBackward(i64, self.offset - vector_len, vector_t.minalign);
                                while (self.capacity() + self.offset < 0)
                                    try self.prepend();

                                const vector_start: usize = @intCast(@mod(self.offset, self.capacity()));
                                for (value, 0..) |item, i| {
                                    const item_offset = vector_start + i * vector_t.element_size;
                                    const block_index = @divFloor(item_offset, block_size);
                                    const block_offset = @mod(item_offset, block_size);
                                    const slot = self.blocks.items[block_index][block_offset..][0..vector_t.element_size];
                                    switch (vector_t.element) {
                                        .bit_flags => writeBitFlags(@TypeOf(item), slot, item),
                                        else => writeScalar(@TypeOf(item), slot, item),
                                    }
                                }
                            },
                            .@"struct" => {
                                try self.struct_buffer.resize(self.allocator, vector_t.element_size);
                                defer self.struct_buffer.clearRetainingCapacity();
                                // 结构体内的 padding 不会被 `writeStruct` 写入，清零后再拷贝进缓冲区。
                                @memset(self.struct_buffer.items, 0);

                                self.offset = std.mem.alignBackward(i64, self.offset - vector_len, vector_t.minalign);
                                while (self.capacity() + self.offset < 0)
                                    try self.prepend();

                                for (value, 0..) |item, i| {
                                    writeStruct(@TypeOf(item), self.struct_buffer.items, item);
                                    const item_offset = self.offset + @as(i64, @intCast(vector_t.element_size * i));
                                    try self.writeBytes(self.struct_buffer.items, item_offset);
                                }
                            },
                            .string => {
                                try self.vector_refs.resize(self.allocator, value.len);
                                defer self.vector_refs.clearRetainingCapacity();
                                for (value, 0..) |item, i|
                                    self.vector_refs.items[i] = try self.writeString(item);

                                for (0..value.len) |i| {
                                    const j = value.len - i - 1;
                                    const item_slot = try self.alloc(@sizeOf(u32), @sizeOf(u32));
                                    const ref = self.vector_refs.items[j];
                                    writeScalar(u32, item_slot, @intCast(ref - self.offset));
                                }
                            },
                            .table => {
                                for (0..value.len) |i| {
                                    const j = value.len - i - 1;
                                    const item = value[j];
                                    const item_slot = try self.alloc(@sizeOf(u32), @sizeOf(u32));
                                    const ref: Ref = @field(item, "#ref");
                                    writeScalar(u32, item_slot, self.getUOffset(ref));
                                }
                            },
                        }

                        std.debug.assert(@mod(self.offset, @sizeOf(u32)) == 0);
                        const len_slot = try self.alloc(@sizeOf(u32), @sizeOf(u32));
                        writeScalar(u32, len_slot, @truncate(value.len));
                        self.field_refs.items[field_id] = self.offset;
                    },
                    else => {},
                }
            }
        }

        try self.vtable.resize(self.allocator, field_id);
        defer self.vtable.clearRetainingCapacity();
        @memset(self.vtable.items, 0);

        const table_end = self.offset;

        field_id = 0;
        inline for (t.fields) |field| {
            defer switch (field.type) {
                .@"union" => field_id += 2,
                .vector => |vector| field_id += if (vector.element == .@"union") 2 else 1,
                else => field_id += 1,
            };

            if (!field.deprecated) {
                const F = Unwrap(@FieldType(@field(T, "#constructor"), field.name));

                switch (field.type) {
                    .bool, .float, .int, .@"enum" => {
                        const field_value: F = @field(fields, field.name);
                        const slot = try self.alloc(@sizeOf(F), @sizeOf(F));
                        writeScalar(F, slot, field_value);
                        self.vtable.items[field_id] = self.offset;
                    },
                    .@"struct" => {
                        if (wrap(@field(fields, field.name))) |field_value| {
                            const struct_t: *const types.Struct = @field(F, "#type");

                            try self.struct_buffer.resize(self.allocator, struct_t.bytesize);
                            defer self.struct_buffer.clearRetainingCapacity();
                            @memset(self.struct_buffer.items, 0);

                            writeStruct(F, self.struct_buffer.items, field_value);

                            self.offset = std.mem.alignBackward(i64, self.offset - struct_t.bytesize, struct_t.minalign);
                            while (self.capacity() + self.offset < 0)
                                try self.prepend();

                            try self.writeBytes(self.struct_buffer.items, self.offset);

                            self.vtable.items[field_id] = self.offset;
                        }
                    },
                    .bit_flags => {
                        if (@field(F, "#kind") != Kind.BitFlags)
                            @compileError("invalid bit flags type");

                        const bit_flags_t: *const types.BitFlags = @field(F, "#type");
                        const size = comptime bit_flags_t.backing_integer.getSize();

                        const field_value: F = @field(fields, field.name);
                        if (getBitFlagsValue(F, field_value) != 0) {
                            const slot = try self.alloc(size, size);
                            writeBitFlags(F, slot, field_value);
                            self.vtable.items[field_id] = self.offset;
                        }
                    },
                    .table, .vector, .string => {
                        if (wrap(@field(fields, field.name))) |field_value| {
                            const slot = try self.alloc(@sizeOf(u32), @sizeOf(u32));

                            const uoffset: u32 = switch (field.type) {
                                .table => self.getUOffset(@field(field_value, "#ref")),
                                .vector, .string => @intCast(self.field_refs.items[field_id] - self.offset),
                                else => unreachable,
                            };

                            writeScalar(u32, slot, uoffset);
                            self.vtable.items[field_id] = self.offset;
                        }
                    },
                    .@"union" => {
                        const field_value: F = @field(fields, field.name);
                        if (getUnionRef(F, field_value)) |entry| {
                            const tag_slot = try self.alloc(1, 1);
                            tag_slot[0] = entry.tag;
                            self.vtable.items[field_id] = self.offset;

                            const ref_slot = try self.alloc(@sizeOf(u32), @sizeOf(u32));
                            std.mem.writeInt(u32, ref_slot, self.getUOffset(entry.ref), .little);
                            self.vtable.items[field_id + 1] = self.offset;
                        }
                    },
                }
            }
        }

        // now we alloc the vtable soffset slot
        const vtable_soffset_slot = try self.alloc(@sizeOf(i32), @sizeOf(i32));
        const table_start = self.offset;

        const vtable_len = self.vtable.items.len;

        for (0..vtable_len) |i| {
            const vtable_slot = try self.alloc(@sizeOf(u16), @sizeOf(u16));

            const j = vtable_len - i - 1;
            if (self.vtable.items[j] != 0) {
                const field_uoffset: u16 = @intCast(self.vtable.items[j] - table_start);
                std.debug.assert(field_uoffset >= @sizeOf(i32));
                std.mem.writeInt(u16, vtable_slot, field_uoffset, .little);
            } else {
                std.mem.writeInt(u16, vtable_slot, 0, .little);
            }
        }

        const table_size_slot = try self.alloc(@sizeOf(u16), @sizeOf(u16));
        const table_size: u16 = @intCast(table_end - table_start);
        std.mem.writeInt(u16, table_size_slot, table_size, .little);

        const vtable_size_slot = try self.alloc(@sizeOf(u16), @sizeOf(u16));
        const vtable_size = @sizeOf(u16) * (2 + vtable_len);
        std.mem.writeInt(u16, vtable_size_slot, @truncate(vtable_size), .little);

        std.debug.assert(@as(i64, @intCast(vtable_size)) == table_start - self.offset);

        const vtable_soffset = @as(i32, @intCast(vtable_size));
        std.mem.writeInt(i32, vtable_soffset_slot, vtable_soffset, .little);

        return .{ .@"#ref" = self.fromSOffset(table_start) };
    }

    pub fn writeRoot(self: *Builder, comptime T: type, root: T) !void {
        if (@field(T, "#kind") != Kind.Table)
            @compileError("root value must be a table type");

        const root_slot = try self.alloc(@sizeOf(u32), @sizeOf(u32));
        const root_ref: Ref = @field(root, "#ref");

        const root_offset = self.getUOffset(root_ref);
        std.mem.writeInt(u32, root_slot, root_offset, .little);
    }

    pub fn write(self: *Builder, writer: *std.Io.Writer) !void {
        if (self.blocks.items.len == 0)
            return error.Empty;

        const head_offset: usize = @intCast(@mod(self.offset, block_size));
        const head = self.blocks.items[0];
        try writer.writeAll(head[head_offset..]);

        for (self.blocks.items[1..]) |block| {
            try writer.writeAll(block);
        }
    }

    pub fn writeAlloc(self: *Builder, allocator: std.mem.Allocator) ![]align(8) const u8 {
        const data = try allocator.alignedAlloc(u8, .@"8", @intCast(@abs(self.offset)));
        errdefer allocator.free(data);

        var writer = std.Io.Writer.fixed(data);
        try self.write(&writer);

        return data;
    }
};

/// 单元测试用的最小 schema：字符串、数字向量、结构体（含定长数组）、`vector<table>`
/// 与自引用表，覆盖校验器与 `Builder` 的各条路径。
const test_schema: types.Schema = .{
    .tables = &.{
        .{ .name = "Leaf", .fields = &.{
            .{ .name = "value", .type = .{ .int = .i32 } },
            .{ .name = "name", .type = .string },
        } },
        .{ .name = "Branch", .fields = &.{
            .{ .name = "leaves", .type = .{ .vector = .{
                .element_size = 4,
                .element = .{ .table = .{ .name = "Leaf" } },
                .minalign = 4,
            } } },
            .{ .name = "tags", .type = .{ .vector = .{
                .element_size = 4,
                .element = .string,
                .minalign = 4,
            } } },
        } },
        .{ .name = "Numbers", .fields = &.{
            .{ .name = "values", .type = .{ .vector = .{
                .element_size = 4,
                .element = .{ .int = .u32 },
                .minalign = 4,
            } } },
        } },
        .{ .name = "Root", .fields = &.{
            .{ .name = "tag", .type = .string },
            .{ .name = "position", .type = .{ .@"struct" = .{ .name = "Position" } } },
            .{ .name = "positions", .type = .{ .vector = .{
                .element_size = 12,
                .element = .{ .@"struct" = .{ .name = "Position" } },
                .minalign = 4,
            } } },
            .{ .name = "branches", .type = .{ .vector = .{
                .element_size = 4,
                .element = .{ .table = .{ .name = "Branch" } },
                .minalign = 4,
            } } },
            .{ .name = "child", .type = .{ .table = .{ .name = "Root" } } },
        } },
    },
    .enums = &.{},
    .unions = &.{},
    .structs = &.{
        .{ .name = "Position", .bytesize = 12, .minalign = 4, .fields = &.{
            .{ .name = "line", .type = .{ .int = .i32 }, .offset = 0 },
            .{ .name = "column", .type = .{ .int = .i32 }, .offset = 4 },
            .{ .name = "flags", .type = .{ .array = &.{
                .len = 4,
                .element_size = 1,
                .element = .bool,
            } }, .offset = 8 },
        } },
    },
    .bit_flags = &.{},
    .root_table = .{ .name = "Root" },
};

const TestPosition = struct {
    pub const @"#kind" = Kind.Struct;
    pub const @"#root" = &test_schema;
    pub const @"#type" = &test_schema.structs[0];

    line: i32 = 0,
    column: i32 = 0,
    flags: [4]bool = .{ false, false, false, false },
};

const TestLeaf = struct {
    pub const @"#kind" = Kind.Table;
    pub const @"#root" = &test_schema;
    pub const @"#type" = &test_schema.tables[0];
    pub const @"#constructor" = struct {
        value: i32 = 0,
        name: ?[]const u8 = null,
    };

    @"#ref": Ref,
};

const TestBranch = struct {
    pub const @"#kind" = Kind.Table;
    pub const @"#root" = &test_schema;
    pub const @"#type" = &test_schema.tables[1];
    pub const @"#constructor" = struct {
        leaves: ?[]const TestLeaf = null,
        tags: ?[]const []const u8 = null,
    };

    @"#ref": Ref,
};

const TestNumbers = struct {
    pub const @"#kind" = Kind.Table;
    pub const @"#root" = &test_schema;
    pub const @"#type" = &test_schema.tables[2];
    pub const @"#constructor" = struct {
        values: ?[]const u32 = null,
    };

    @"#ref": Ref,
};

const TestRoot = struct {
    pub const @"#kind" = Kind.Table;
    pub const @"#root" = &test_schema;
    pub const @"#type" = &test_schema.tables[3];
    pub const @"#constructor" = struct {
        tag: ?[]const u8 = null,
        position: ?TestPosition = null,
        positions: ?[]const TestPosition = null,
        branches: ?[]const TestBranch = null,
        child: ?TestRoot = null,
    };

    @"#ref": Ref,
};

/// 编码一个固定的 `Root` 表：奇数长度的字符串会制造对齐空洞，
/// 结构体与 `vector<table>` 覆盖 `Builder` 的拷贝路径。
fn encodeTestRoot(builder: *Builder) ![]align(8) const u8 {
    const leaf = try builder.writeTable(TestLeaf, .{ .value = 7, .name = "leaf" });
    const branch = try builder.writeTable(TestBranch, .{ .leaves = &.{ leaf, leaf }, .tags = &.{ "a", "bb" } });
    const root = try builder.writeTable(TestRoot, .{
        .tag = "abcde",
        .position = .{ .line = 1, .column = 2, .flags = .{ true, false, true, false } },
        .positions = &.{.{ .line = 3, .column = 4 }},
        .branches = &.{branch},
    });
    try builder.writeRoot(TestRoot, root);

    return builder.writeAlloc(std.testing.allocator);
}

test "Builder 连续两次编码同一输入得到相同字节" {
    const allocator = std.testing.allocator;

    var builder = try Builder.init(allocator);
    const first = try encodeTestRoot(&builder);
    builder.deinit();

    // 同一 `Builder` 再次使用，块是从分配器重新申请的（可能是刚释放的旧堆内存）。
    builder = try Builder.init(allocator);
    const second = try encodeTestRoot(&builder);
    builder.deinit();

    defer allocator.free(first);
    defer allocator.free(second);

    try std.testing.expectEqualSlices(u8, first, second);
}

test "Builder 的对齐空洞被清零" {
    var builder = try Builder.init(std.testing.allocator);
    defer builder.deinit();

    // 未写入的字节（含对齐空洞）直接取自块本身，因此块在分配时必须是 0：
    // 这条断言不依赖分配器恰好给出干净内存。
    try std.testing.expectEqual(@as(u8, 0), std.mem.max(u8, builder.blocks.items[0]));

    // 1 字节分配后再做 8 字节对齐分配：两者之间留下 7 字节空洞，
    // 空洞位于 `write` 的输出区间内，必须是 0。
    const single = try builder.alloc(1, 1);
    single[0] = 0xFF;

    const aligned = try builder.alloc(8, 8);
    @memset(aligned[0..], 0xAA);

    const out = try builder.writeAlloc(std.testing.allocator);
    defer std.testing.allocator.free(out);

    try std.testing.expectEqualSlices(u8, &.{
        0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, // 8 字节对齐分配
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // 7 字节对齐空洞
        0xFF, // 1 字节分配
    }, out);
}

test "校验器接受未对齐的输入缓冲区" {
    const allocator = std.testing.allocator;

    var builder = try Builder.init(allocator);
    defer builder.deinit();

    const root = try builder.writeTable(TestRoot, .{ .tag = "abc" });
    try builder.writeRoot(TestRoot, root);
    const encoded = try builder.writeAlloc(allocator);
    defer allocator.free(encoded);

    // 偏移 1 字节的副本：`decodeRoot` 不再要求 `[]align(8)`。
    const shifted = try allocator.alloc(u8, encoded.len + 1);
    defer allocator.free(shifted);
    @memcpy(shifted[1..], encoded);

    const decoded = try decodeRoot(TestRoot, shifted[1..]);
    const tag = decodeStringField(0, decoded.@"#ref") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("abc", tag);
}

test "校验器拒绝回绕的字符串长度" {
    const allocator = std.testing.allocator;

    var builder = try Builder.init(allocator);
    defer builder.deinit();

    const root = try builder.writeTable(TestRoot, .{ .tag = "abc" });
    try builder.writeRoot(TestRoot, root);
    const encoded = try builder.writeAlloc(allocator);
    defer allocator.free(encoded);

    const corrupted = try allocator.dupe(u8, encoded);
    defer allocator.free(corrupted);

    // 字符串长度前缀位于字符串数据之前 4 字节；改成 0xFFFFFFF8 会让 u32 加法回绕。
    const start = std.mem.indexOf(u8, corrupted, "abc\x00") orelse
        return error.TestUnexpectedResult;
    std.mem.writeInt(u32, corrupted[start - 4 ..][0..4], 0xFFFFFFF8, .little);

    try std.testing.expectError(error.InvalidOffset, decodeRoot(TestRoot, corrupted));
}

test "校验器拒绝元素数范围回绕的向量" {
    const allocator = std.testing.allocator;

    var builder = try Builder.init(allocator);
    defer builder.deinit();

    const root = try builder.writeTable(TestNumbers, .{ .values = &.{ 1, 2, 3 } });
    try builder.writeRoot(TestNumbers, root);
    const encoded = try builder.writeAlloc(allocator);
    defer allocator.free(encoded);

    const corrupted = try allocator.dupe(u8, encoded);
    defer allocator.free(corrupted);

    // 向量布局是 [长度][元素...]；把长度改成 0x40000000，`element_size * vec_len`
    // 在 u32 上会回绕成 0，在 usize 上则超出缓冲区。
    const needle = [_]u8{ 3, 0, 0, 0, 1, 0, 0, 0 };
    const start = std.mem.indexOf(u8, corrupted, &needle) orelse
        return error.TestUnexpectedResult;
    std.mem.writeInt(u32, corrupted[start..][0..4], 0x40000000, .little);

    try std.testing.expectError(error.VectorLengthInvalid, decodeRoot(TestNumbers, corrupted));
}

test "校验器拒绝超深嵌套" {
    const allocator = std.testing.allocator;

    var builder = try Builder.init(allocator);
    defer builder.deinit();

    var node: ?TestRoot = null;
    var i: usize = 0;
    while (i < max_depth + 8) : (i += 1)
        node = try builder.writeTable(TestRoot, .{ .child = node });

    try builder.writeRoot(TestRoot, node.?);
    const encoded = try builder.writeAlloc(allocator);
    defer allocator.free(encoded);

    try std.testing.expectError(error.TooDeep, decodeRoot(TestRoot, encoded));
}

test "校验器按节点预算拒绝共享 DAG 放大" {
    const allocator = std.testing.allocator;

    var builder = try Builder.init(allocator);
    defer builder.deinit();

    const leaf = try builder.writeTable(TestLeaf, .{ .value = 1, .name = "x" });

    const leaves = try allocator.alloc(TestLeaf, 32);
    defer allocator.free(leaves);
    @memset(leaves, leaf);

    const branch = try builder.writeTable(TestBranch, .{ .leaves = leaves });

    // 同一张 `Branch` 表被 32 个元素引用：节点数 32 * 32 远超输入字节能允许的预算。
    const branches = try allocator.alloc(TestBranch, 32);
    defer allocator.free(branches);
    @memset(branches, branch);

    const root = try builder.writeTable(TestRoot, .{ .branches = branches });
    try builder.writeRoot(TestRoot, root);
    const encoded = try builder.writeAlloc(allocator);
    defer allocator.free(encoded);

    try std.testing.expectError(error.TooManyNodes, decodeRoot(TestRoot, encoded));
}

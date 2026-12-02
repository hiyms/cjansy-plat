const std = @import("std");

const flatbuffers = @import("flatbuffers");

const @"#schema": flatbuffers.types.Schema = @import("golden.zon");

pub const Demo = struct {
pub const @"Kind" = enum(u8) {
    pub const @"#kind" = flatbuffers.Kind.Enum;
    pub const @"#root" = &@"#schema";
    pub const @"#type" = &@"#schema".enums[0];

    @"KIND_NONE" = 0,
    @"KIND_LEAF" = 1,
};

pub const Flags = packed struct {
    pub const @"#kind" = flatbuffers.Kind.BitFlags;
    pub const @"#root" = &@"#schema";
    pub const @"#type" = &@"#schema".bit_flags[0];

    @"IsConst": bool = false,
    @"IsPublic": bool = false,
};

pub const @"Position" = struct {
    pub const @"#kind" = flatbuffers.Kind.Struct;
    pub const @"#root" = &@"#schema";
    pub const @"#type" = &@"#schema".structs[0];
    @"line": i32,
    @"column": i32,
};

pub const @"AnyNode" = union(enum(u8)) {
    pub const @"#kind" = flatbuffers.Kind.Union;
    pub const @"#root" = &@"#schema";
    pub const @"#type" = &@"#schema".unions[0];

    NONE: void = 0,
    @"NODE": @"Demo".@"Node" = 1,
    @"LEAF": @"Demo".@"Leaf" = 2,
};

pub const @"Node" = struct {
    pub const @"#kind" = flatbuffers.Kind.Table;
    pub const @"#root" = &@"#schema";
    pub const @"#type" = &@"#schema".tables[0];
    pub const @"#constructor" = struct {
@"name": ?[]const u8 = null, @"kind": @"Demo".@"Kind" = @fromBackingInt(0), @"flags": @"Demo".@"Flags" = .{}, @"pos": ?@"Demo".@"Position" = null, @"child": @"Demo".@"AnyNode" = .NONE, @"leaves": ?[]const @"Demo".@"Leaf" = null, @"labels": ?[]const []const u8 = null, };

    @"#ref": flatbuffers.Ref,

    pub fn @"name"(@"#self": @"Node") ?flatbuffers.String {
        return flatbuffers.decodeStringField(0, @"#self".@"#ref");
    }

    pub fn @"kind"(@"#self": @"Node") @"Demo".@"Kind" {
        return flatbuffers.decodeEnumField(@"Demo".@"Kind", 1, @"#self".@"#ref", @fromBackingInt(0));
    }

    pub fn @"flags"(@"#self": @"Node") @"Demo".@"Flags" {
        return flatbuffers.decodeBitFlagsField(@"Demo".@"Flags", 2, @"#self".@"#ref", Demo.Flags{});
    }

    pub fn @"pos"(@"#self": @"Node") ?@"Demo".@"Position" {
        return flatbuffers.decodeStructField(@"Demo".@"Position", 3, @"#self".@"#ref");
    }

    pub fn @"child"(@"#self": @"Node") @"Demo".@"AnyNode" {
        return flatbuffers.decodeUnionField(@"Demo".@"AnyNode", 4, 5, @"#self".@"#ref");
    }

    pub fn @"leaves"(@"#self": @"Node") ?flatbuffers.Vector(@"Demo".@"Leaf") {
        return flatbuffers.decodeVectorField(@"Demo".@"Leaf", 6, @"#self".@"#ref");
    }

    pub fn @"labels"(@"#self": @"Node") ?flatbuffers.Vector(flatbuffers.String) {
        return flatbuffers.decodeVectorField(flatbuffers.String, 7, @"#self".@"#ref");
    }

};

pub const @"Leaf" = struct {
    pub const @"#kind" = flatbuffers.Kind.Table;
    pub const @"#root" = &@"#schema";
    pub const @"#type" = &@"#schema".tables[1];
    pub const @"#constructor" = struct {
@"value": i32 = 0, };

    @"#ref": flatbuffers.Ref,

    pub fn @"value"(@"#self": @"Leaf") i32 {
        return flatbuffers.decodeScalarField(i32, 0, @"#self".@"#ref", 0);
    }

};

};

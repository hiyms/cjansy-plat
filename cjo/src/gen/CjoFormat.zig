const std = @import("std");

const flatbuffers = @import("flatbuffers");

const @"#schema": flatbuffers.types.Schema = @import("CjoFormat.zon");

pub const PackageFormat = struct {
    pub const AccessLevel = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[0];

        Public = 0,
        Protected = 1,
        Internal = 2,
    };

    pub const AccessModifier = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[1];

        Private = 0,
        Internal = 1,
        Protected = 2,
        Public = 3,
    };

    pub const AnnoKind = enum(u16) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[2];

        Deprecated = 0,
        TestRegistration = 1,
        Frozen = 2,
        Custom = 3,
        JavaMirror = 4,
        JavaImpl = 5,
        ObjCMirror = 6,
        ObjCImpl = 7,
        ForeignName = 8,
        JavaHasDefault = 9,
        Annotation = 10,
        Java = 11,
        ObjC = 12,
        ArkTS = 13,
        RawValue = 14,
        HasThis = 15,
    };

    pub const BuiltInType = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[3];

        Array = 0,
        VArray = 1,
        CPointer = 2,
        CString = 3,
        CFunc = 4,
        Copy = 5,
    };

    pub const CallKind = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[4];

        NA = 0,
        CallDeclaredFunction = 1,
        CallObjectCreation = 2,
        CallStructCreation = 3,
        CallSuperFunction = 4,
        CallVariadicFunction = 5,
        CallFunctionPtr = 6,
        CallAnnotation = 7,
        CallBuiltinFunction = 8,
        CallIntrinsicFunction = 9,
    };

    pub const DeclKind = enum(u16) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[5];

        InvalidDecl = 0,
        ClassDecl = 1,
        InterfaceDecl = 2,
        FuncDecl = 3,
        PropDecl = 4,
        VarDecl = 5,
        VarWithPatternDecl = 6,
        FuncParam = 7,
        StructDecl = 8,
        EnumDecl = 9,
        ExtendDecl = 10,
        TypeAliasDecl = 11,
        GenericParamDecl = 12,
        BuiltInDecl = 13,
        ThisParam = 14,
        _,
    };

    pub const ExprKind = enum(u16) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[6];

        InvalidExpr = 0,
        WildcardExpr = 1,
        PrimitiveTypeExpr = 2,
        ReturnExpr = 3,
        JumpExpr = 4,
        MemberAccess = 5,
        RefExpr = 6,
        CallExpr = 7,
        UnaryExpr = 8,
        IncOrDecExpr = 9,
        LitConstExpr = 10,
        BinaryExpr = 11,
        SubscriptExpr = 12,
        AssignExpr = 13,
        ArrayExpr = 14,
        PointerExpr = 15,
        TypeConvExpr = 16,
        ThrowExpr = 17,
        SpawnExpr = 18,
        ArrayLit = 19,
        TupleLit = 20,
        MatchExpr = 21,
        LetPatternDestructor = 22,
        IfExpr = 23,
        TryExpr = 24,
        WhileExpr = 25,
        DoWhileExpr = 26,
        LambdaExpr = 27,
        Block = 28,
        MatchCase = 29,
        MatchCaseOther = 30,
        AdjointExpr = 31,
        GradExpr = 32,
        ValWithGradExpr = 33,
        VJPExpr = 34,
        ForInExpr = 35,
        IfAvailableExpr = 36,
        PerformExpr = 37,
        ResumeExpr = 38,
        ExclaveExpr = 39,
        _,
    };

    pub const ForInKind = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[7];

        NA = 0,
        Range = 1,
        String = 2,
        Iterator = 3,
    };

    pub const LitConstKind = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[8];

        Integer = 0,
        RuneByte = 1,
        Float = 2,
        Rune = 3,
        String = 4,
        JString = 5,
        Bool = 6,
        Unit = 7,
    };

    pub const LocalMode = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[9];

        NOT = 0,
        FULL = 1,
        HALF = 2,
    };

    pub const OperatorKind = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[10];

        NA = 0,
        Index = 1,
        Call = 2,
        Not = 3,
        Power = 4,
        Multiply = 5,
        Divide = 6,
        Remainder = 7,
        Add = 8,
        Subtract = 9,
        BitLeftShift = 10,
        BitRightShift = 11,
        LT = 12,
        LE = 13,
        GT = 14,
        GE = 15,
        Equal = 16,
        NotEqual = 17,
        BitAnd = 18,
        BitXor = 19,
        BitOr = 20,
        PostInc = 21,
        PostDec = 22,
        Is = 23,
        As = 24,
        LogicAnd = 25,
        LogicOr = 26,
        Coalescing = 27,
        Pipeline = 28,
        Composition = 29,
        Assign = 30,
        PowerAssign = 31,
        MultiplyAssign = 32,
        DivideAssign = 33,
        RemainderAssign = 34,
        AddAssign = 35,
        SubtractAssign = 36,
        LeftShiftAssign = 37,
        RightShiftAssign = 38,
        BitAndAssign = 39,
        BitXorAssign = 40,
        BitOrAssign = 41,
        LogicAndAssign = 42,
        LogicOrAssign = 43,
    };

    pub const OptimizationLevel = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[11];

        O0 = 0,
        O1 = 1,
        O2 = 2,
        O3 = 3,
        Os = 4,
        Oz = 5,
    };

    pub const OverflowPolicy = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[12];

        NA = 0,
        Checked = 1,
        Wrapping = 2,
        Throwing = 3,
        Saturating = 4,
    };

    pub const PackageKind = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[13];

        Normal = 0,
        Macro = 1,
        Foreign = 2,
        Mock = 3,
        _,
    };

    pub const PatternKind = enum(i8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[14];

        InvalidPattern = 0,
        ConstPattern = 1,
        WildcardPattern = 2,
        VarPattern = 3,
        TuplePattern = 4,
        TypePattern = 5,
        EnumPattern = 6,
        ExceptTypePattern = 7,
        CommandTypePattern = 8,
    };

    pub const StringKind = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[15];

        Normal = 0,
        JString = 1,
        MultiLine = 2,
        MultiLineRaw = 3,
    };

    pub const TypeKind = enum(u16) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[16];

        Invalid = 0,
        Unit = 1,
        Int8 = 2,
        Int16 = 3,
        Int32 = 4,
        Int64 = 5,
        IntNative = 6,
        UInt8 = 7,
        UInt16 = 8,
        UInt32 = 9,
        UInt64 = 10,
        UIntNative = 11,
        Float16 = 12,
        Float32 = 13,
        Float64 = 14,
        Rune = 15,
        Nothing = 16,
        Bool = 17,
        Tuple = 18,
        Enum = 19,
        Func = 20,
        Struct = 21,
        Array = 22,
        VArray = 23,
        CPointer = 24,
        CString = 25,
        Class = 26,
        Interface = 27,
        Type = 28,
        Generic = 29,
        _,
    };

    pub const CjoVersion = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[0];
        major_num: u8,
        minor_num: u8,
        patch_num: u8,
    };

    pub const CompositeValueIndex = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[1];
        idx: u32,
    };

    pub const DeclHash = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[2];
        instVar: u64,
        virt: u64,
        sig: u64,
        srcUse: u64,
        bodyHash: u64,
    };

    pub const Float32Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[3];
        val: f32,
    };

    pub const Float64Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[4];
        val: f64,
    };

    pub const Int16Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[5];
        val: i16,
    };

    pub const Int32Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[6];
        val: i32,
    };

    pub const Int64Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[7];
        val: i64,
    };

    pub const Int8Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[8];
        val: i8,
    };

    pub const Position = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[9];
        file: u32,
        pkgId: u32,
        line: i32,
        column: i32,
        ignore: bool,
    };

    pub const UInt16Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[10];
        val: u16,
    };

    pub const UInt32Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[11];
        val: u32,
    };

    pub const UInt64Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[12];
        val: u64,
    };

    pub const UInt8Value = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[13];
        val: u8,
    };

    pub const ConstValue = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[0];

        NONE: void = 0,
        Int8Value: PackageFormat.Int8Value = 1,
        UInt8Value: PackageFormat.UInt8Value = 2,
        Int16Value: PackageFormat.Int16Value = 3,
        UInt16Value: PackageFormat.UInt16Value = 4,
        Int32Value: PackageFormat.Int32Value = 5,
        UInt32Value: PackageFormat.UInt32Value = 6,
        Int64Value: PackageFormat.Int64Value = 7,
        UInt64Value: PackageFormat.UInt64Value = 8,
        Float32Value: PackageFormat.Float32Value = 9,
        Float64Value: PackageFormat.Float64Value = 10,
        ArrayValue: PackageFormat.ArrayValue = 11,
        StringValue: flatbuffers.String = 12,
        CompositeValue: PackageFormat.CompositeValueIndex = 13,
    };

    pub const DeclInfo = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[1];

        NONE: void = 0,
        ClassInfo: PackageFormat.ClassInfo = 1,
        InterfaceInfo: PackageFormat.InterfaceInfo = 2,
        StructInfo: PackageFormat.StructInfo = 3,
        EnumInfo: PackageFormat.EnumInfo = 4,
        ExtendInfo: PackageFormat.ExtendInfo = 5,
        PropInfo: PackageFormat.PropInfo = 6,
        VarInfo: PackageFormat.VarInfo = 7,
        VarWithPatternInfo: PackageFormat.VarWithPatternInfo = 8,
        ParamInfo: PackageFormat.ParamInfo = 9,
        FuncInfo: PackageFormat.FuncInfo = 10,
        BuiltInInfo: PackageFormat.BuiltInInfo = 11,
        AliasInfo: PackageFormat.AliasInfo = 12,
    };

    pub const ExprInfo = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[2];

        NONE: void = 0,
        CallInfo: PackageFormat.CallInfo = 1,
        UnaryInfo: PackageFormat.UnaryInfo = 2,
        BinaryInfo: PackageFormat.BinaryInfo = 3,
        IncOrDecInfo: PackageFormat.IncOrDecInfo = 4,
        LitConstInfo: PackageFormat.LitConstInfo = 5,
        ReferenceInfo: PackageFormat.ReferenceInfo = 6,
        LambdaInfo: PackageFormat.LambdaInfo = 7,
        AssignInfo: PackageFormat.AssignInfo = 8,
        ArrayInfo: PackageFormat.ArrayInfo = 9,
        JumpInfo: PackageFormat.JumpInfo = 10,
        FuncArgInfo: PackageFormat.FuncArgInfo = 11,
        SubscriptInfo: PackageFormat.SubscriptInfo = 12,
        MatchInfo: PackageFormat.MatchInfo = 13,
        BlockInfo: PackageFormat.BlockInfo = 14,
        TryInfo: PackageFormat.TryInfo = 15,
        LetPatternDestructorInfo: PackageFormat.LetPatternDestructorInfo = 16,
        ForInInfo: PackageFormat.ForInInfo = 17,
        MatchCaseInfo: PackageFormat.MatchCaseInfo = 18,
        SpawnInfo: PackageFormat.SpawnInfo = 19,
    };

    pub const SemaTyInfo = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[3];

        NONE: void = 0,
        FuncTyInfo: PackageFormat.FuncTyInfo = 1,
        CompositeTyInfo: PackageFormat.CompositeTyInfo = 2,
        GenericTyInfo: PackageFormat.GenericTyInfo = 3,
        ArrayTyInfo: PackageFormat.ArrayTyInfo = 4,
    };

    pub const AliasInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[0];
        pub const @"#constructor" = struct {
            aliasedTy: u32 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn aliasedTy(@"#self": AliasInfo) u32 {
            return flatbuffers.decodeScalarField(u32, 0, @"#self".@"#ref", 0);
        }
    };

    pub const Anno = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[1];
        pub const @"#constructor" = struct {
            kind: PackageFormat.AnnoKind = @fromBackingInt(0),
            identifier: ?[]const u8 = null,
            args: ?[]const PackageFormat.AnnoArg = null,
            target: ?PackageFormat.FullId = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn kind(@"#self": Anno) PackageFormat.AnnoKind {
            return flatbuffers.decodeEnumField(PackageFormat.AnnoKind, 0, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn identifier(@"#self": Anno) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn args(@"#self": Anno) ?flatbuffers.Vector(PackageFormat.AnnoArg) {
            return flatbuffers.decodeVectorField(PackageFormat.AnnoArg, 2, @"#self".@"#ref");
        }

        pub fn target(@"#self": Anno) ?PackageFormat.FullId {
            return flatbuffers.decodeTableField(PackageFormat.FullId, 3, @"#self".@"#ref");
        }
    };

    pub const AnnoArg = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[2];
        pub const @"#constructor" = struct {
            name: ?[]const u8 = null,
            expr: u32 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn name(@"#self": AnnoArg) ?flatbuffers.String {
            return flatbuffers.decodeStringField(0, @"#self".@"#ref");
        }

        pub fn expr(@"#self": AnnoArg) u32 {
            return flatbuffers.decodeScalarField(u32, 1, @"#self".@"#ref", 0);
        }
    };

    pub const ArrayInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[3];
        pub const @"#constructor" = struct {
            initFunc: ?PackageFormat.FullId = null,
            isValueArray: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn initFunc(@"#self": ArrayInfo) ?PackageFormat.FullId {
            return flatbuffers.decodeTableField(PackageFormat.FullId, 0, @"#self".@"#ref");
        }

        pub fn isValueArray(@"#self": ArrayInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }
    };

    pub const ArrayTyInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[4];
        pub const @"#constructor" = struct {
            dimsOrSize: i64 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn dimsOrSize(@"#self": ArrayTyInfo) i64 {
            return flatbuffers.decodeScalarField(i64, 0, @"#self".@"#ref", 0);
        }
    };

    pub const ArrayValue = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[5];
        pub const @"#constructor" = struct {
            val_type: ?[]const u32 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn val_type(@"#self": ArrayValue) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }
    };

    pub const AssignInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[6];
        pub const @"#constructor" = struct {
            isCompound: bool = false,
            op: PackageFormat.OperatorKind = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn isCompound(@"#self": AssignInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn op(@"#self": AssignInfo) PackageFormat.OperatorKind {
            return flatbuffers.decodeEnumField(PackageFormat.OperatorKind, 1, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const AutoDiffInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[7];
        pub const @"#constructor" = struct {
            isDiff: bool = false,
            isAdj: bool = false,
            primal: ?[]const u8 = null,
            excepts: ?[]const []const u8 = null,
            includes: ?[]const []const u8 = null,
            stage: u64 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isDiff(@"#self": AutoDiffInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn isAdj(@"#self": AutoDiffInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn primal(@"#self": AutoDiffInfo) ?flatbuffers.String {
            return flatbuffers.decodeStringField(2, @"#self".@"#ref");
        }

        pub fn excepts(@"#self": AutoDiffInfo) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 3, @"#self".@"#ref");
        }

        pub fn includes(@"#self": AutoDiffInfo) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 4, @"#self".@"#ref");
        }

        pub fn stage(@"#self": AutoDiffInfo) u64 {
            return flatbuffers.decodeScalarField(u64, 5, @"#self".@"#ref", 0);
        }
    };

    pub const BinaryInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[8];
        pub const @"#constructor" = struct {
            op: PackageFormat.OperatorKind = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn op(@"#self": BinaryInfo) PackageFormat.OperatorKind {
            return flatbuffers.decodeEnumField(PackageFormat.OperatorKind, 0, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const BlockInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[9];
        pub const @"#constructor" = struct {
            isExpr: ?[]const bool = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isExpr(@"#self": BlockInfo) ?flatbuffers.Vector(bool) {
            return flatbuffers.decodeVectorField(bool, 0, @"#self".@"#ref");
        }
    };

    pub const BuiltInInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[10];
        pub const @"#constructor" = struct {
            builtInType: PackageFormat.BuiltInType = @fromBackingInt(0),
            body: ?[]const u32 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn builtInType(@"#self": BuiltInInfo) PackageFormat.BuiltInType {
            return flatbuffers.decodeEnumField(PackageFormat.BuiltInType, 0, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn body(@"#self": BuiltInInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }
    };

    pub const CallInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[11];
        pub const @"#constructor" = struct {
            hasSideEffect: bool = false,
            callKind: PackageFormat.CallKind = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn hasSideEffect(@"#self": CallInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn callKind(@"#self": CallInfo) PackageFormat.CallKind {
            return flatbuffers.decodeEnumField(PackageFormat.CallKind, 1, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const ClassInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[12];
        pub const @"#constructor" = struct {
            inheritedTypes: ?[]const u32 = null,
            body: ?[]const u32 = null,
            adInfo: ?PackageFormat.AutoDiffInfo = null,
            isAnno: bool = false,
            annoTargets: u8 = 0,
            runtimeVisible: bool = false,
            annoTargets2: u8 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn inheritedTypes(@"#self": ClassInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 0, @"#self".@"#ref");
        }

        pub fn body(@"#self": ClassInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }

        pub fn adInfo(@"#self": ClassInfo) ?PackageFormat.AutoDiffInfo {
            return flatbuffers.decodeTableField(PackageFormat.AutoDiffInfo, 2, @"#self".@"#ref");
        }

        pub fn isAnno(@"#self": ClassInfo) bool {
            return flatbuffers.decodeScalarField(bool, 3, @"#self".@"#ref", false);
        }

        pub fn annoTargets(@"#self": ClassInfo) u8 {
            return flatbuffers.decodeScalarField(u8, 4, @"#self".@"#ref", 0);
        }

        pub fn runtimeVisible(@"#self": ClassInfo) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }

        pub fn annoTargets2(@"#self": ClassInfo) u8 {
            return flatbuffers.decodeScalarField(u8, 6, @"#self".@"#ref", 0);
        }
    };

    pub const CompilationOptions = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[13];
        pub const @"#constructor" = struct {
            optimization_level: PackageFormat.OptimizationLevel = @fromBackingInt(0),
            debug: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn optimization_level(@"#self": CompilationOptions) PackageFormat.OptimizationLevel {
            return flatbuffers.decodeEnumField(PackageFormat.OptimizationLevel, 0, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn debug(@"#self": CompilationOptions) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }
    };

    pub const CompositeTyInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[14];
        pub const @"#constructor" = struct {
            declPtr: ?PackageFormat.FullId = null,
            isThisTy: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn declPtr(@"#self": CompositeTyInfo) ?PackageFormat.FullId {
            return flatbuffers.decodeTableField(PackageFormat.FullId, 0, @"#self".@"#ref");
        }

        pub fn isThisTy(@"#self": CompositeTyInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }
    };

    pub const CompositeValue = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[15];
        pub const @"#constructor" = struct {
            type: u32 = 0,
            fields: ?[]const PackageFormat.MemberValue = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn @"type"(@"#self": CompositeValue) u32 {
            return flatbuffers.decodeScalarField(u32, 0, @"#self".@"#ref", 0);
        }

        pub fn fields(@"#self": CompositeValue) ?flatbuffers.Vector(PackageFormat.MemberValue) {
            return flatbuffers.decodeVectorField(PackageFormat.MemberValue, 1, @"#self".@"#ref");
        }
    };

    pub const Constraint = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[16];
        pub const @"#constructor" = struct {
            begin: ?PackageFormat.Position = null,
            end: ?PackageFormat.Position = null,
            type: u32 = 0,
            uppers: ?[]const u32 = null,
            isImplicitlyIntroduced: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn begin(@"#self": Constraint) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 0, @"#self".@"#ref");
        }

        pub fn end(@"#self": Constraint) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": Constraint) u32 {
            return flatbuffers.decodeScalarField(u32, 2, @"#self".@"#ref", 0);
        }

        pub fn uppers(@"#self": Constraint) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 3, @"#self".@"#ref");
        }

        pub fn isImplicitlyIntroduced(@"#self": Constraint) bool {
            return flatbuffers.decodeScalarField(bool, 4, @"#self".@"#ref", false);
        }
    };

    pub const Decl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[17];
        pub const @"#constructor" = struct {
            kind: PackageFormat.DeclKind = @fromBackingInt(0),
            isTopLevel: bool = false,
            fullPkgName: ?[]const u8 = null,
            genericDecl: ?PackageFormat.FullId = null,
            generic: ?PackageFormat.Generic = null,
            begin: ?PackageFormat.Position = null,
            end: ?PackageFormat.Position = null,
            identifier: ?[]const u8 = null,
            identifierPos: ?PackageFormat.Position = null,
            attributes: ?[]const u64 = null,
            annotations: ?[]const PackageFormat.Anno = null,
            type: u32 = 0,
            mangledName: ?[]const u8 = null,
            exportId: ?[]const u8 = null,
            mangledBeforeSema: ?[]const u8 = null,
            hash: ?PackageFormat.DeclHash = null,
            info_type: PackageFormat.DeclInfo = .NONE,
            dependencies: ?[]const PackageFormat.FullId = null,
            tyMode: ?PackageFormat.Mode = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn kind(@"#self": Decl) PackageFormat.DeclKind {
            return flatbuffers.decodeEnumField(PackageFormat.DeclKind, 0, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn isTopLevel(@"#self": Decl) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn fullPkgName(@"#self": Decl) ?flatbuffers.String {
            return flatbuffers.decodeStringField(2, @"#self".@"#ref");
        }

        pub fn genericDecl(@"#self": Decl) ?PackageFormat.FullId {
            return flatbuffers.decodeTableField(PackageFormat.FullId, 3, @"#self".@"#ref");
        }

        pub fn generic(@"#self": Decl) ?PackageFormat.Generic {
            return flatbuffers.decodeTableField(PackageFormat.Generic, 4, @"#self".@"#ref");
        }

        pub fn begin(@"#self": Decl) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn end(@"#self": Decl) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 6, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": Decl) ?flatbuffers.String {
            return flatbuffers.decodeStringField(7, @"#self".@"#ref");
        }

        pub fn identifierPos(@"#self": Decl) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 8, @"#self".@"#ref");
        }

        pub fn attributes(@"#self": Decl) ?flatbuffers.Vector(u64) {
            return flatbuffers.decodeVectorField(u64, 9, @"#self".@"#ref");
        }

        pub fn annotations(@"#self": Decl) ?flatbuffers.Vector(PackageFormat.Anno) {
            return flatbuffers.decodeVectorField(PackageFormat.Anno, 10, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": Decl) u32 {
            return flatbuffers.decodeScalarField(u32, 11, @"#self".@"#ref", 0);
        }

        pub fn mangledName(@"#self": Decl) ?flatbuffers.String {
            return flatbuffers.decodeStringField(12, @"#self".@"#ref");
        }

        pub fn exportId(@"#self": Decl) ?flatbuffers.String {
            return flatbuffers.decodeStringField(13, @"#self".@"#ref");
        }

        pub fn mangledBeforeSema(@"#self": Decl) ?flatbuffers.String {
            return flatbuffers.decodeStringField(14, @"#self".@"#ref");
        }

        pub fn hash(@"#self": Decl) ?PackageFormat.DeclHash {
            return flatbuffers.decodeStructField(PackageFormat.DeclHash, 15, @"#self".@"#ref");
        }

        pub fn info_type(@"#self": Decl) PackageFormat.DeclInfo {
            return flatbuffers.decodeUnionField(PackageFormat.DeclInfo, 16, 17, @"#self".@"#ref");
        }

        pub fn dependencies(@"#self": Decl) ?flatbuffers.Vector(PackageFormat.FullId) {
            return flatbuffers.decodeVectorField(PackageFormat.FullId, 18, @"#self".@"#ref");
        }

        pub fn tyMode(@"#self": Decl) ?PackageFormat.Mode {
            return flatbuffers.decodeTableField(PackageFormat.Mode, 19, @"#self".@"#ref");
        }
    };

    pub const EnumInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[18];
        pub const @"#constructor" = struct {
            inheritedTypes: ?[]const u32 = null,
            body: ?[]const u32 = null,
            adInfo: ?PackageFormat.AutoDiffInfo = null,
            hasArguments: bool = false,
            nonExhaustive: bool = false,
            ellipsisPos: ?PackageFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn inheritedTypes(@"#self": EnumInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 0, @"#self".@"#ref");
        }

        pub fn body(@"#self": EnumInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }

        pub fn adInfo(@"#self": EnumInfo) ?PackageFormat.AutoDiffInfo {
            return flatbuffers.decodeTableField(PackageFormat.AutoDiffInfo, 2, @"#self".@"#ref");
        }

        pub fn hasArguments(@"#self": EnumInfo) bool {
            return flatbuffers.decodeScalarField(bool, 3, @"#self".@"#ref", false);
        }

        pub fn nonExhaustive(@"#self": EnumInfo) bool {
            return flatbuffers.decodeScalarField(bool, 4, @"#self".@"#ref", false);
        }

        pub fn ellipsisPos(@"#self": EnumInfo) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 5, @"#self".@"#ref");
        }
    };

    pub const Expr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[19];
        pub const @"#constructor" = struct {
            kind: PackageFormat.ExprKind = @fromBackingInt(0),
            begin: ?PackageFormat.Position = null,
            end: ?PackageFormat.Position = null,
            mapExpr: u32 = 0,
            operands: ?[]const u32 = null,
            type: u32 = 0,
            overflowPolicy: PackageFormat.OverflowPolicy = @fromBackingInt(0),
            info_type: PackageFormat.ExprInfo = .NONE,
            tyMode: ?PackageFormat.Mode = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn kind(@"#self": Expr) PackageFormat.ExprKind {
            return flatbuffers.decodeEnumField(PackageFormat.ExprKind, 0, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn begin(@"#self": Expr) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn end(@"#self": Expr) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn mapExpr(@"#self": Expr) u32 {
            return flatbuffers.decodeScalarField(u32, 3, @"#self".@"#ref", 0);
        }

        pub fn operands(@"#self": Expr) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 4, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": Expr) u32 {
            return flatbuffers.decodeScalarField(u32, 5, @"#self".@"#ref", 0);
        }

        pub fn overflowPolicy(@"#self": Expr) PackageFormat.OverflowPolicy {
            return flatbuffers.decodeEnumField(PackageFormat.OverflowPolicy, 6, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn info_type(@"#self": Expr) PackageFormat.ExprInfo {
            return flatbuffers.decodeUnionField(PackageFormat.ExprInfo, 7, 8, @"#self".@"#ref");
        }

        pub fn tyMode(@"#self": Expr) ?PackageFormat.Mode {
            return flatbuffers.decodeTableField(PackageFormat.Mode, 9, @"#self".@"#ref");
        }
    };

    pub const ExtendInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[20];
        pub const @"#constructor" = struct {
            inheritedTypes: ?[]const u32 = null,
            body: ?[]const u32 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn inheritedTypes(@"#self": ExtendInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 0, @"#self".@"#ref");
        }

        pub fn body(@"#self": ExtendInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }
    };

    pub const FeatureId = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[21];
        pub const @"#constructor" = struct {
            identifiers: ?[]const []const u8 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn identifiers(@"#self": FeatureId) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 0, @"#self".@"#ref");
        }
    };

    pub const FeaturesDirective = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[22];
        pub const @"#constructor" = struct {
            featuresSet: ?PackageFormat.FeaturesSet = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn featuresSet(@"#self": FeaturesDirective) ?PackageFormat.FeaturesSet {
            return flatbuffers.decodeTableField(PackageFormat.FeaturesSet, 0, @"#self".@"#ref");
        }
    };

    pub const FeaturesSet = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[23];
        pub const @"#constructor" = struct {
            features: ?[]const PackageFormat.FeatureId = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn features(@"#self": FeaturesSet) ?flatbuffers.Vector(PackageFormat.FeatureId) {
            return flatbuffers.decodeVectorField(PackageFormat.FeatureId, 0, @"#self".@"#ref");
        }
    };

    pub const FileInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[24];
        pub const @"#constructor" = struct {
            fileID: u32 = 0,
            begin: ?PackageFormat.Position = null,
            end: ?PackageFormat.Position = null,
            feature: ?PackageFormat.FeaturesDirective = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn fileID(@"#self": FileInfo) u32 {
            return flatbuffers.decodeScalarField(u32, 0, @"#self".@"#ref", 0);
        }

        pub fn begin(@"#self": FileInfo) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn end(@"#self": FileInfo) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn feature(@"#self": FileInfo) ?PackageFormat.FeaturesDirective {
            return flatbuffers.decodeTableField(PackageFormat.FeaturesDirective, 3, @"#self".@"#ref");
        }
    };

    pub const ForInInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[25];
        pub const @"#constructor" = struct {
            pattern: ?PackageFormat.Pattern = null,
            forInKind: PackageFormat.ForInKind = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn pattern(@"#self": ForInInfo) ?PackageFormat.Pattern {
            return flatbuffers.decodeTableField(PackageFormat.Pattern, 0, @"#self".@"#ref");
        }

        pub fn forInKind(@"#self": ForInInfo) PackageFormat.ForInKind {
            return flatbuffers.decodeEnumField(PackageFormat.ForInKind, 1, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const FullId = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[26];
        pub const @"#constructor" = struct {
            pkgId: i32 = 0,
            decl: ?[]const u8 = null,
            index: u32 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn pkgId(@"#self": FullId) i32 {
            return flatbuffers.decodeScalarField(i32, 0, @"#self".@"#ref", 0);
        }

        pub fn decl(@"#self": FullId) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn index(@"#self": FullId) u32 {
            return flatbuffers.decodeScalarField(u32, 2, @"#self".@"#ref", 0);
        }
    };

    pub const FuncArgInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[27];
        pub const @"#constructor" = struct {
            withInout: bool = false,
            isDefaultVal: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn withInout(@"#self": FuncArgInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn isDefaultVal(@"#self": FuncArgInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }
    };

    pub const FuncBody = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[28];
        pub const @"#constructor" = struct {
            paramLists: ?[]const PackageFormat.FuncParamList = null,
            retType: u32 = 0,
            body: u32 = 0,
            always: bool = false,
            captureKind: u8 = 0,
            retTyMode: ?PackageFormat.Mode = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn paramLists(@"#self": FuncBody) ?flatbuffers.Vector(PackageFormat.FuncParamList) {
            return flatbuffers.decodeVectorField(PackageFormat.FuncParamList, 0, @"#self".@"#ref");
        }

        pub fn retType(@"#self": FuncBody) u32 {
            return flatbuffers.decodeScalarField(u32, 1, @"#self".@"#ref", 0);
        }

        pub fn body(@"#self": FuncBody) u32 {
            return flatbuffers.decodeScalarField(u32, 2, @"#self".@"#ref", 0);
        }

        pub fn always(@"#self": FuncBody) bool {
            return flatbuffers.decodeScalarField(bool, 3, @"#self".@"#ref", false);
        }

        pub fn captureKind(@"#self": FuncBody) u8 {
            return flatbuffers.decodeScalarField(u8, 4, @"#self".@"#ref", 0);
        }

        pub fn retTyMode(@"#self": FuncBody) ?PackageFormat.Mode {
            return flatbuffers.decodeTableField(PackageFormat.Mode, 5, @"#self".@"#ref");
        }
    };

    pub const FuncInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[29];
        pub const @"#constructor" = struct {
            funcBody: ?PackageFormat.FuncBody = null,
            overflowPolicy: PackageFormat.OverflowPolicy = @fromBackingInt(0),
            op: PackageFormat.OperatorKind = @fromBackingInt(0),
            adInfo: ?PackageFormat.AutoDiffInfo = null,
            isConst: bool = false,
            isInline: bool = false,
            isFastNative: bool = false,
            isExclave: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn funcBody(@"#self": FuncInfo) ?PackageFormat.FuncBody {
            return flatbuffers.decodeTableField(PackageFormat.FuncBody, 0, @"#self".@"#ref");
        }

        pub fn overflowPolicy(@"#self": FuncInfo) PackageFormat.OverflowPolicy {
            return flatbuffers.decodeEnumField(PackageFormat.OverflowPolicy, 1, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn op(@"#self": FuncInfo) PackageFormat.OperatorKind {
            return flatbuffers.decodeEnumField(PackageFormat.OperatorKind, 2, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn adInfo(@"#self": FuncInfo) ?PackageFormat.AutoDiffInfo {
            return flatbuffers.decodeTableField(PackageFormat.AutoDiffInfo, 3, @"#self".@"#ref");
        }

        pub fn isConst(@"#self": FuncInfo) bool {
            return flatbuffers.decodeScalarField(bool, 4, @"#self".@"#ref", false);
        }

        pub fn isInline(@"#self": FuncInfo) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }

        pub fn isFastNative(@"#self": FuncInfo) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }

        pub fn isExclave(@"#self": FuncInfo) bool {
            return flatbuffers.decodeScalarField(bool, 7, @"#self".@"#ref", false);
        }
    };

    pub const FuncParamList = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[30];
        pub const @"#constructor" = struct {
            params: ?[]const u32 = null,
            desugars: ?[]const u32 = null,
            thisParam: u32 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn params(@"#self": FuncParamList) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 0, @"#self".@"#ref");
        }

        pub fn desugars(@"#self": FuncParamList) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }

        pub fn thisParam(@"#self": FuncParamList) u32 {
            return flatbuffers.decodeScalarField(u32, 2, @"#self".@"#ref", 0);
        }
    };

    pub const FuncTyInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[31];
        pub const @"#constructor" = struct {
            retType: u32 = 0,
            isC: bool = false,
            hasVariableLenArg: bool = false,
            typeArgsMode: ?[]const PackageFormat.Mode = null,
            retTyMode: ?PackageFormat.Mode = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn retType(@"#self": FuncTyInfo) u32 {
            return flatbuffers.decodeScalarField(u32, 0, @"#self".@"#ref", 0);
        }

        pub fn isC(@"#self": FuncTyInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn hasVariableLenArg(@"#self": FuncTyInfo) bool {
            return flatbuffers.decodeScalarField(bool, 2, @"#self".@"#ref", false);
        }

        pub fn typeArgsMode(@"#self": FuncTyInfo) ?flatbuffers.Vector(PackageFormat.Mode) {
            return flatbuffers.decodeVectorField(PackageFormat.Mode, 3, @"#self".@"#ref");
        }

        pub fn retTyMode(@"#self": FuncTyInfo) ?PackageFormat.Mode {
            return flatbuffers.decodeTableField(PackageFormat.Mode, 4, @"#self".@"#ref");
        }
    };

    pub const Generic = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[32];
        pub const @"#constructor" = struct {
            typeParameters: ?[]const u32 = null,
            constraints: ?[]const PackageFormat.Constraint = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn typeParameters(@"#self": Generic) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 0, @"#self".@"#ref");
        }

        pub fn constraints(@"#self": Generic) ?flatbuffers.Vector(PackageFormat.Constraint) {
            return flatbuffers.decodeVectorField(PackageFormat.Constraint, 1, @"#self".@"#ref");
        }
    };

    pub const GenericTyInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[33];
        pub const @"#constructor" = struct {
            declPtr: ?PackageFormat.FullId = null,
            upperBounds: ?[]const u32 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn declPtr(@"#self": GenericTyInfo) ?PackageFormat.FullId {
            return flatbuffers.decodeTableField(PackageFormat.FullId, 0, @"#self".@"#ref");
        }

        pub fn upperBounds(@"#self": GenericTyInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }
    };

    pub const ImportSpec = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[34];
        pub const @"#constructor" = struct {
            begin: ?PackageFormat.Position = null,
            end: ?PackageFormat.Position = null,
            prefixPaths: ?[]const []const u8 = null,
            identifier: ?[]const u8 = null,
            asIdentifier: ?[]const u8 = null,
            reExport: PackageFormat.AccessModifier = @fromBackingInt(0),
            isDecl: bool = false,
            hasDoubleColon: bool = false,
            withImplicitExport: bool = true,
            isImplicitAdd: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn begin(@"#self": ImportSpec) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 0, @"#self".@"#ref");
        }

        pub fn end(@"#self": ImportSpec) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn prefixPaths(@"#self": ImportSpec) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 2, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": ImportSpec) ?flatbuffers.String {
            return flatbuffers.decodeStringField(3, @"#self".@"#ref");
        }

        pub fn asIdentifier(@"#self": ImportSpec) ?flatbuffers.String {
            return flatbuffers.decodeStringField(4, @"#self".@"#ref");
        }

        pub fn reExport(@"#self": ImportSpec) PackageFormat.AccessModifier {
            return flatbuffers.decodeEnumField(PackageFormat.AccessModifier, 5, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn isDecl(@"#self": ImportSpec) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }

        pub fn hasDoubleColon(@"#self": ImportSpec) bool {
            return flatbuffers.decodeScalarField(bool, 7, @"#self".@"#ref", false);
        }

        pub fn withImplicitExport(@"#self": ImportSpec) bool {
            return flatbuffers.decodeScalarField(bool, 8, @"#self".@"#ref", true);
        }

        pub fn isImplicitAdd(@"#self": ImportSpec) bool {
            return flatbuffers.decodeScalarField(bool, 9, @"#self".@"#ref", false);
        }
    };

    pub const Imports = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[35];
        pub const @"#constructor" = struct {
            importSpecs: ?[]const PackageFormat.ImportSpec = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn importSpecs(@"#self": Imports) ?flatbuffers.Vector(PackageFormat.ImportSpec) {
            return flatbuffers.decodeVectorField(PackageFormat.ImportSpec, 0, @"#self".@"#ref");
        }
    };

    pub const IncOrDecInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[36];
        pub const @"#constructor" = struct {
            op: PackageFormat.OperatorKind = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn op(@"#self": IncOrDecInfo) PackageFormat.OperatorKind {
            return flatbuffers.decodeEnumField(PackageFormat.OperatorKind, 0, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const InterfaceInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[37];
        pub const @"#constructor" = struct {
            inheritedTypes: ?[]const u32 = null,
            body: ?[]const u32 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn inheritedTypes(@"#self": InterfaceInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 0, @"#self".@"#ref");
        }

        pub fn body(@"#self": InterfaceInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }
    };

    pub const JumpInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[38];
        pub const @"#constructor" = struct {
            isBreak: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isBreak(@"#self": JumpInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }
    };

    pub const LambdaInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[39];
        pub const @"#constructor" = struct {
            funcBody: PackageFormat.FuncBody,
            supportMock: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn funcBody(@"#self": LambdaInfo) PackageFormat.FuncBody {
            return flatbuffers.decodeTableField(PackageFormat.FuncBody, 0, @"#self".@"#ref") orelse
                @panic("missing PackageFormat.LambdaInfo.funcBody field");
        }

        pub fn supportMock(@"#self": LambdaInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }
    };

    pub const LetPatternDestructorInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[40];
        pub const @"#constructor" = struct {
            patterns: ?[]const PackageFormat.Pattern = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn patterns(@"#self": LetPatternDestructorInfo) ?flatbuffers.Vector(PackageFormat.Pattern) {
            return flatbuffers.decodeVectorField(PackageFormat.Pattern, 0, @"#self".@"#ref");
        }
    };

    pub const LitConstInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[41];
        pub const @"#constructor" = struct {
            strValue: ?[]const u8 = null,
            constKind: PackageFormat.LitConstKind = @fromBackingInt(0),
            strKind: PackageFormat.StringKind = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn strValue(@"#self": LitConstInfo) ?flatbuffers.String {
            return flatbuffers.decodeStringField(0, @"#self".@"#ref");
        }

        pub fn constKind(@"#self": LitConstInfo) PackageFormat.LitConstKind {
            return flatbuffers.decodeEnumField(PackageFormat.LitConstKind, 1, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn strKind(@"#self": LitConstInfo) PackageFormat.StringKind {
            return flatbuffers.decodeEnumField(PackageFormat.StringKind, 2, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const MatchCaseInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[42];
        pub const @"#constructor" = struct {
            patterns: ?[]const PackageFormat.Pattern = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn patterns(@"#self": MatchCaseInfo) ?flatbuffers.Vector(PackageFormat.Pattern) {
            return flatbuffers.decodeVectorField(PackageFormat.Pattern, 0, @"#self".@"#ref");
        }
    };

    pub const MatchInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[43];
        pub const @"#constructor" = struct {
            matchMode: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn matchMode(@"#self": MatchInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }
    };

    pub const MemberValue = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[44];
        pub const @"#constructor" = struct {
            field: ?[]const u8 = null,
            type: u32 = 0,
            value_type: PackageFormat.ConstValue = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn field(@"#self": MemberValue) ?flatbuffers.String {
            return flatbuffers.decodeStringField(0, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": MemberValue) u32 {
            return flatbuffers.decodeScalarField(u32, 1, @"#self".@"#ref", 0);
        }

        pub fn value_type(@"#self": MemberValue) PackageFormat.ConstValue {
            return flatbuffers.decodeUnionField(PackageFormat.ConstValue, 2, 3, @"#self".@"#ref");
        }
    };

    pub const Mode = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[45];
        pub const @"#constructor" = struct {
            local: PackageFormat.LocalMode = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn local(@"#self": Mode) PackageFormat.LocalMode {
            return flatbuffers.decodeEnumField(PackageFormat.LocalMode, 0, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const Package = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[46];
        pub const @"#constructor" = struct {
            version: ?[]const u8 = null,
            cjoVersion: ?PackageFormat.CjoVersion = null,
            fullPkgName: ?[]const u8 = null,
            pkgDepInfo: ?[]const u8 = null,
            imports: ?[]const []const u8 = null,
            allFiles: ?[]const []const u8 = null,
            allFileImports: ?[]const PackageFormat.Imports = null,
            allTypes: ?[]const PackageFormat.SemaTy = null,
            allDecls: ?[]const PackageFormat.Decl = null,
            allExprs: ?[]const PackageFormat.Expr = null,
            allValues: ?[]const PackageFormat.CompositeValue = null,
            kind: PackageFormat.PackageKind = @fromBackingInt(0),
            access: PackageFormat.AccessLevel = @fromBackingInt(0),
            moduleName: ?[]const u8 = null,
            allFileInfo: ?[]const PackageFormat.FileInfo = null,
            allDependentStdPkgs: ?[]const []const u8 = null,
            options: ?PackageFormat.CompilationOptions = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn version(@"#self": Package) ?flatbuffers.String {
            return flatbuffers.decodeStringField(0, @"#self".@"#ref");
        }

        pub fn cjoVersion(@"#self": Package) ?PackageFormat.CjoVersion {
            return flatbuffers.decodeStructField(PackageFormat.CjoVersion, 1, @"#self".@"#ref");
        }

        pub fn fullPkgName(@"#self": Package) ?flatbuffers.String {
            return flatbuffers.decodeStringField(2, @"#self".@"#ref");
        }

        pub fn pkgDepInfo(@"#self": Package) ?flatbuffers.String {
            return flatbuffers.decodeStringField(3, @"#self".@"#ref");
        }

        pub fn imports(@"#self": Package) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 4, @"#self".@"#ref");
        }

        pub fn allFiles(@"#self": Package) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 5, @"#self".@"#ref");
        }

        pub fn allFileImports(@"#self": Package) ?flatbuffers.Vector(PackageFormat.Imports) {
            return flatbuffers.decodeVectorField(PackageFormat.Imports, 6, @"#self".@"#ref");
        }

        pub fn allTypes(@"#self": Package) ?flatbuffers.Vector(PackageFormat.SemaTy) {
            return flatbuffers.decodeVectorField(PackageFormat.SemaTy, 7, @"#self".@"#ref");
        }

        pub fn allDecls(@"#self": Package) ?flatbuffers.Vector(PackageFormat.Decl) {
            return flatbuffers.decodeVectorField(PackageFormat.Decl, 8, @"#self".@"#ref");
        }

        pub fn allExprs(@"#self": Package) ?flatbuffers.Vector(PackageFormat.Expr) {
            return flatbuffers.decodeVectorField(PackageFormat.Expr, 9, @"#self".@"#ref");
        }

        pub fn allValues(@"#self": Package) ?flatbuffers.Vector(PackageFormat.CompositeValue) {
            return flatbuffers.decodeVectorField(PackageFormat.CompositeValue, 10, @"#self".@"#ref");
        }

        pub fn kind(@"#self": Package) PackageFormat.PackageKind {
            return flatbuffers.decodeEnumField(PackageFormat.PackageKind, 11, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn access(@"#self": Package) PackageFormat.AccessLevel {
            return flatbuffers.decodeEnumField(PackageFormat.AccessLevel, 12, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn moduleName(@"#self": Package) ?flatbuffers.String {
            return flatbuffers.decodeStringField(13, @"#self".@"#ref");
        }

        pub fn allFileInfo(@"#self": Package) ?flatbuffers.Vector(PackageFormat.FileInfo) {
            return flatbuffers.decodeVectorField(PackageFormat.FileInfo, 14, @"#self".@"#ref");
        }

        pub fn allDependentStdPkgs(@"#self": Package) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 15, @"#self".@"#ref");
        }

        pub fn options(@"#self": Package) ?PackageFormat.CompilationOptions {
            return flatbuffers.decodeTableField(PackageFormat.CompilationOptions, 16, @"#self".@"#ref");
        }
    };

    pub const ParamInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[47];
        pub const @"#constructor" = struct {
            isNamedParam: bool = false,
            isMemberParam: bool = false,
            defaultVal: u32 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isNamedParam(@"#self": ParamInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn isMemberParam(@"#self": ParamInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn defaultVal(@"#self": ParamInfo) u32 {
            return flatbuffers.decodeScalarField(u32, 2, @"#self".@"#ref", 0);
        }
    };

    pub const Pattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[48];
        pub const @"#constructor" = struct {
            kind: PackageFormat.PatternKind = @fromBackingInt(0),
            begin: ?PackageFormat.Position = null,
            end: ?PackageFormat.Position = null,
            patterns: ?[]const PackageFormat.Pattern = null,
            types: ?[]const u32 = null,
            exprs: ?[]const u32 = null,
            values_type: ?[]const u32 = null,
            matchBeforeRuntime: bool = false,
            needRuntimeTypeCheck: bool = false,
            tyModes: ?[]const PackageFormat.Mode = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn kind(@"#self": Pattern) PackageFormat.PatternKind {
            return flatbuffers.decodeEnumField(PackageFormat.PatternKind, 0, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn begin(@"#self": Pattern) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn end(@"#self": Pattern) ?PackageFormat.Position {
            return flatbuffers.decodeStructField(PackageFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn patterns(@"#self": Pattern) ?flatbuffers.Vector(PackageFormat.Pattern) {
            return flatbuffers.decodeVectorField(PackageFormat.Pattern, 3, @"#self".@"#ref");
        }

        pub fn types(@"#self": Pattern) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 4, @"#self".@"#ref");
        }

        pub fn exprs(@"#self": Pattern) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 5, @"#self".@"#ref");
        }

        pub fn values_type(@"#self": Pattern) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 7, @"#self".@"#ref");
        }

        pub fn matchBeforeRuntime(@"#self": Pattern) bool {
            return flatbuffers.decodeScalarField(bool, 8, @"#self".@"#ref", false);
        }

        pub fn needRuntimeTypeCheck(@"#self": Pattern) bool {
            return flatbuffers.decodeScalarField(bool, 9, @"#self".@"#ref", false);
        }

        pub fn tyModes(@"#self": Pattern) ?flatbuffers.Vector(PackageFormat.Mode) {
            return flatbuffers.decodeVectorField(PackageFormat.Mode, 10, @"#self".@"#ref");
        }
    };

    pub const PropInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[49];
        pub const @"#constructor" = struct {
            isConst: bool = false,
            isMutable: bool = false,
            setters: ?[]const u32 = null,
            getters: ?[]const u32 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isConst(@"#self": PropInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn isMutable(@"#self": PropInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn setters(@"#self": PropInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 2, @"#self".@"#ref");
        }

        pub fn getters(@"#self": PropInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 3, @"#self".@"#ref");
        }
    };

    pub const ReferenceInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[50];
        pub const @"#constructor" = struct {
            reference: ?[]const u8 = null,
            target: ?PackageFormat.FullId = null,
            instTys: ?[]const u32 = null,
            matchedParentTy: u32 = 0,
            matchedParentTyMode: ?PackageFormat.Mode = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn reference(@"#self": ReferenceInfo) ?flatbuffers.String {
            return flatbuffers.decodeStringField(0, @"#self".@"#ref");
        }

        pub fn target(@"#self": ReferenceInfo) ?PackageFormat.FullId {
            return flatbuffers.decodeTableField(PackageFormat.FullId, 1, @"#self".@"#ref");
        }

        pub fn instTys(@"#self": ReferenceInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 2, @"#self".@"#ref");
        }

        pub fn matchedParentTy(@"#self": ReferenceInfo) u32 {
            return flatbuffers.decodeScalarField(u32, 3, @"#self".@"#ref", 0);
        }

        pub fn matchedParentTyMode(@"#self": ReferenceInfo) ?PackageFormat.Mode {
            return flatbuffers.decodeTableField(PackageFormat.Mode, 4, @"#self".@"#ref");
        }
    };

    pub const SemaTy = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[51];
        pub const @"#constructor" = struct {
            kind: PackageFormat.TypeKind = @fromBackingInt(1),
            typeArgs: ?[]const u32 = null,
            info_type: PackageFormat.SemaTyInfo = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn kind(@"#self": SemaTy) PackageFormat.TypeKind {
            return flatbuffers.decodeEnumField(PackageFormat.TypeKind, 0, @"#self".@"#ref", @fromBackingInt(1));
        }

        pub fn typeArgs(@"#self": SemaTy) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }

        pub fn info_type(@"#self": SemaTy) PackageFormat.SemaTyInfo {
            return flatbuffers.decodeUnionField(PackageFormat.SemaTyInfo, 2, 3, @"#self".@"#ref");
        }
    };

    pub const SpawnInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[52];
        pub const @"#constructor" = struct {
            future: ?PackageFormat.FullId = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn future(@"#self": SpawnInfo) ?PackageFormat.FullId {
            return flatbuffers.decodeTableField(PackageFormat.FullId, 0, @"#self".@"#ref");
        }
    };

    pub const StructInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[53];
        pub const @"#constructor" = struct {
            inheritedTypes: ?[]const u32 = null,
            body: ?[]const u32 = null,
            adInfo: ?PackageFormat.AutoDiffInfo = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn inheritedTypes(@"#self": StructInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 0, @"#self".@"#ref");
        }

        pub fn body(@"#self": StructInfo) ?flatbuffers.Vector(u32) {
            return flatbuffers.decodeVectorField(u32, 1, @"#self".@"#ref");
        }

        pub fn adInfo(@"#self": StructInfo) ?PackageFormat.AutoDiffInfo {
            return flatbuffers.decodeTableField(PackageFormat.AutoDiffInfo, 2, @"#self".@"#ref");
        }
    };

    pub const SubscriptInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[54];
        pub const @"#constructor" = struct {
            isTupleAccess: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isTupleAccess(@"#self": SubscriptInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }
    };

    pub const TryInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[55];
        pub const @"#constructor" = struct {
            resources: ?[]const PackageFormat.FullId = null,
            patterns: ?[]const PackageFormat.Pattern = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn resources(@"#self": TryInfo) ?flatbuffers.Vector(PackageFormat.FullId) {
            return flatbuffers.decodeVectorField(PackageFormat.FullId, 0, @"#self".@"#ref");
        }

        pub fn patterns(@"#self": TryInfo) ?flatbuffers.Vector(PackageFormat.Pattern) {
            return flatbuffers.decodeVectorField(PackageFormat.Pattern, 1, @"#self".@"#ref");
        }
    };

    pub const UnaryInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[56];
        pub const @"#constructor" = struct {
            op: PackageFormat.OperatorKind = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn op(@"#self": UnaryInfo) PackageFormat.OperatorKind {
            return flatbuffers.decodeEnumField(PackageFormat.OperatorKind, 0, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const VarInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[57];
        pub const @"#constructor" = struct {
            isVar: bool = false,
            isConst: bool = false,
            isMemberParam: bool = false,
            initializer: u32 = 0,
            value_type: PackageFormat.ConstValue = .NONE,
            demode: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isVar(@"#self": VarInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn isConst(@"#self": VarInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn isMemberParam(@"#self": VarInfo) bool {
            return flatbuffers.decodeScalarField(bool, 2, @"#self".@"#ref", false);
        }

        pub fn initializer(@"#self": VarInfo) u32 {
            return flatbuffers.decodeScalarField(u32, 3, @"#self".@"#ref", 0);
        }

        pub fn value_type(@"#self": VarInfo) PackageFormat.ConstValue {
            return flatbuffers.decodeUnionField(PackageFormat.ConstValue, 4, 5, @"#self".@"#ref");
        }

        pub fn demode(@"#self": VarInfo) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }
    };

    pub const VarWithPatternInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[58];
        pub const @"#constructor" = struct {
            isVar: bool = false,
            isConst: bool = false,
            irrefutablePattern: ?PackageFormat.Pattern = null,
            initializer: u32 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn isVar(@"#self": VarWithPatternInfo) bool {
            return flatbuffers.decodeScalarField(bool, 0, @"#self".@"#ref", false);
        }

        pub fn isConst(@"#self": VarWithPatternInfo) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn irrefutablePattern(@"#self": VarWithPatternInfo) ?PackageFormat.Pattern {
            return flatbuffers.decodeTableField(PackageFormat.Pattern, 2, @"#self".@"#ref");
        }

        pub fn initializer(@"#self": VarWithPatternInfo) u32 {
            return flatbuffers.decodeScalarField(u32, 3, @"#self".@"#ref", 0);
        }
    };
};

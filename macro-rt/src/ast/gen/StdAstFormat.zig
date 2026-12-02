const std = @import("std");

const flatbuffers = @import("flatbuffers");

const @"#schema": flatbuffers.types.Schema = @import("StdAstFormat.zon");

pub const ASTFormat = struct {
    pub const ASTMode = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[0];

        AST_MODE_NONE = 0,
        AST_MODE_NOT = 1,
        AST_MODE_HALF = 2,
        AST_MODE_FULL = 3,
    };

    pub const AccessibleKind = enum(u8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[1];

        ACCESSIBLE_PUBLIC = 0,
        ACCESSIBLE_PROTECTED = 1,
        ACCESSIBLE_INTERNAL = 2,
    };

    pub const ImportKind = enum(i8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[2];

        IMPORT_SINGLE = 0,
        IMPORT_ALIAS = 1,
        IMPORT_ALL = 2,
        IMPORT_MULTI = 3,
    };

    pub const ReExportKind = enum(i8) {
        pub const @"#kind" = flatbuffers.Kind.Enum;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".enums[3];

        REEXPORT_PRIVATE = 0,
        REEXPORT_INTERNAL = 1,
        REEXPORT_PROTECTED = 2,
        REEXPORT_PUBLIC = 3,
    };

    pub const Position = struct {
        pub const @"#kind" = flatbuffers.Kind.Struct;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".structs[0];
        file_id: u32,
        line: i32,
        column: i32,
    };

    pub const AnyDecl = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[0];

        NONE: void = 0,
        FUNC_DECL: ASTFormat.FuncDecl = 1,
        MAIN_DECL: ASTFormat.MainDecl = 2,
        VAR_DECL: ASTFormat.VarDecl = 3,
        VAR_WITH_PATTERN_DECL: ASTFormat.VarWithPatternDecl = 4,
        STRUCT_DECL: ASTFormat.StructDecl = 5,
        CLASS_DECL: ASTFormat.ClassDecl = 6,
        INTERFACE_DECL: ASTFormat.InterfaceDecl = 7,
        GENERIC_PARAM_DECL: ASTFormat.GenericParamDecl = 8,
        PRIMARY_CTOR_DECL: ASTFormat.PrimaryCtorDecl = 9,
        PROP_DECL: ASTFormat.PropDecl = 10,
        ENUM_DECL: ASTFormat.EnumDecl = 11,
        TYPE_ALIAS_DECL: ASTFormat.TypeAliasDecl = 12,
        EXTEND_DECL: ASTFormat.ExtendDecl = 13,
        MACRO_DECL: ASTFormat.MacroDecl = 14,
        MACRO_EXPAND_DECL: ASTFormat.MacroExpandDecl = 15,
        FUNC_PARAM: ASTFormat.FuncParam = 16,
        MACRO_EXPAND_PARAM: ASTFormat.MacroExpandParam = 17,
        THIS_PARAM: ASTFormat.ThisParam = 18,
    };

    pub const AnyExpr = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[1];

        NONE: void = 0,
        BINARY_EXPR: ASTFormat.BinaryExpr = 1,
        UNARY_EXPR: ASTFormat.UnaryExpr = 2,
        PAREN_EXPR: ASTFormat.ParenExpr = 3,
        LIT_CONST_EXPR: ASTFormat.LitConstExpr = 4,
        CALL_EXPR: ASTFormat.CallExpr = 5,
        REF_EXPR: ASTFormat.RefExpr = 6,
        RETURN_EXPR: ASTFormat.ReturnExpr = 7,
        ASSIGN_EXPR: ASTFormat.AssignExpr = 8,
        MEMBER_ACCESS: ASTFormat.MemberAccess = 9,
        IF_EXPR: ASTFormat.IfExpr = 10,
        BLOCK: ASTFormat.Block = 11,
        LAMBDA_EXPR: ASTFormat.LambdaExpr = 12,
        ARRAY_LIT: ASTFormat.ArrayLit = 13,
        TUPLE_LIT: ASTFormat.TupleLit = 14,
        SUBSCRIPT_EXPR: ASTFormat.SubscriptExpr = 15,
        RANGE_EXPR: ASTFormat.RangeExpr = 16,
        FOR_IN_EXPR: ASTFormat.ForInExpr = 17,
        IS_EXPR: ASTFormat.IsExpr = 18,
        AS_EXPR: ASTFormat.AsExpr = 19,
        TRAILING_CLOSURE_EXPR: ASTFormat.TrailingClosureExpr = 20,
        TYPE_CONV_EXPR: ASTFormat.TypeConvExpr = 21,
        THROW_EXPR: ASTFormat.ThrowExpr = 22,
        TRY_EXPR: ASTFormat.TryExpr = 23,
        PRIMITIVE_TYPE_EXPR: ASTFormat.PrimitiveTypeExpr = 24,
        WHILE_EXPR: ASTFormat.WhileExpr = 25,
        DO_WHILE_EXPR: ASTFormat.DoWhileExpr = 26,
        JUMP_EXPR: ASTFormat.JumpExpr = 27,
        INC_OR_DEC_EXPR: ASTFormat.IncOrDecExpr = 28,
        SPAWN_EXPR: ASTFormat.SpawnExpr = 29,
        SYNCHRONIZED_EXPR: ASTFormat.SynchronizedExpr = 30,
        LET_PATTERN_DESTRUCTOR: ASTFormat.LetPatternDestructor = 31,
        TOKEN_PART: ASTFormat.TokenPart = 32,
        QUOTE_EXPR: ASTFormat.QuoteExpr = 33,
        MATCH_EXPR: ASTFormat.MatchExpr = 34,
        OPTIONAL_EXPR: ASTFormat.OptionalExpr = 35,
        OPTIONAL_CHAIN_EXPR: ASTFormat.OptionalChainExpr = 36,
        MACRO_EXPAND_EXPR: ASTFormat.MacroExpandExpr = 37,
        WILDCARD_EXPR: ASTFormat.WildcardExpr = 38,
        ARRAY_EXPR: ASTFormat.ArrayExpr = 39,
        PERFORM_EXPR: ASTFormat.PerformExpr = 40,
        RESUME_EXPR: ASTFormat.ResumeExpr = 41,
        EXCLAVE_EXPR: ASTFormat.ExclaveExpr = 42,
    };

    pub const AnyNode = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[2];

        NONE: void = 0,
        EXPR: ASTFormat.Expr = 1,
        DECL: ASTFormat.Decl = 2,
        TYPE: ASTFormat.Type = 3,
        PATTERN: ASTFormat.Pattern = 4,
        FILE: ASTFormat.File = 5,
        PACKAGE_SPEC: ASTFormat.PackageSpec = 6,
        IMPORT_SPEC: ASTFormat.ImportSpec = 7,
        ANNOTATION: ASTFormat.Annotation = 8,
        FEATURES_DIRECTIVE: ASTFormat.FeaturesDirective = 9,
    };

    pub const AnyPattern = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[3];

        NONE: void = 0,
        CONST_PATTERN: ASTFormat.ConstPattern = 1,
        WILDCARD_PATTERN: ASTFormat.WildcardPattern = 2,
        VAR_PATTERN: ASTFormat.VarPattern = 3,
        EXCEPT_TYPE_PATTERN: ASTFormat.ExceptTypePattern = 4,
        TYPE_PATTERN: ASTFormat.TypePattern = 5,
        ENUM_PATTERN: ASTFormat.EnumPattern = 6,
        VAR_OR_ENUM_PATTERN: ASTFormat.VarOrEnumPattern = 7,
        TUPLE_PATTERN: ASTFormat.TuplePattern = 8,
        COMMAND_TYPE_PATTERN: ASTFormat.CommandTypePattern = 9,
    };

    pub const AnyType = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[4];

        NONE: void = 0,
        REF_TYPE: ASTFormat.RefType = 1,
        PRIMITIVE_TYPE: ASTFormat.PrimitiveType = 2,
        FUNC_TYPE: ASTFormat.FuncType = 3,
        THIS_TYPE: ASTFormat.ThisType = 4,
        PAREN_TYPE: ASTFormat.ParenType = 5,
        QUALIFIED_TYPE: ASTFormat.QualifiedType = 6,
        OPTION_TYPE: ASTFormat.OptionType = 7,
        TUPLE_TYPE: ASTFormat.TupleType = 8,
        VARRAY_TYPE: ASTFormat.VArrayType = 9,
        CONSTANT_TYPE: ASTFormat.ConstantType = 10,
    };

    pub const MacroParam = union(enum(u8)) {
        pub const @"#kind" = flatbuffers.Kind.Union;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".unions[5];

        NONE: void = 0,
        MACRO_EXPAND_PARAM: ASTFormat.MacroExpandParam = 1,
    };

    pub const Annotation = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[0];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            kind: u16 = 0,
            identPos: ?ASTFormat.Position = null,
            identifier: ?[]const u8 = null,
            args: ?[]const ASTFormat.FuncArg = null,
            overflow_strategy: ?[]const u8 = null,
            attrs: ?[]const []const u8 = null,
            condExpr: ?ASTFormat.Expr = null,
            left_square_pos: ?ASTFormat.Position = null,
            right_square_pos: ?ASTFormat.Position = null,
            is_compile_time_visible: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Annotation) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn kind(@"#self": Annotation) u16 {
            return flatbuffers.decodeScalarField(u16, 1, @"#self".@"#ref", 0);
        }

        pub fn identPos(@"#self": Annotation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": Annotation) ?flatbuffers.String {
            return flatbuffers.decodeStringField(3, @"#self".@"#ref");
        }

        pub fn args(@"#self": Annotation) ?flatbuffers.Vector(ASTFormat.FuncArg) {
            return flatbuffers.decodeVectorField(ASTFormat.FuncArg, 4, @"#self".@"#ref");
        }

        pub fn overflow_strategy(@"#self": Annotation) ?flatbuffers.String {
            return flatbuffers.decodeStringField(5, @"#self".@"#ref");
        }

        pub fn attrs(@"#self": Annotation) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 6, @"#self".@"#ref");
        }

        pub fn condExpr(@"#self": Annotation) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 7, @"#self".@"#ref");
        }

        pub fn left_square_pos(@"#self": Annotation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 8, @"#self".@"#ref");
        }

        pub fn right_square_pos(@"#self": Annotation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 9, @"#self".@"#ref");
        }

        pub fn is_compile_time_visible(@"#self": Annotation) bool {
            return flatbuffers.decodeScalarField(bool, 10, @"#self".@"#ref", false);
        }
    };

    pub const ArrayExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[1];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            type: ?ASTFormat.Type = null,
            leftParenPos: ?ASTFormat.Position = null,
            args: ?[]const ASTFormat.FuncArg = null,
            rightParenPos: ?ASTFormat.Position = null,
            isValueArray: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ArrayExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": ArrayExpr) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn leftParenPos(@"#self": ArrayExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn args(@"#self": ArrayExpr) ?flatbuffers.Vector(ASTFormat.FuncArg) {
            return flatbuffers.decodeVectorField(ASTFormat.FuncArg, 3, @"#self".@"#ref");
        }

        pub fn rightParenPos(@"#self": ArrayExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn isValueArray(@"#self": ArrayExpr) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }
    };

    pub const ArrayLit = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[2];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_curl_pos: ?ASTFormat.Position = null,
            children: ?[]const ASTFormat.Expr = null,
            comma_pos_vec: ?[]const ASTFormat.Position = null,
            right_curl_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ArrayLit) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": ArrayLit) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn children(@"#self": ArrayLit) ?flatbuffers.Vector(ASTFormat.Expr) {
            return flatbuffers.decodeVectorField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn comma_pos_vec(@"#self": ArrayLit) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": ArrayLit) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const AsExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[3];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            expr: ?ASTFormat.Expr = null,
            as_type: ?ASTFormat.Type = null,
            as_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": AsExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn expr(@"#self": AsExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn as_type(@"#self": AsExpr) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 2, @"#self".@"#ref");
        }

        pub fn as_pos(@"#self": AsExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const AssignExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[4];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_value: ?ASTFormat.Expr = null,
            assign_op: u16 = 0,
            assign_pos: ?ASTFormat.Position = null,
            right_expr: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": AssignExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_value(@"#self": AssignExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn assign_op(@"#self": AssignExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 2, @"#self".@"#ref", 0);
        }

        pub fn assign_pos(@"#self": AssignExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn right_expr(@"#self": AssignExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 4, @"#self".@"#ref");
        }
    };

    pub const BinaryExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[5];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_expr: ?ASTFormat.Expr = null,
            right_expr: ?ASTFormat.Expr = null,
            operator_kind: u16 = 0,
            operator_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": BinaryExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_expr(@"#self": BinaryExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn right_expr(@"#self": BinaryExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn operator_kind(@"#self": BinaryExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 3, @"#self".@"#ref", 0);
        }

        pub fn operator_pos(@"#self": BinaryExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const Block = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[6];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_curl_pos: ?ASTFormat.Position = null,
            body: ?[]const ASTFormat.Node = null,
            right_curl_pos: ?ASTFormat.Position = null,
            is_unsafe: bool = false,
            unsafe_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Block) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": Block) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn body(@"#self": Block) ?flatbuffers.Vector(ASTFormat.Node) {
            return flatbuffers.decodeVectorField(ASTFormat.Node, 2, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": Block) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn is_unsafe(@"#self": Block) bool {
            return flatbuffers.decodeScalarField(bool, 4, @"#self".@"#ref", false);
        }

        pub fn unsafe_pos(@"#self": Block) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }
    };

    pub const CallExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[7];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            base_func: ?ASTFormat.Expr = null,
            left_paren_pos: ?ASTFormat.Position = null,
            args: ?[]const ASTFormat.FuncArg = null,
            right_paren_pos: ?ASTFormat.Position = null,
            modal: ?ASTFormat.ModalInfo = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": CallExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn base_func(@"#self": CallExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": CallExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn args(@"#self": CallExpr) ?flatbuffers.Vector(ASTFormat.FuncArg) {
            return flatbuffers.decodeVectorField(ASTFormat.FuncArg, 3, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": CallExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn modal(@"#self": CallExpr) ?ASTFormat.ModalInfo {
            return flatbuffers.decodeTableField(ASTFormat.ModalInfo, 5, @"#self".@"#ref");
        }
    };

    pub const ClassBody = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[8];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_curl_pos: ?ASTFormat.Position = null,
            decls: ?[]const ASTFormat.Decl = null,
            right_curl_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ClassBody) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": ClassBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn decls(@"#self": ClassBody) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 2, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": ClassBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const ClassDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[9];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            upper_bound_pos: ?ASTFormat.Position = null,
            super_types: ?[]const ASTFormat.Type = null,
            body: ?ASTFormat.ClassBody = null,
            sub_decls: ?[]const ASTFormat.Decl = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ClassDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn upper_bound_pos(@"#self": ClassDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn super_types(@"#self": ClassDecl) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 2, @"#self".@"#ref");
        }

        pub fn body(@"#self": ClassDecl) ?ASTFormat.ClassBody {
            return flatbuffers.decodeTableField(ASTFormat.ClassBody, 3, @"#self".@"#ref");
        }

        pub fn sub_decls(@"#self": ClassDecl) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 4, @"#self".@"#ref");
        }
    };

    pub const CommandTypePattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[10];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            pattern: ?ASTFormat.Pattern = null,
            pattern_pos: ?ASTFormat.Position = null,
            colon_pos: ?ASTFormat.Position = null,
            types: ?[]const ASTFormat.Type = null,
            bit_or_pos_vec: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": CommandTypePattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn pattern(@"#self": CommandTypePattern) ?ASTFormat.Pattern {
            return flatbuffers.decodeTableField(ASTFormat.Pattern, 1, @"#self".@"#ref");
        }

        pub fn pattern_pos(@"#self": CommandTypePattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": CommandTypePattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn types(@"#self": CommandTypePattern) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 4, @"#self".@"#ref");
        }

        pub fn bit_or_pos_vec(@"#self": CommandTypePattern) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 5, @"#self".@"#ref");
        }
    };

    pub const ConstPattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[11];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            literal: ?ASTFormat.Expr = null,
            operator_call_expr: ?ASTFormat.CallExpr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ConstPattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn literal(@"#self": ConstPattern) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn operator_call_expr(@"#self": ConstPattern) ?ASTFormat.CallExpr {
            return flatbuffers.decodeTableField(ASTFormat.CallExpr, 2, @"#self".@"#ref");
        }
    };

    pub const ConstantType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[12];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            constantExpr: ?ASTFormat.Expr = null,
            dollarPos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ConstantType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn constantExpr(@"#self": ConstantType) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn dollarPos(@"#self": ConstantType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }
    };

    pub const Decl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[13];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            decl_type: ASTFormat.AnyDecl = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Decl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn decl_type(@"#self": Decl) ASTFormat.AnyDecl {
            return flatbuffers.decodeUnionField(ASTFormat.AnyDecl, 1, 2, @"#self".@"#ref");
        }
    };

    pub const DeclBase = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[14];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            identifier: ?[]const u8 = null,
            identifier_pos: ?ASTFormat.Position = null,
            keyword_pos: ?ASTFormat.Position = null,
            annotations: ?[]const ASTFormat.Annotation = null,
            modifiers: ?[]const ASTFormat.Modifier = null,
            generic: ?ASTFormat.Generic = null,
            isConst: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": DeclBase) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": DeclBase) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn identifier_pos(@"#self": DeclBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn keyword_pos(@"#self": DeclBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn annotations(@"#self": DeclBase) ?flatbuffers.Vector(ASTFormat.Annotation) {
            return flatbuffers.decodeVectorField(ASTFormat.Annotation, 4, @"#self".@"#ref");
        }

        pub fn modifiers(@"#self": DeclBase) ?flatbuffers.Vector(ASTFormat.Modifier) {
            return flatbuffers.decodeVectorField(ASTFormat.Modifier, 5, @"#self".@"#ref");
        }

        pub fn generic(@"#self": DeclBase) ?ASTFormat.Generic {
            return flatbuffers.decodeTableField(ASTFormat.Generic, 6, @"#self".@"#ref");
        }

        pub fn isConst(@"#self": DeclBase) bool {
            return flatbuffers.decodeScalarField(bool, 7, @"#self".@"#ref", false);
        }
    };

    pub const DoWhileExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[15];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            do_pos: ?ASTFormat.Position = null,
            body: ?ASTFormat.Block = null,
            while_pos: ?ASTFormat.Position = null,
            left_paren_pos: ?ASTFormat.Position = null,
            cond_expr: ?ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": DoWhileExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn do_pos(@"#self": DoWhileExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn body(@"#self": DoWhileExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 2, @"#self".@"#ref");
        }

        pub fn while_pos(@"#self": DoWhileExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": DoWhileExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn cond_expr(@"#self": DoWhileExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 5, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": DoWhileExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }
    };

    pub const EnumDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[16];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            has_arguments: bool = false,
            left_curl_pos: ?ASTFormat.Position = null,
            constructors: ?[]const ASTFormat.Decl = null,
            bit_or_pos_vec: ?[]const ASTFormat.Position = null,
            members: ?[]const ASTFormat.Decl = null,
            right_curl_pos: ?ASTFormat.Position = null,
            upper_bound_pos: ?ASTFormat.Position = null,
            super_interface_types: ?[]const ASTFormat.Type = null,
            hasEllipsis: bool = false,
            ellipsis_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": EnumDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn has_arguments(@"#self": EnumDecl) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn left_curl_pos(@"#self": EnumDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn constructors(@"#self": EnumDecl) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 3, @"#self".@"#ref");
        }

        pub fn bit_or_pos_vec(@"#self": EnumDecl) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn members(@"#self": EnumDecl) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 5, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": EnumDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }

        pub fn upper_bound_pos(@"#self": EnumDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }

        pub fn super_interface_types(@"#self": EnumDecl) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 8, @"#self".@"#ref");
        }

        pub fn hasEllipsis(@"#self": EnumDecl) bool {
            return flatbuffers.decodeScalarField(bool, 9, @"#self".@"#ref", false);
        }

        pub fn ellipsis_pos(@"#self": EnumDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 10, @"#self".@"#ref");
        }
    };

    pub const EnumPattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[17];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            ref: ?ASTFormat.Expr = null,
            left_paren_pos: ?ASTFormat.Position = null,
            patterns: ?[]const ASTFormat.Pattern = null,
            right_paren_pos: ?ASTFormat.Position = null,
            comma_pos_vec: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": EnumPattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn ref(@"#self": EnumPattern) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": EnumPattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn patterns(@"#self": EnumPattern) ?flatbuffers.Vector(ASTFormat.Pattern) {
            return flatbuffers.decodeVectorField(ASTFormat.Pattern, 3, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": EnumPattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn comma_pos_vec(@"#self": EnumPattern) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 5, @"#self".@"#ref");
        }
    };

    pub const ExceptTypePattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[18];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            pattern: ?ASTFormat.Pattern = null,
            pattern_pos: ?ASTFormat.Position = null,
            colon_pos: ?ASTFormat.Position = null,
            types: ?[]const ASTFormat.Type = null,
            bit_or_pos_vec: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ExceptTypePattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn pattern(@"#self": ExceptTypePattern) ?ASTFormat.Pattern {
            return flatbuffers.decodeTableField(ASTFormat.Pattern, 1, @"#self".@"#ref");
        }

        pub fn pattern_pos(@"#self": ExceptTypePattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": ExceptTypePattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn types(@"#self": ExceptTypePattern) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 4, @"#self".@"#ref");
        }

        pub fn bit_or_pos_vec(@"#self": ExceptTypePattern) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 5, @"#self".@"#ref");
        }
    };

    pub const ExclaveExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[19];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            exclave_pos: ?ASTFormat.Position = null,
            body: ?ASTFormat.Block = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ExclaveExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn exclave_pos(@"#self": ExclaveExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn body(@"#self": ExclaveExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 2, @"#self".@"#ref");
        }
    };

    pub const Expr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[20];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            expr_type: ASTFormat.AnyExpr = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Expr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn expr_type(@"#self": Expr) ASTFormat.AnyExpr {
            return flatbuffers.decodeUnionField(ASTFormat.AnyExpr, 1, 2, @"#self".@"#ref");
        }
    };

    pub const ExtendDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[21];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            extended_type: ?ASTFormat.Type = null,
            upper_bound_pos: ?ASTFormat.Position = null,
            interfaces: ?[]const ASTFormat.Type = null,
            where_pos: ?ASTFormat.Position = null,
            left_curl_pos: ?ASTFormat.Position = null,
            members: ?[]const ASTFormat.Decl = null,
            right_curl_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ExtendDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn extended_type(@"#self": ExtendDecl) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn upper_bound_pos(@"#self": ExtendDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn interfaces(@"#self": ExtendDecl) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 3, @"#self".@"#ref");
        }

        pub fn where_pos(@"#self": ExtendDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": ExtendDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn members(@"#self": ExtendDecl) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 6, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": ExtendDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }
    };

    pub const FeatureId = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[22];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            identifiers: ?[]const []const u8 = null,
            identPoses: ?[]const ASTFormat.Position = null,
            dotPoses: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FeatureId) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn identifiers(@"#self": FeatureId) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 1, @"#self".@"#ref");
        }

        pub fn identPoses(@"#self": FeatureId) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn dotPoses(@"#self": FeatureId) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const FeaturesDirective = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[23];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            annotations: ?[]const ASTFormat.Annotation = null,
            featuresSet: ?ASTFormat.FeaturesSet = null,
            featuresPos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FeaturesDirective) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn annotations(@"#self": FeaturesDirective) ?flatbuffers.Vector(ASTFormat.Annotation) {
            return flatbuffers.decodeVectorField(ASTFormat.Annotation, 1, @"#self".@"#ref");
        }

        pub fn featuresSet(@"#self": FeaturesDirective) ?ASTFormat.FeaturesSet {
            return flatbuffers.decodeTableField(ASTFormat.FeaturesSet, 2, @"#self".@"#ref");
        }

        pub fn featuresPos(@"#self": FeaturesDirective) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const FeaturesSet = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[24];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            lCurlPos: ?ASTFormat.Position = null,
            content: ?[]const ASTFormat.FeatureId = null,
            commaPoses: ?[]const ASTFormat.Position = null,
            rCurlPos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FeaturesSet) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn lCurlPos(@"#self": FeaturesSet) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn content(@"#self": FeaturesSet) ?flatbuffers.Vector(ASTFormat.FeatureId) {
            return flatbuffers.decodeVectorField(ASTFormat.FeatureId, 2, @"#self".@"#ref");
        }

        pub fn commaPoses(@"#self": FeaturesSet) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn rCurlPos(@"#self": FeaturesSet) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const File = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[25];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            fileName: ?[]const u8 = null,
            filePath: ?[]const u8 = null,
            package: ?ASTFormat.PackageSpec = null,
            imports: ?[]const ASTFormat.ImportSpec = null,
            decls: ?[]const ASTFormat.Decl = null,
            feature: ?ASTFormat.FeaturesDirective = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": File) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn fileName(@"#self": File) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn filePath(@"#self": File) ?flatbuffers.String {
            return flatbuffers.decodeStringField(2, @"#self".@"#ref");
        }

        pub fn package(@"#self": File) ?ASTFormat.PackageSpec {
            return flatbuffers.decodeTableField(ASTFormat.PackageSpec, 3, @"#self".@"#ref");
        }

        pub fn imports(@"#self": File) ?flatbuffers.Vector(ASTFormat.ImportSpec) {
            return flatbuffers.decodeVectorField(ASTFormat.ImportSpec, 4, @"#self".@"#ref");
        }

        pub fn decls(@"#self": File) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 5, @"#self".@"#ref");
        }

        pub fn feature(@"#self": File) ?ASTFormat.FeaturesDirective {
            return flatbuffers.decodeTableField(ASTFormat.FeaturesDirective, 6, @"#self".@"#ref");
        }
    };

    pub const ForInExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[26];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            pattern: ?ASTFormat.Pattern = null,
            in_pos: ?ASTFormat.Position = null,
            in_expr: ?ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
            if_pos: ?ASTFormat.Position = null,
            pattern_guard: ?ASTFormat.Expr = null,
            body: ?ASTFormat.Block = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ForInExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": ForInExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn pattern(@"#self": ForInExpr) ?ASTFormat.Pattern {
            return flatbuffers.decodeTableField(ASTFormat.Pattern, 2, @"#self".@"#ref");
        }

        pub fn in_pos(@"#self": ForInExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn in_expr(@"#self": ForInExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 4, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": ForInExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn if_pos(@"#self": ForInExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }

        pub fn pattern_guard(@"#self": ForInExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 7, @"#self".@"#ref");
        }

        pub fn body(@"#self": ForInExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 8, @"#self".@"#ref");
        }
    };

    pub const FuncArg = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[27];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            name: ?[]const u8 = null,
            name_pos: ?ASTFormat.Position = null,
            colon_pos: ?ASTFormat.Position = null,
            expr: ?ASTFormat.Expr = null,
            comma_pos: ?ASTFormat.Position = null,
            withInout: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FuncArg) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn name(@"#self": FuncArg) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn name_pos(@"#self": FuncArg) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": FuncArg) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn expr(@"#self": FuncArg) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 4, @"#self".@"#ref");
        }

        pub fn comma_pos(@"#self": FuncArg) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn withInout(@"#self": FuncArg) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }
    };

    pub const FuncBody = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[28];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            param_list: ?ASTFormat.FuncParamList = null,
            arrow_pos: ?ASTFormat.Position = null,
            colon_pos: ?ASTFormat.Position = null,
            ret_type: ?ASTFormat.Type = null,
            has_body: bool = false,
            body: ?ASTFormat.Block = null,
            generic: ?ASTFormat.Generic = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FuncBody) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn param_list(@"#self": FuncBody) ?ASTFormat.FuncParamList {
            return flatbuffers.decodeTableField(ASTFormat.FuncParamList, 1, @"#self".@"#ref");
        }

        pub fn arrow_pos(@"#self": FuncBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": FuncBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn ret_type(@"#self": FuncBody) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 4, @"#self".@"#ref");
        }

        pub fn has_body(@"#self": FuncBody) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }

        pub fn body(@"#self": FuncBody) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 6, @"#self".@"#ref");
        }

        pub fn generic(@"#self": FuncBody) ?ASTFormat.Generic {
            return flatbuffers.decodeTableField(ASTFormat.Generic, 7, @"#self".@"#ref");
        }
    };

    pub const FuncDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[29];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            right_paren_pos: ?ASTFormat.Position = null,
            func_body: ?ASTFormat.FuncBody = null,
            is_setter: bool = false,
            is_getter: bool = false,
            op_kind: i32 = 0,
            isEnumConstruct: bool = false,
            modal: ?ASTFormat.ModalInfo = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FuncDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": FuncDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": FuncDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn func_body(@"#self": FuncDecl) ?ASTFormat.FuncBody {
            return flatbuffers.decodeTableField(ASTFormat.FuncBody, 3, @"#self".@"#ref");
        }

        pub fn is_setter(@"#self": FuncDecl) bool {
            return flatbuffers.decodeScalarField(bool, 4, @"#self".@"#ref", false);
        }

        pub fn is_getter(@"#self": FuncDecl) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }

        pub fn op_kind(@"#self": FuncDecl) i32 {
            return flatbuffers.decodeScalarField(i32, 6, @"#self".@"#ref", 0);
        }

        pub fn isEnumConstruct(@"#self": FuncDecl) bool {
            return flatbuffers.decodeScalarField(bool, 7, @"#self".@"#ref", false);
        }

        pub fn modal(@"#self": FuncDecl) ?ASTFormat.ModalInfo {
            return flatbuffers.decodeTableField(ASTFormat.ModalInfo, 8, @"#self".@"#ref");
        }
    };

    pub const FuncParam = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[30];
        pub const @"#constructor" = struct {
            nodeBase: ?ASTFormat.NodeBase = null,
            base: ?ASTFormat.VarDecl = null,
            colon_pos: ?ASTFormat.Position = null,
            assignment: ?ASTFormat.Expr = null,
            comma_pos: ?ASTFormat.Position = null,
            is_named_param: bool = false,
            is_member_param: bool = false,
            not_mark_pos: ?ASTFormat.Position = null,
            has_let_or_var: bool = false,
            macroParam_type: ASTFormat.MacroParam = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn nodeBase(@"#self": FuncParam) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn base(@"#self": FuncParam) ?ASTFormat.VarDecl {
            return flatbuffers.decodeTableField(ASTFormat.VarDecl, 1, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": FuncParam) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn assignment(@"#self": FuncParam) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn comma_pos(@"#self": FuncParam) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn is_named_param(@"#self": FuncParam) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }

        pub fn is_member_param(@"#self": FuncParam) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }

        pub fn not_mark_pos(@"#self": FuncParam) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }

        pub fn has_let_or_var(@"#self": FuncParam) bool {
            return flatbuffers.decodeScalarField(bool, 8, @"#self".@"#ref", false);
        }

        pub fn macroParam_type(@"#self": FuncParam) ASTFormat.MacroParam {
            return flatbuffers.decodeUnionField(ASTFormat.MacroParam, 9, 10, @"#self".@"#ref");
        }
    };

    pub const FuncParamList = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[31];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            params: ?[]const ASTFormat.FuncParam = null,
            right_paren_pos: ?ASTFormat.Position = null,
            this_param: ?ASTFormat.ThisParam = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FuncParamList) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": FuncParamList) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn params(@"#self": FuncParamList) ?flatbuffers.Vector(ASTFormat.FuncParam) {
            return flatbuffers.decodeVectorField(ASTFormat.FuncParam, 2, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": FuncParamList) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn this_param(@"#self": FuncParamList) ?ASTFormat.ThisParam {
            return flatbuffers.decodeTableField(ASTFormat.ThisParam, 4, @"#self".@"#ref");
        }
    };

    pub const FuncType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[32];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            param_types: ?[]const ASTFormat.Type = null,
            right_paren_pos: ?ASTFormat.Position = null,
            arrow_pos: ?ASTFormat.Position = null,
            ret_type: ?ASTFormat.Type = null,
            isC: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": FuncType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": FuncType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn param_types(@"#self": FuncType) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 2, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": FuncType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn arrow_pos(@"#self": FuncType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn ret_type(@"#self": FuncType) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 5, @"#self".@"#ref");
        }

        pub fn isC(@"#self": FuncType) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }
    };

    pub const Generic = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[33];
        pub const @"#constructor" = struct {
            left_angle_pos: ?ASTFormat.Position = null,
            type_parameters: ?[]const ASTFormat.GenericParamDecl = null,
            right_angle_pos: ?ASTFormat.Position = null,
            generic_constraints: ?[]const ASTFormat.GenericConstraint = null,
            content: ?[]const u8 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn left_angle_pos(@"#self": Generic) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 0, @"#self".@"#ref");
        }

        pub fn type_parameters(@"#self": Generic) ?flatbuffers.Vector(ASTFormat.GenericParamDecl) {
            return flatbuffers.decodeVectorField(ASTFormat.GenericParamDecl, 1, @"#self".@"#ref");
        }

        pub fn right_angle_pos(@"#self": Generic) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn generic_constraints(@"#self": Generic) ?flatbuffers.Vector(ASTFormat.GenericConstraint) {
            return flatbuffers.decodeVectorField(ASTFormat.GenericConstraint, 3, @"#self".@"#ref");
        }

        pub fn content(@"#self": Generic) ?flatbuffers.String {
            return flatbuffers.decodeStringField(4, @"#self".@"#ref");
        }
    };

    pub const GenericConstraint = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[34];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            where_pos: ?ASTFormat.Position = null,
            type: ?ASTFormat.RefType = null,
            operator_pos: ?ASTFormat.Position = null,
            upper_bound: ?[]const ASTFormat.Type = null,
            bit_and_pos_vec: ?[]const ASTFormat.Position = null,
            comma_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": GenericConstraint) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn where_pos(@"#self": GenericConstraint) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": GenericConstraint) ?ASTFormat.RefType {
            return flatbuffers.decodeTableField(ASTFormat.RefType, 2, @"#self".@"#ref");
        }

        pub fn operator_pos(@"#self": GenericConstraint) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn upper_bound(@"#self": GenericConstraint) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 4, @"#self".@"#ref");
        }

        pub fn bit_and_pos_vec(@"#self": GenericConstraint) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn comma_pos(@"#self": GenericConstraint) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }
    };

    pub const GenericParamDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[35];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            comma_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": GenericParamDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn comma_pos(@"#self": GenericParamDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }
    };

    pub const Handler = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[36];
        pub const @"#constructor" = struct {
            handler_pos: ?ASTFormat.Position = null,
            command_pattern: ?ASTFormat.Pattern = null,
            handle_block: ?ASTFormat.Block = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn handler_pos(@"#self": Handler) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 0, @"#self".@"#ref");
        }

        pub fn command_pattern(@"#self": Handler) ?ASTFormat.Pattern {
            return flatbuffers.decodeTableField(ASTFormat.Pattern, 1, @"#self".@"#ref");
        }

        pub fn handle_block(@"#self": Handler) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 2, @"#self".@"#ref");
        }
    };

    pub const IfExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[37];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            if_pos: ?ASTFormat.Position = null,
            cond_expr: ?ASTFormat.Expr = null,
            body: ?ASTFormat.Block = null,
            has_else: bool = false,
            else_pos: ?ASTFormat.Position = null,
            else_body: ?ASTFormat.Expr = null,
            isElseIf: bool = false,
            left_paren_pos: ?ASTFormat.Position = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": IfExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn if_pos(@"#self": IfExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn cond_expr(@"#self": IfExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn body(@"#self": IfExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 3, @"#self".@"#ref");
        }

        pub fn has_else(@"#self": IfExpr) bool {
            return flatbuffers.decodeScalarField(bool, 4, @"#self".@"#ref", false);
        }

        pub fn else_pos(@"#self": IfExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn else_body(@"#self": IfExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 6, @"#self".@"#ref");
        }

        pub fn isElseIf(@"#self": IfExpr) bool {
            return flatbuffers.decodeScalarField(bool, 7, @"#self".@"#ref", false);
        }

        pub fn left_paren_pos(@"#self": IfExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 8, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": IfExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 9, @"#self".@"#ref");
        }
    };

    pub const ImportContent = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[38];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            kind: ASTFormat.ImportKind = @fromBackingInt(0),
            prefixPaths: ?[]const []const u8 = null,
            prefixPoses: ?[]const ASTFormat.Position = null,
            prefixDotPoses: ?[]const ASTFormat.Position = null,
            identifier: ?[]const u8 = null,
            identifierPos: ?ASTFormat.Position = null,
            asPos: ?ASTFormat.Position = null,
            asIdentifier: ?[]const u8 = null,
            asIdentifierPos: ?ASTFormat.Position = null,
            leftCurlPos: ?ASTFormat.Position = null,
            items: ?[]const ASTFormat.ImportContent = null,
            commaPoses: ?[]const ASTFormat.Position = null,
            rightCurlPos: ?ASTFormat.Position = null,
            hasDoubleColon: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ImportContent) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn kind(@"#self": ImportContent) ASTFormat.ImportKind {
            return flatbuffers.decodeEnumField(ASTFormat.ImportKind, 1, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn prefixPaths(@"#self": ImportContent) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 2, @"#self".@"#ref");
        }

        pub fn prefixPoses(@"#self": ImportContent) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn prefixDotPoses(@"#self": ImportContent) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": ImportContent) ?flatbuffers.String {
            return flatbuffers.decodeStringField(5, @"#self".@"#ref");
        }

        pub fn identifierPos(@"#self": ImportContent) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }

        pub fn asPos(@"#self": ImportContent) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }

        pub fn asIdentifier(@"#self": ImportContent) ?flatbuffers.String {
            return flatbuffers.decodeStringField(8, @"#self".@"#ref");
        }

        pub fn asIdentifierPos(@"#self": ImportContent) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 9, @"#self".@"#ref");
        }

        pub fn leftCurlPos(@"#self": ImportContent) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 10, @"#self".@"#ref");
        }

        pub fn items(@"#self": ImportContent) ?flatbuffers.Vector(ASTFormat.ImportContent) {
            return flatbuffers.decodeVectorField(ASTFormat.ImportContent, 11, @"#self".@"#ref");
        }

        pub fn commaPoses(@"#self": ImportContent) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 12, @"#self".@"#ref");
        }

        pub fn rightCurlPos(@"#self": ImportContent) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 13, @"#self".@"#ref");
        }

        pub fn hasDoubleColon(@"#self": ImportContent) bool {
            return flatbuffers.decodeScalarField(bool, 14, @"#self".@"#ref", false);
        }
    };

    pub const ImportSpec = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[39];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            reExport: ASTFormat.ReExportKind = @fromBackingInt(0),
            importPos: ?ASTFormat.Position = null,
            content: ?ASTFormat.ImportContent = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ImportSpec) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn reExport(@"#self": ImportSpec) ASTFormat.ReExportKind {
            return flatbuffers.decodeEnumField(ASTFormat.ReExportKind, 1, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn importPos(@"#self": ImportSpec) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn content(@"#self": ImportSpec) ?ASTFormat.ImportContent {
            return flatbuffers.decodeTableField(ASTFormat.ImportContent, 3, @"#self".@"#ref");
        }
    };

    pub const IncOrDecExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[40];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            operator_kind: u16 = 0,
            operator_pos: ?ASTFormat.Position = null,
            expr: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": IncOrDecExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn operator_kind(@"#self": IncOrDecExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 1, @"#self".@"#ref", 0);
        }

        pub fn operator_pos(@"#self": IncOrDecExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn expr(@"#self": IncOrDecExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }
    };

    pub const InterfaceBody = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[41];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_curl_pos: ?ASTFormat.Position = null,
            decls: ?[]const ASTFormat.Decl = null,
            right_curl_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": InterfaceBody) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": InterfaceBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn decls(@"#self": InterfaceBody) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 2, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": InterfaceBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const InterfaceDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[42];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            upper_bound_pos: ?ASTFormat.Position = null,
            super_types: ?[]const ASTFormat.Type = null,
            body: ?ASTFormat.InterfaceBody = null,
            sub_decls: ?[]const ASTFormat.Decl = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": InterfaceDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn upper_bound_pos(@"#self": InterfaceDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn super_types(@"#self": InterfaceDecl) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 2, @"#self".@"#ref");
        }

        pub fn body(@"#self": InterfaceDecl) ?ASTFormat.InterfaceBody {
            return flatbuffers.decodeTableField(ASTFormat.InterfaceBody, 3, @"#self".@"#ref");
        }

        pub fn sub_decls(@"#self": InterfaceDecl) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 4, @"#self".@"#ref");
        }
    };

    pub const IsExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[43];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            expr: ?ASTFormat.Expr = null,
            is_type: ?ASTFormat.Type = null,
            is_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": IsExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn expr(@"#self": IsExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn is_type(@"#self": IsExpr) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 2, @"#self".@"#ref");
        }

        pub fn is_pos(@"#self": IsExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const JumpExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[44];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            is_break: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": JumpExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn is_break(@"#self": JumpExpr) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }
    };

    pub const LambdaExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[45];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            body: ?ASTFormat.FuncBody = null,
            mockSupported: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": LambdaExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn body(@"#self": LambdaExpr) ?ASTFormat.FuncBody {
            return flatbuffers.decodeTableField(ASTFormat.FuncBody, 1, @"#self".@"#ref");
        }

        pub fn mockSupported(@"#self": LambdaExpr) bool {
            return flatbuffers.decodeScalarField(bool, 2, @"#self".@"#ref", false);
        }
    };

    pub const LetPatternDestructor = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[46];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            patterns: ?[]const ASTFormat.Pattern = null,
            bit_or_pos_vec: ?[]const ASTFormat.Position = null,
            backarrow_pos: ?ASTFormat.Position = null,
            initializer: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": LetPatternDestructor) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn patterns(@"#self": LetPatternDestructor) ?flatbuffers.Vector(ASTFormat.Pattern) {
            return flatbuffers.decodeVectorField(ASTFormat.Pattern, 1, @"#self".@"#ref");
        }

        pub fn bit_or_pos_vec(@"#self": LetPatternDestructor) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn backarrow_pos(@"#self": LetPatternDestructor) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn initializer(@"#self": LetPatternDestructor) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 4, @"#self".@"#ref");
        }
    };

    pub const LitConstExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[47];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            literal: ?[]const u8 = null,
            literal_const_kind: u16 = 0,
            delimiter_num: u16 = 0,
            string_kind: u16 = 0,
            is_single_quote: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": LitConstExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn literal(@"#self": LitConstExpr) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn literal_const_kind(@"#self": LitConstExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 2, @"#self".@"#ref", 0);
        }

        pub fn delimiter_num(@"#self": LitConstExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 3, @"#self".@"#ref", 0);
        }

        pub fn string_kind(@"#self": LitConstExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 4, @"#self".@"#ref", 0);
        }

        pub fn is_single_quote(@"#self": LitConstExpr) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }
    };

    pub const MacroDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[48];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            leftParenPos: ?ASTFormat.Position = null,
            rightParenPos: ?ASTFormat.Position = null,
            func_body: ?ASTFormat.FuncBody = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MacroDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn leftParenPos(@"#self": MacroDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn rightParenPos(@"#self": MacroDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn func_body(@"#self": MacroDecl) ?ASTFormat.FuncBody {
            return flatbuffers.decodeTableField(ASTFormat.FuncBody, 3, @"#self".@"#ref");
        }
    };

    pub const MacroExpandDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[49];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            invocation: ?ASTFormat.MacroInvocation = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MacroExpandDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn invocation(@"#self": MacroExpandDecl) ?ASTFormat.MacroInvocation {
            return flatbuffers.decodeTableField(ASTFormat.MacroInvocation, 1, @"#self".@"#ref");
        }
    };

    pub const MacroExpandExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[50];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            invocation: ?ASTFormat.MacroInvocation = null,
            identifier: ?[]const u8 = null,
            identifierPos: ?ASTFormat.Position = null,
            annotations: ?[]const ASTFormat.Annotation = null,
            modifiers: ?[]const ASTFormat.Modifier = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MacroExpandExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn invocation(@"#self": MacroExpandExpr) ?ASTFormat.MacroInvocation {
            return flatbuffers.decodeTableField(ASTFormat.MacroInvocation, 1, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": MacroExpandExpr) ?flatbuffers.String {
            return flatbuffers.decodeStringField(2, @"#self".@"#ref");
        }

        pub fn identifierPos(@"#self": MacroExpandExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn annotations(@"#self": MacroExpandExpr) ?flatbuffers.Vector(ASTFormat.Annotation) {
            return flatbuffers.decodeVectorField(ASTFormat.Annotation, 4, @"#self".@"#ref");
        }

        pub fn modifiers(@"#self": MacroExpandExpr) ?flatbuffers.Vector(ASTFormat.Modifier) {
            return flatbuffers.decodeVectorField(ASTFormat.Modifier, 5, @"#self".@"#ref");
        }
    };

    pub const MacroExpandParam = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[51];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.FuncParam = null,
            invocation: ?ASTFormat.MacroInvocation = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MacroExpandParam) ?ASTFormat.FuncParam {
            return flatbuffers.decodeTableField(ASTFormat.FuncParam, 0, @"#self".@"#ref");
        }

        pub fn invocation(@"#self": MacroExpandParam) ?ASTFormat.MacroInvocation {
            return flatbuffers.decodeTableField(ASTFormat.MacroInvocation, 1, @"#self".@"#ref");
        }
    };

    pub const MacroInvocation = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[52];
        pub const @"#constructor" = struct {
            fullName: ?[]const u8 = null,
            identifier: ?[]const u8 = null,
            identifierPos: ?ASTFormat.Position = null,
            leftSquarePos: ?ASTFormat.Position = null,
            rightSquarePos: ?ASTFormat.Position = null,
            leftParenPos: ?ASTFormat.Position = null,
            rightParenPos: ?ASTFormat.Position = null,
            atPos: ?ASTFormat.Position = null,
            attrs: ?[]const ASTFormat.Token = null,
            args: ?[]const ASTFormat.Token = null,
            decl: ?ASTFormat.Decl = null,
            hasParenthesis: bool = false,
            is_compile_time_visible: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn fullName(@"#self": MacroInvocation) ?flatbuffers.String {
            return flatbuffers.decodeStringField(0, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": MacroInvocation) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn identifierPos(@"#self": MacroInvocation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn leftSquarePos(@"#self": MacroInvocation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn rightSquarePos(@"#self": MacroInvocation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn leftParenPos(@"#self": MacroInvocation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn rightParenPos(@"#self": MacroInvocation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }

        pub fn atPos(@"#self": MacroInvocation) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }

        pub fn attrs(@"#self": MacroInvocation) ?flatbuffers.Vector(ASTFormat.Token) {
            return flatbuffers.decodeVectorField(ASTFormat.Token, 8, @"#self".@"#ref");
        }

        pub fn args(@"#self": MacroInvocation) ?flatbuffers.Vector(ASTFormat.Token) {
            return flatbuffers.decodeVectorField(ASTFormat.Token, 9, @"#self".@"#ref");
        }

        pub fn decl(@"#self": MacroInvocation) ?ASTFormat.Decl {
            return flatbuffers.decodeTableField(ASTFormat.Decl, 10, @"#self".@"#ref");
        }

        pub fn hasParenthesis(@"#self": MacroInvocation) bool {
            return flatbuffers.decodeScalarField(bool, 11, @"#self".@"#ref", false);
        }

        pub fn is_compile_time_visible(@"#self": MacroInvocation) bool {
            return flatbuffers.decodeScalarField(bool, 12, @"#self".@"#ref", false);
        }
    };

    pub const MainDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[53];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            func_body: ?ASTFormat.FuncBody = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MainDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn func_body(@"#self": MainDecl) ?ASTFormat.FuncBody {
            return flatbuffers.decodeTableField(ASTFormat.FuncBody, 1, @"#self".@"#ref");
        }
    };

    pub const MatchCase = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[54];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            patterns: ?[]const ASTFormat.Pattern = null,
            patternguard: ?ASTFormat.Expr = null,
            if_pos: ?ASTFormat.Position = null,
            arrow_pos: ?ASTFormat.Position = null,
            expr_or_decls: ?ASTFormat.Block = null,
            bit_or_pos_vec: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MatchCase) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn patterns(@"#self": MatchCase) ?flatbuffers.Vector(ASTFormat.Pattern) {
            return flatbuffers.decodeVectorField(ASTFormat.Pattern, 1, @"#self".@"#ref");
        }

        pub fn patternguard(@"#self": MatchCase) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn if_pos(@"#self": MatchCase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn arrow_pos(@"#self": MatchCase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn expr_or_decls(@"#self": MatchCase) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 5, @"#self".@"#ref");
        }

        pub fn bit_or_pos_vec(@"#self": MatchCase) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 6, @"#self".@"#ref");
        }
    };

    pub const MatchCaseOther = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[55];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            match_expr: ?ASTFormat.Expr = null,
            arrow_pos: ?ASTFormat.Position = null,
            expr_or_decls: ?ASTFormat.Block = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MatchCaseOther) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn match_expr(@"#self": MatchCaseOther) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn arrow_pos(@"#self": MatchCaseOther) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn expr_or_decls(@"#self": MatchCaseOther) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 3, @"#self".@"#ref");
        }
    };

    pub const MatchExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[56];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            match_mode: bool = false,
            left_paren_pos: ?ASTFormat.Position = null,
            selector: ?ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
            left_curl_pos: ?ASTFormat.Position = null,
            match_cases: ?[]const ASTFormat.MatchCase = null,
            match_case_others: ?[]const ASTFormat.MatchCaseOther = null,
            right_curl_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MatchExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn match_mode(@"#self": MatchExpr) bool {
            return flatbuffers.decodeScalarField(bool, 1, @"#self".@"#ref", false);
        }

        pub fn left_paren_pos(@"#self": MatchExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn selector(@"#self": MatchExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": MatchExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": MatchExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn match_cases(@"#self": MatchExpr) ?flatbuffers.Vector(ASTFormat.MatchCase) {
            return flatbuffers.decodeVectorField(ASTFormat.MatchCase, 6, @"#self".@"#ref");
        }

        pub fn match_case_others(@"#self": MatchExpr) ?flatbuffers.Vector(ASTFormat.MatchCaseOther) {
            return flatbuffers.decodeVectorField(ASTFormat.MatchCaseOther, 7, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": MatchExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 8, @"#self".@"#ref");
        }
    };

    pub const MemberAccess = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[57];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            base_expr: ?ASTFormat.Expr = null,
            dot_pos: ?ASTFormat.Position = null,
            field: ?[]const u8 = null,
            field_pos: ?ASTFormat.Position = null,
            left_angle_pos: ?ASTFormat.Position = null,
            type_arguments: ?[]const ASTFormat.Type = null,
            right_angle_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": MemberAccess) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn base_expr(@"#self": MemberAccess) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn dot_pos(@"#self": MemberAccess) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn field(@"#self": MemberAccess) ?flatbuffers.String {
            return flatbuffers.decodeStringField(3, @"#self".@"#ref");
        }

        pub fn field_pos(@"#self": MemberAccess) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn left_angle_pos(@"#self": MemberAccess) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn type_arguments(@"#self": MemberAccess) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 6, @"#self".@"#ref");
        }

        pub fn right_angle_pos(@"#self": MemberAccess) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }
    };

    pub const ModalInfo = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[58];
        pub const @"#constructor" = struct {
            at_pos: ?ASTFormat.Position = null,
            local_pos: ?ASTFormat.Position = null,
            local: ASTFormat.ASTMode = @fromBackingInt(0),
        };

        @"#ref": flatbuffers.Ref,

        pub fn at_pos(@"#self": ModalInfo) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 0, @"#self".@"#ref");
        }

        pub fn local_pos(@"#self": ModalInfo) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn local(@"#self": ModalInfo) ASTFormat.ASTMode {
            return flatbuffers.decodeEnumField(ASTFormat.ASTMode, 2, @"#self".@"#ref", @fromBackingInt(0));
        }
    };

    pub const Modifier = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[59];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            kind: u16 = 0,
            is_explicit: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Modifier) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn kind(@"#self": Modifier) u16 {
            return flatbuffers.decodeScalarField(u16, 1, @"#self".@"#ref", 0);
        }

        pub fn is_explicit(@"#self": Modifier) bool {
            return flatbuffers.decodeScalarField(bool, 2, @"#self".@"#ref", false);
        }
    };

    pub const Node = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[60];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            root_type: ASTFormat.AnyNode = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Node) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn root_type(@"#self": Node) ASTFormat.AnyNode {
            return flatbuffers.decodeUnionField(ASTFormat.AnyNode, 1, 2, @"#self".@"#ref");
        }
    };

    pub const NodeBase = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[61];
        pub const @"#constructor" = struct {
            begin: ?ASTFormat.Position = null,
            end: ?ASTFormat.Position = null,
            ast_kind: ?[]const u8 = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn begin(@"#self": NodeBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 0, @"#self".@"#ref");
        }

        pub fn end(@"#self": NodeBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn ast_kind(@"#self": NodeBase) ?flatbuffers.String {
            return flatbuffers.decodeStringField(2, @"#self".@"#ref");
        }
    };

    pub const OptionType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[62];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            component_type: ?ASTFormat.Type = null,
            quest_num: i32 = 0,
            quest_vector: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": OptionType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn component_type(@"#self": OptionType) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn quest_num(@"#self": OptionType) i32 {
            return flatbuffers.decodeScalarField(i32, 2, @"#self".@"#ref", 0);
        }

        pub fn quest_vector(@"#self": OptionType) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const OptionalChainExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[63];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            expr: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": OptionalChainExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn expr(@"#self": OptionalChainExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }
    };

    pub const OptionalExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[64];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            baseExpr: ?ASTFormat.Expr = null,
            quest_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": OptionalExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn baseExpr(@"#self": OptionalExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn quest_pos(@"#self": OptionalExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }
    };

    pub const PackageSpec = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[65];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            macroPos: ?ASTFormat.Position = null,
            packagePos: ?ASTFormat.Position = null,
            prefixPaths: ?[]const []const u8 = null,
            prefixPoses: ?[]const ASTFormat.Position = null,
            prefixDotPoses: ?[]const ASTFormat.Position = null,
            packageName: ?[]const u8 = null,
            packageNamePos: ?ASTFormat.Position = null,
            accessible: ASTFormat.AccessibleKind = @fromBackingInt(0),
            hasMacro: bool = false,
            hasDoubleColon: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": PackageSpec) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn macroPos(@"#self": PackageSpec) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn packagePos(@"#self": PackageSpec) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn prefixPaths(@"#self": PackageSpec) ?flatbuffers.Vector(flatbuffers.String) {
            return flatbuffers.decodeVectorField(flatbuffers.String, 3, @"#self".@"#ref");
        }

        pub fn prefixPoses(@"#self": PackageSpec) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn prefixDotPoses(@"#self": PackageSpec) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn packageName(@"#self": PackageSpec) ?flatbuffers.String {
            return flatbuffers.decodeStringField(6, @"#self".@"#ref");
        }

        pub fn packageNamePos(@"#self": PackageSpec) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }

        pub fn accessible(@"#self": PackageSpec) ASTFormat.AccessibleKind {
            return flatbuffers.decodeEnumField(ASTFormat.AccessibleKind, 8, @"#self".@"#ref", @fromBackingInt(0));
        }

        pub fn hasMacro(@"#self": PackageSpec) bool {
            return flatbuffers.decodeScalarField(bool, 9, @"#self".@"#ref", false);
        }

        pub fn hasDoubleColon(@"#self": PackageSpec) bool {
            return flatbuffers.decodeScalarField(bool, 10, @"#self".@"#ref", false);
        }
    };

    pub const ParenExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[66];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            expr: ?ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ParenExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": ParenExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn expr(@"#self": ParenExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": ParenExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const ParenType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[67];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            type: ?ASTFormat.Type = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ParenType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": ParenType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": ParenType) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 2, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": ParenType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const Pattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[68];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            pattern_type: ASTFormat.AnyPattern = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Pattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn pattern_type(@"#self": Pattern) ASTFormat.AnyPattern {
            return flatbuffers.decodeUnionField(ASTFormat.AnyPattern, 1, 2, @"#self".@"#ref");
        }
    };

    pub const PerformExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[69];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            expr: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": PerformExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn expr(@"#self": PerformExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }
    };

    pub const PrimaryCtorDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[70];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            func_body: ?ASTFormat.FuncBody = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": PrimaryCtorDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn func_body(@"#self": PrimaryCtorDecl) ?ASTFormat.FuncBody {
            return flatbuffers.decodeTableField(ASTFormat.FuncBody, 1, @"#self".@"#ref");
        }
    };

    pub const PrimitiveType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[71];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            type_str: ?[]const u8 = null,
            kind: u16 = 0,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": PrimitiveType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn type_str(@"#self": PrimitiveType) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn kind(@"#self": PrimitiveType) u16 {
            return flatbuffers.decodeScalarField(u16, 2, @"#self".@"#ref", 0);
        }
    };

    pub const PrimitiveTypeExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[72];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            kind: u16 = 0,
            modal: ?ASTFormat.ModalInfo = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": PrimitiveTypeExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn kind(@"#self": PrimitiveTypeExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 1, @"#self".@"#ref", 0);
        }

        pub fn modal(@"#self": PrimitiveTypeExpr) ?ASTFormat.ModalInfo {
            return flatbuffers.decodeTableField(ASTFormat.ModalInfo, 2, @"#self".@"#ref");
        }
    };

    pub const PropDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[73];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.VarDecl = null,
            colon_pos: ?ASTFormat.Position = null,
            left_curl_pos: ?ASTFormat.Position = null,
            getters: ?[]const ASTFormat.FuncDecl = null,
            setters: ?[]const ASTFormat.FuncDecl = null,
            right_curl_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": PropDecl) ?ASTFormat.VarDecl {
            return flatbuffers.decodeTableField(ASTFormat.VarDecl, 0, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": PropDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": PropDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn getters(@"#self": PropDecl) ?flatbuffers.Vector(ASTFormat.FuncDecl) {
            return flatbuffers.decodeVectorField(ASTFormat.FuncDecl, 3, @"#self".@"#ref");
        }

        pub fn setters(@"#self": PropDecl) ?flatbuffers.Vector(ASTFormat.FuncDecl) {
            return flatbuffers.decodeVectorField(ASTFormat.FuncDecl, 4, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": PropDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }
    };

    pub const QualifiedType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[74];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            base_type: ?ASTFormat.Type = null,
            dot_pos: ?ASTFormat.Position = null,
            field: ?[]const u8 = null,
            field_pos: ?ASTFormat.Position = null,
            left_angle_pos: ?ASTFormat.Position = null,
            type_arguments: ?[]const ASTFormat.Type = null,
            right_angle_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": QualifiedType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn base_type(@"#self": QualifiedType) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn dot_pos(@"#self": QualifiedType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn field(@"#self": QualifiedType) ?flatbuffers.String {
            return flatbuffers.decodeStringField(3, @"#self".@"#ref");
        }

        pub fn field_pos(@"#self": QualifiedType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn left_angle_pos(@"#self": QualifiedType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn type_arguments(@"#self": QualifiedType) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 6, @"#self".@"#ref");
        }

        pub fn right_angle_pos(@"#self": QualifiedType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 7, @"#self".@"#ref");
        }
    };

    pub const QuoteExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[75];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            exprs: ?[]const ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": QuoteExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": QuoteExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn exprs(@"#self": QuoteExpr) ?flatbuffers.Vector(ASTFormat.Expr) {
            return flatbuffers.decodeVectorField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": QuoteExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const RangeExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[76];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            start_expr: ?ASTFormat.Expr = null,
            range_pos: ?ASTFormat.Position = null,
            stop_expr: ?ASTFormat.Expr = null,
            colon_pos: ?ASTFormat.Position = null,
            step_expr: ?ASTFormat.Expr = null,
            is_closed: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": RangeExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn start_expr(@"#self": RangeExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn range_pos(@"#self": RangeExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn stop_expr(@"#self": RangeExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": RangeExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn step_expr(@"#self": RangeExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 5, @"#self".@"#ref");
        }

        pub fn is_closed(@"#self": RangeExpr) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }
    };

    pub const RefExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[77];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            ref: ?ASTFormat.Reference = null,
            left_angle_pos: ?ASTFormat.Position = null,
            type_arguments: ?[]const ASTFormat.Type = null,
            right_angle_pos: ?ASTFormat.Position = null,
            is_this: bool = false,
            is_super: bool = false,
            is_quote_dollar: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": RefExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn ref(@"#self": RefExpr) ?ASTFormat.Reference {
            return flatbuffers.decodeTableField(ASTFormat.Reference, 1, @"#self".@"#ref");
        }

        pub fn left_angle_pos(@"#self": RefExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn type_arguments(@"#self": RefExpr) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 3, @"#self".@"#ref");
        }

        pub fn right_angle_pos(@"#self": RefExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn is_this(@"#self": RefExpr) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }

        pub fn is_super(@"#self": RefExpr) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }

        pub fn is_quote_dollar(@"#self": RefExpr) bool {
            return flatbuffers.decodeScalarField(bool, 7, @"#self".@"#ref", false);
        }
    };

    pub const RefType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[78];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            ref: ?ASTFormat.Reference = null,
            left_angle_pos: ?ASTFormat.Position = null,
            type_arguments: ?[]const ASTFormat.Type = null,
            right_angle_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": RefType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn ref(@"#self": RefType) ?ASTFormat.Reference {
            return flatbuffers.decodeTableField(ASTFormat.Reference, 1, @"#self".@"#ref");
        }

        pub fn left_angle_pos(@"#self": RefType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn type_arguments(@"#self": RefType) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 3, @"#self".@"#ref");
        }

        pub fn right_angle_pos(@"#self": RefType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const Reference = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[79];
        pub const @"#constructor" = struct {
            identifier: ?[]const u8 = null,
            identifier_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn identifier(@"#self": Reference) ?flatbuffers.String {
            return flatbuffers.decodeStringField(0, @"#self".@"#ref");
        }

        pub fn identifier_pos(@"#self": Reference) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }
    };

    pub const ResumeExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[80];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            with_pos: ?ASTFormat.Position = null,
            with_expr: ?ASTFormat.Expr = null,
            throwing_pos: ?ASTFormat.Position = null,
            throwing_expr: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ResumeExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn with_pos(@"#self": ResumeExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn with_expr(@"#self": ResumeExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn throwing_pos(@"#self": ResumeExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn throwing_expr(@"#self": ResumeExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 4, @"#self".@"#ref");
        }
    };

    pub const ReturnExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[81];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            return_pos: ?ASTFormat.Position = null,
            expr: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ReturnExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn return_pos(@"#self": ReturnExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn expr(@"#self": ReturnExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }
    };

    pub const SpawnExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[82];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            spawn_pos: ?ASTFormat.Position = null,
            task_expr: ?ASTFormat.Expr = null,
            has_arg: bool = false,
            spawn_arg_expr: ?ASTFormat.Expr = null,
            left_paren_pos: ?ASTFormat.Position = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": SpawnExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn spawn_pos(@"#self": SpawnExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn task_expr(@"#self": SpawnExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn has_arg(@"#self": SpawnExpr) bool {
            return flatbuffers.decodeScalarField(bool, 3, @"#self".@"#ref", false);
        }

        pub fn spawn_arg_expr(@"#self": SpawnExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 4, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": SpawnExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": SpawnExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }
    };

    pub const StructBody = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[83];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_curl_pos: ?ASTFormat.Position = null,
            decls: ?[]const ASTFormat.Decl = null,
            right_curl_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": StructBody) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_curl_pos(@"#self": StructBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn decls(@"#self": StructBody) ?flatbuffers.Vector(ASTFormat.Decl) {
            return flatbuffers.decodeVectorField(ASTFormat.Decl, 2, @"#self".@"#ref");
        }

        pub fn right_curl_pos(@"#self": StructBody) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const StructDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[84];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            body: ?ASTFormat.StructBody = null,
            upper_bound_pos: ?ASTFormat.Position = null,
            super_types: ?[]const ASTFormat.Type = null,
            generic: ?ASTFormat.Generic = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": StructDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn body(@"#self": StructDecl) ?ASTFormat.StructBody {
            return flatbuffers.decodeTableField(ASTFormat.StructBody, 1, @"#self".@"#ref");
        }

        pub fn upper_bound_pos(@"#self": StructDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn super_types(@"#self": StructDecl) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 3, @"#self".@"#ref");
        }

        pub fn generic(@"#self": StructDecl) ?ASTFormat.Generic {
            return flatbuffers.decodeTableField(ASTFormat.Generic, 4, @"#self".@"#ref");
        }
    };

    pub const SubscriptExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[85];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            base_expr: ?ASTFormat.Expr = null,
            left_square_pos: ?ASTFormat.Position = null,
            index_exprs: ?[]const ASTFormat.Expr = null,
            right_square_pos: ?ASTFormat.Position = null,
            is_tuple_access: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": SubscriptExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn base_expr(@"#self": SubscriptExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn left_square_pos(@"#self": SubscriptExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn index_exprs(@"#self": SubscriptExpr) ?flatbuffers.Vector(ASTFormat.Expr) {
            return flatbuffers.decodeVectorField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn right_square_pos(@"#self": SubscriptExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn is_tuple_access(@"#self": SubscriptExpr) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }
    };

    pub const SynchronizedExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[86];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            sync_pos: ?ASTFormat.Position = null,
            left_paren_pos: ?ASTFormat.Position = null,
            mutex_expr: ?ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
            body: ?ASTFormat.Block = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": SynchronizedExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn sync_pos(@"#self": SynchronizedExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": SynchronizedExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn mutex_expr(@"#self": SynchronizedExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": SynchronizedExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn body(@"#self": SynchronizedExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 5, @"#self".@"#ref");
        }
    };

    pub const ThisParam = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[87];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            this_pos: ?ASTFormat.Position = null,
            comma_pos: ?ASTFormat.Position = null,
            modal: ?ASTFormat.ModalInfo = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ThisParam) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn this_pos(@"#self": ThisParam) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn comma_pos(@"#self": ThisParam) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn modal(@"#self": ThisParam) ?ASTFormat.ModalInfo {
            return flatbuffers.decodeTableField(ASTFormat.ModalInfo, 3, @"#self".@"#ref");
        }
    };

    pub const ThisType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[88];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ThisType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }
    };

    pub const ThrowExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[89];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            expr: ?ASTFormat.Expr = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": ThrowExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn expr(@"#self": ThrowExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }
    };

    pub const Token = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[90];
        pub const @"#constructor" = struct {
            kind: u16 = 0,
            value: ?[]const u8 = null,
            pos: ?ASTFormat.Position = null,
            delimiter_num: u32 = 0,
            is_single_quote: bool = false,
            has_escape: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn kind(@"#self": Token) u16 {
            return flatbuffers.decodeScalarField(u16, 0, @"#self".@"#ref", 0);
        }

        pub fn value(@"#self": Token) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn pos(@"#self": Token) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn delimiter_num(@"#self": Token) u32 {
            return flatbuffers.decodeScalarField(u32, 3, @"#self".@"#ref", 0);
        }

        pub fn is_single_quote(@"#self": Token) bool {
            return flatbuffers.decodeScalarField(bool, 4, @"#self".@"#ref", false);
        }

        pub fn has_escape(@"#self": Token) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }
    };

    pub const TokenPart = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[91];
        pub const @"#constructor" = struct {
            tokens: ?[]const ASTFormat.Token = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn tokens(@"#self": TokenPart) ?flatbuffers.Vector(ASTFormat.Token) {
            return flatbuffers.decodeVectorField(ASTFormat.Token, 0, @"#self".@"#ref");
        }
    };

    pub const TrailingClosureExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[92];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_lambda: ?ASTFormat.Position = null,
            expr: ?ASTFormat.Expr = null,
            lambda: ?ASTFormat.LambdaExpr = null,
            right_lambda: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TrailingClosureExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_lambda(@"#self": TrailingClosureExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn expr(@"#self": TrailingClosureExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn lambda(@"#self": TrailingClosureExpr) ?ASTFormat.LambdaExpr {
            return flatbuffers.decodeTableField(ASTFormat.LambdaExpr, 3, @"#self".@"#ref");
        }

        pub fn right_lambda(@"#self": TrailingClosureExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const TryExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[93];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            resource_spec: ?[]const ASTFormat.VarDecl = null,
            is_resource_spec: bool = false,
            try_block: ?ASTFormat.Block = null,
            catch_blocks: ?[]const ASTFormat.Block = null,
            catch_patterns: ?[]const ASTFormat.Pattern = null,
            finally_pos: ?ASTFormat.Position = null,
            finally_block: ?ASTFormat.Block = null,
            resource_spec_lparen_pos: ?ASTFormat.Position = null,
            resource_spec_rparen_pos: ?ASTFormat.Position = null,
            resource_spec_comma_pos_vec: ?[]const ASTFormat.Position = null,
            catch_pos_vec: ?[]const ASTFormat.Position = null,
            catch_left_paren_pos_vec: ?[]const ASTFormat.Position = null,
            catch_right_paren_pos_vec: ?[]const ASTFormat.Position = null,
            handlers: ?[]const ASTFormat.Handler = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TryExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn resource_spec(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.VarDecl) {
            return flatbuffers.decodeVectorField(ASTFormat.VarDecl, 1, @"#self".@"#ref");
        }

        pub fn is_resource_spec(@"#self": TryExpr) bool {
            return flatbuffers.decodeScalarField(bool, 2, @"#self".@"#ref", false);
        }

        pub fn try_block(@"#self": TryExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 3, @"#self".@"#ref");
        }

        pub fn catch_blocks(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.Block) {
            return flatbuffers.decodeVectorField(ASTFormat.Block, 4, @"#self".@"#ref");
        }

        pub fn catch_patterns(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.Pattern) {
            return flatbuffers.decodeVectorField(ASTFormat.Pattern, 5, @"#self".@"#ref");
        }

        pub fn finally_pos(@"#self": TryExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 6, @"#self".@"#ref");
        }

        pub fn finally_block(@"#self": TryExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 7, @"#self".@"#ref");
        }

        pub fn resource_spec_lparen_pos(@"#self": TryExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 8, @"#self".@"#ref");
        }

        pub fn resource_spec_rparen_pos(@"#self": TryExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 9, @"#self".@"#ref");
        }

        pub fn resource_spec_comma_pos_vec(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 10, @"#self".@"#ref");
        }

        pub fn catch_pos_vec(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 11, @"#self".@"#ref");
        }

        pub fn catch_left_paren_pos_vec(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 12, @"#self".@"#ref");
        }

        pub fn catch_right_paren_pos_vec(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 13, @"#self".@"#ref");
        }

        pub fn handlers(@"#self": TryExpr) ?flatbuffers.Vector(ASTFormat.Handler) {
            return flatbuffers.decodeVectorField(ASTFormat.Handler, 14, @"#self".@"#ref");
        }
    };

    pub const TupleLit = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[94];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            children: ?[]const ASTFormat.Expr = null,
            comma_pos_vec: ?[]const ASTFormat.Position = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TupleLit) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": TupleLit) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn children(@"#self": TupleLit) ?flatbuffers.Vector(ASTFormat.Expr) {
            return flatbuffers.decodeVectorField(ASTFormat.Expr, 2, @"#self".@"#ref");
        }

        pub fn comma_pos_vec(@"#self": TupleLit) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": TupleLit) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const TuplePattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[95];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            left_paren_pos: ?ASTFormat.Position = null,
            patterns: ?[]const ASTFormat.Pattern = null,
            right_paren_pos: ?ASTFormat.Position = null,
            comma_pos_vec: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TuplePattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": TuplePattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn patterns(@"#self": TuplePattern) ?flatbuffers.Vector(ASTFormat.Pattern) {
            return flatbuffers.decodeVectorField(ASTFormat.Pattern, 2, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": TuplePattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn comma_pos_vec(@"#self": TuplePattern) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const TupleType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[96];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            field_types: ?[]const ASTFormat.Type = null,
            left_paren_pos: ?ASTFormat.Position = null,
            right_paren_pos: ?ASTFormat.Position = null,
            comma_pos_vector: ?[]const ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TupleType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn field_types(@"#self": TupleType) ?flatbuffers.Vector(ASTFormat.Type) {
            return flatbuffers.decodeVectorField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": TupleType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": TupleType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn comma_pos_vector(@"#self": TupleType) ?flatbuffers.Vector(ASTFormat.Position) {
            return flatbuffers.decodeVectorField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const Type = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[97];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            type_type: ASTFormat.AnyType = .NONE,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": Type) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn type_type(@"#self": Type) ASTFormat.AnyType {
            return flatbuffers.decodeUnionField(ASTFormat.AnyType, 1, 2, @"#self".@"#ref");
        }
    };

    pub const TypeAliasDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[98];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            assign_pos: ?ASTFormat.Position = null,
            type: ?ASTFormat.Type = null,
            generic: ?ASTFormat.Generic = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TypeAliasDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn assign_pos(@"#self": TypeAliasDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": TypeAliasDecl) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 2, @"#self".@"#ref");
        }

        pub fn generic(@"#self": TypeAliasDecl) ?ASTFormat.Generic {
            return flatbuffers.decodeTableField(ASTFormat.Generic, 3, @"#self".@"#ref");
        }
    };

    pub const TypeBase = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[99];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            comma_pos: ?ASTFormat.Position = null,
            type_parameter_name: ?[]const u8 = null,
            colon_pos: ?ASTFormat.Position = null,
            type_pos: ?ASTFormat.Position = null,
            bit_and_pos: ?ASTFormat.Position = null,
            modal: ?ASTFormat.ModalInfo = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TypeBase) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn comma_pos(@"#self": TypeBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn type_parameter_name(@"#self": TypeBase) ?flatbuffers.String {
            return flatbuffers.decodeStringField(2, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": TypeBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }

        pub fn type_pos(@"#self": TypeBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn bit_and_pos(@"#self": TypeBase) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn modal(@"#self": TypeBase) ?ASTFormat.ModalInfo {
            return flatbuffers.decodeTableField(ASTFormat.ModalInfo, 6, @"#self".@"#ref");
        }
    };

    pub const TypeConvExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[100];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            type: ?ASTFormat.Type = null,
            left_paren_pos: ?ASTFormat.Position = null,
            expr: ?ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TypeConvExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": TypeConvExpr) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": TypeConvExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn expr(@"#self": TypeConvExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": TypeConvExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }
    };

    pub const TypePattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[101];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            pattern: ?ASTFormat.Pattern = null,
            colon_pos: ?ASTFormat.Position = null,
            type: ?ASTFormat.Type = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": TypePattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn pattern(@"#self": TypePattern) ?ASTFormat.Pattern {
            return flatbuffers.decodeTableField(ASTFormat.Pattern, 1, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": TypePattern) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": TypePattern) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 3, @"#self".@"#ref");
        }
    };

    pub const UnaryExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[102];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            expr: ?ASTFormat.Expr = null,
            operator_kind: u16 = 0,
            operator_pos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": UnaryExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn expr(@"#self": UnaryExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 1, @"#self".@"#ref");
        }

        pub fn operator_kind(@"#self": UnaryExpr) u16 {
            return flatbuffers.decodeScalarField(u16, 2, @"#self".@"#ref", 0);
        }

        pub fn operator_pos(@"#self": UnaryExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 3, @"#self".@"#ref");
        }
    };

    pub const VArrayType = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[103];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.TypeBase = null,
            varrayPos: ?ASTFormat.Position = null,
            leftAnglePos: ?ASTFormat.Position = null,
            typeArgument: ?ASTFormat.Type = null,
            constantType: ?ASTFormat.Type = null,
            rightAnglePos: ?ASTFormat.Position = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": VArrayType) ?ASTFormat.TypeBase {
            return flatbuffers.decodeTableField(ASTFormat.TypeBase, 0, @"#self".@"#ref");
        }

        pub fn varrayPos(@"#self": VArrayType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn leftAnglePos(@"#self": VArrayType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn typeArgument(@"#self": VArrayType) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 3, @"#self".@"#ref");
        }

        pub fn constantType(@"#self": VArrayType) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 4, @"#self".@"#ref");
        }

        pub fn rightAnglePos(@"#self": VArrayType) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }
    };

    pub const VarDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[104];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            type: ?ASTFormat.Type = null,
            colon_pos: ?ASTFormat.Position = null,
            initializer: ?ASTFormat.Expr = null,
            assign_pos: ?ASTFormat.Position = null,
            is_var: bool = false,
            isEnumConstruct: bool = false,
            emptyKeyword: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": VarDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": VarDecl) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": VarDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn initializer(@"#self": VarDecl) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn assign_pos(@"#self": VarDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn is_var(@"#self": VarDecl) bool {
            return flatbuffers.decodeScalarField(bool, 5, @"#self".@"#ref", false);
        }

        pub fn isEnumConstruct(@"#self": VarDecl) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }

        pub fn emptyKeyword(@"#self": VarDecl) bool {
            return flatbuffers.decodeScalarField(bool, 7, @"#self".@"#ref", false);
        }
    };

    pub const VarOrEnumPattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[105];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            identifier: ?[]const u8 = null,
            pattern: ?ASTFormat.Pattern = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": VarOrEnumPattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn identifier(@"#self": VarOrEnumPattern) ?flatbuffers.String {
            return flatbuffers.decodeStringField(1, @"#self".@"#ref");
        }

        pub fn pattern(@"#self": VarOrEnumPattern) ?ASTFormat.Pattern {
            return flatbuffers.decodeTableField(ASTFormat.Pattern, 2, @"#self".@"#ref");
        }
    };

    pub const VarPattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[106];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            var_decl: ?ASTFormat.VarDecl = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": VarPattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn var_decl(@"#self": VarPattern) ?ASTFormat.VarDecl {
            return flatbuffers.decodeTableField(ASTFormat.VarDecl, 1, @"#self".@"#ref");
        }
    };

    pub const VarWithPatternDecl = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[107];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.DeclBase = null,
            type: ?ASTFormat.Type = null,
            colon_pos: ?ASTFormat.Position = null,
            initializer: ?ASTFormat.Expr = null,
            pattern: ?ASTFormat.Pattern = null,
            assign_pos: ?ASTFormat.Position = null,
            is_var: bool = false,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": VarWithPatternDecl) ?ASTFormat.DeclBase {
            return flatbuffers.decodeTableField(ASTFormat.DeclBase, 0, @"#self".@"#ref");
        }

        pub fn @"type"(@"#self": VarWithPatternDecl) ?ASTFormat.Type {
            return flatbuffers.decodeTableField(ASTFormat.Type, 1, @"#self".@"#ref");
        }

        pub fn colon_pos(@"#self": VarWithPatternDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn initializer(@"#self": VarWithPatternDecl) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn pattern(@"#self": VarWithPatternDecl) ?ASTFormat.Pattern {
            return flatbuffers.decodeTableField(ASTFormat.Pattern, 4, @"#self".@"#ref");
        }

        pub fn assign_pos(@"#self": VarWithPatternDecl) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 5, @"#self".@"#ref");
        }

        pub fn is_var(@"#self": VarWithPatternDecl) bool {
            return flatbuffers.decodeScalarField(bool, 6, @"#self".@"#ref", false);
        }
    };

    pub const WhileExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[108];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
            while_pos: ?ASTFormat.Position = null,
            left_paren_pos: ?ASTFormat.Position = null,
            cond_expr: ?ASTFormat.Expr = null,
            right_paren_pos: ?ASTFormat.Position = null,
            body: ?ASTFormat.Block = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": WhileExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }

        pub fn while_pos(@"#self": WhileExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 1, @"#self".@"#ref");
        }

        pub fn left_paren_pos(@"#self": WhileExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 2, @"#self".@"#ref");
        }

        pub fn cond_expr(@"#self": WhileExpr) ?ASTFormat.Expr {
            return flatbuffers.decodeTableField(ASTFormat.Expr, 3, @"#self".@"#ref");
        }

        pub fn right_paren_pos(@"#self": WhileExpr) ?ASTFormat.Position {
            return flatbuffers.decodeStructField(ASTFormat.Position, 4, @"#self".@"#ref");
        }

        pub fn body(@"#self": WhileExpr) ?ASTFormat.Block {
            return flatbuffers.decodeTableField(ASTFormat.Block, 5, @"#self".@"#ref");
        }
    };

    pub const WildcardExpr = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[109];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": WildcardExpr) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }
    };

    pub const WildcardPattern = struct {
        pub const @"#kind" = flatbuffers.Kind.Table;
        pub const @"#root" = &@"#schema";
        pub const @"#type" = &@"#schema".tables[110];
        pub const @"#constructor" = struct {
            base: ?ASTFormat.NodeBase = null,
        };

        @"#ref": flatbuffers.Ref,

        pub fn base(@"#self": WildcardPattern) ?ASTFormat.NodeBase {
            return flatbuffers.decodeTableField(ASTFormat.NodeBase, 0, @"#self".@"#ref");
        }
    };
};

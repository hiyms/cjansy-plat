// `macro-rt` 产物的独立校验与结构打印。
//
// 用法：`astverify verify <buffer>` 用 flatbuffers 官方 verifier 校验；失败时打印崩溃点调用链。
//      `astverify dump <buffer>` 按 schema 打印从根到叶的主要链路；首行给出根 `ast_kind`
//      与 `root_type` 名称，供 `ast_verify.sh` 断言。
//
// 缓冲区布局与 `NodeWriter::ExportNode` 一致：前 4 字节为总长度，其后是 flatbuffer 主体。

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <vector>
#include <execinfo.h>
#include <csignal>

#include "StdAstFormat_generated.h"

namespace {

std::vector<uint8_t> readFile(const char* path)
{
    FILE* f = std::fopen(path, "rb");
    if (f == nullptr) {
        std::fprintf(stderr, "无法打开 %s\n", path);
        std::exit(2);
    }
    std::fseek(f, 0, SEEK_END);
    const long len = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> buf(static_cast<size_t>(len));
    if (std::fread(buf.data(), 1, buf.size(), f) != buf.size()) {
        std::fprintf(stderr, "读取 %s 失败\n", path);
        std::exit(2);
    }
    std::fclose(f);
    return buf;
}

void onAbort(int)
{
    void* frames[32];
    const int count = backtrace(frames, 32);
    std::fprintf(stderr, "校验断言失败，调用链：\n");
    char** names = backtrace_symbols(frames, count);
    for (int i = 0; i < count && names != nullptr; i++) {
        std::fprintf(stderr, "  %s\n", names[i]);
    }
    std::fflush(stderr);
    std::_Exit(1);
}

// 打印一张表的位置、vtable 与各槽位偏移，用于对照 schema 判断字段类型是否写错。
void dumpTable(const flatbuffers::Table* t, const char* name, const uint8_t* body)
{
    const auto* raw = reinterpret_cast<const uint8_t*>(t);
    const auto pos = static_cast<long>(raw - body);
    const auto soff = flatbuffers::ReadScalar<flatbuffers::soffset_t>(raw);
    const auto* vtable = raw - soff;
    const auto vtsize = flatbuffers::ReadScalar<flatbuffers::voffset_t>(vtable);
    const auto objsize = flatbuffers::ReadScalar<flatbuffers::voffset_t>(vtable + 2);
    std::printf("%s pos=%ld vtable=%ld vtsize=%u objsize=%u slots=", name, pos,
        static_cast<long>(vtable - body), vtsize, objsize);
    for (flatbuffers::voffset_t i = 4; i < vtsize; i = static_cast<flatbuffers::voffset_t>(i + 2)) {
        std::printf("%u ", flatbuffers::ReadScalar<flatbuffers::voffset_t>(vtable + i));
    }
    std::printf("\n");
}

void dumpBlock(const ASTFormat::Block* block, const uint8_t* body)
{
    dumpTable(reinterpret_cast<const flatbuffers::Table*>(block), "Block", body);
    const auto* left = block->left_curl_pos();
    const auto* right = block->right_curl_pos();
    std::printf("  block left_curl=%s right_curl=%s body_count=%u\n",
        left != nullptr && (reinterpret_cast<uintptr_t>(left) % 4 == 0) ? "ok" : "broken",
        right != nullptr && (reinterpret_cast<uintptr_t>(right) % 4 == 0) ? "ok" : "broken",
        block->body() != nullptr ? block->body()->size() : 0);
}

void dumpFuncBody(const ASTFormat::FuncBody* funcBody, const uint8_t* body)
{
    dumpTable(reinterpret_cast<const flatbuffers::Table*>(funcBody), "FuncBody", body);
    if (funcBody->param_list() != nullptr) {
        dumpTable(reinterpret_cast<const flatbuffers::Table*>(funcBody->param_list()), "  ParamList", body);
        const auto* params = funcBody->param_list()->params();
        std::printf("  params=%u\n", params != nullptr ? params->size() : 0);
        if (params != nullptr) {
            for (auto param : *params) {
                dumpTable(reinterpret_cast<const flatbuffers::Table*>(param), "    Param", body);
                const auto* varDecl = param->base();
                std::printf("      param base=%p\n", (const void*)varDecl);
                if (varDecl != nullptr) {
                    dumpTable(reinterpret_cast<const flatbuffers::Table*>(varDecl), "      VarDecl", body);
                    std::printf("      var name=%s\n",
                        varDecl->base() != nullptr && varDecl->base()->identifier() != nullptr
                            ? varDecl->base()->identifier()->c_str()
                            : "(null)");
                }
            }
        }
    }
    std::printf("  has_body=%d\n", static_cast<int>(funcBody->has_body()));
    if (funcBody->body() != nullptr) {
        dumpBlock(funcBody->body(), body);
    }
}

void dumpDecl(const ASTFormat::Decl* decl, const uint8_t* body, int depth);

void dumpClassBody(const ASTFormat::ClassBody* classBody, const uint8_t* body, int depth)
{
    dumpTable(reinterpret_cast<const flatbuffers::Table*>(classBody), "ClassBody", body);
    const auto* decls = classBody->decls();
    std::printf("  decls=%u\n", decls != nullptr ? decls->size() : 0);
    if (decls != nullptr) {
        for (auto inner : *decls) {
            dumpDecl(inner, body, depth + 1);
        }
    }
}

void dumpDecl(const ASTFormat::Decl* decl, const uint8_t* body, int depth)
{
    const auto indent = std::string(static_cast<size_t>(depth) * 2, ' ');
    dumpTable(reinterpret_cast<const flatbuffers::Table*>(decl), (indent + "Decl").c_str(), body);
    switch (decl->decl_type()) {
        case ASTFormat::AnyDecl_CLASS_DECL: {
            const auto* cls = decl->decl_as_CLASS_DECL();
            dumpTable(reinterpret_cast<const flatbuffers::Table*>(cls), (indent + "ClassDecl").c_str(), body);
            if (cls->body() != nullptr) {
                dumpClassBody(cls->body(), body, depth + 1);
            }
            break;
        }
        case ASTFormat::AnyDecl_FUNC_DECL: {
            const auto* funcDecl = decl->decl_as_FUNC_DECL();
            dumpTable(reinterpret_cast<const flatbuffers::Table*>(funcDecl), (indent + "FuncDecl").c_str(), body);
            if (funcDecl->func_body() != nullptr) {
                dumpFuncBody(funcDecl->func_body(), body);
            }
            break;
        }
        case ASTFormat::AnyDecl_MAIN_DECL: {
            const auto* mainDecl = decl->decl_as_MAIN_DECL();
            dumpTable(reinterpret_cast<const flatbuffers::Table*>(mainDecl), (indent + "MainDecl").c_str(), body);
            if (mainDecl->func_body() != nullptr) {
                dumpFuncBody(mainDecl->func_body(), body);
            }
            break;
        }
        case ASTFormat::AnyDecl_PRIMARY_CTOR_DECL: {
            const auto* ctor = decl->decl_as_PRIMARY_CTOR_DECL();
            dumpTable(reinterpret_cast<const flatbuffers::Table*>(ctor), (indent + "PrimaryCtorDecl").c_str(), body);
            if (ctor->func_body() != nullptr) {
                dumpFuncBody(ctor->func_body(), body);
            }
            break;
        }
        case ASTFormat::AnyDecl_VAR_DECL: {
            const auto* varDecl = decl->decl_as_VAR_DECL();
            dumpTable(reinterpret_cast<const flatbuffers::Table*>(varDecl), (indent + "VarDecl").c_str(), body);
            break;
        }
        case ASTFormat::AnyDecl_ENUM_DECL: {
            const auto* enumDecl = decl->decl_as_ENUM_DECL();
            dumpTable(reinterpret_cast<const flatbuffers::Table*>(enumDecl), (indent + "EnumDecl").c_str(), body);
            break;
        }
        case ASTFormat::AnyDecl_MACRO_DECL: {
            const auto* macroDecl = decl->decl_as_MACRO_DECL();
            dumpTable(reinterpret_cast<const flatbuffers::Table*>(macroDecl), (indent + "MacroDecl").c_str(), body);
            if (macroDecl->func_body() != nullptr) {
                dumpFuncBody(macroDecl->func_body(), body);
            }
            break;
        }
        default:
            std::printf("%s  未覆盖的 Decl 标签 %d\n", indent.c_str(), static_cast<int>(decl->decl_type()));
            break;
    }
}

void dumpExpr(const ASTFormat::Expr* expr, const uint8_t* body, int depth)
{
    const auto indent = std::string(static_cast<size_t>(depth) * 2, ' ');
    dumpTable(reinterpret_cast<const flatbuffers::Table*>(expr), (indent + "Expr").c_str(), body);
    if (expr->expr_type() != ASTFormat::AnyExpr_BLOCK) {
        std::printf("%s  标签 %d\n", indent.c_str(), static_cast<int>(expr->expr_type()));
        return;
    }
    dumpBlock(expr->expr_as_BLOCK(), body);
}

} // namespace

int main(int argc, char** argv)
{
    if (argc < 3) {
        std::fprintf(stderr, "用法：astverify <verify|dump> <buffer>\n");
        return 2;
    }
    const auto buf = readFile(argv[2]);
    const uint8_t* body = buf.data() + 4;
    const size_t bodyLen = buf.size() - 4;

    if (std::strcmp(argv[1], "verify") == 0) {
        flatbuffers::Verifier::Options opts;
        opts.max_depth = 256;
        opts.assert = true;
        std::signal(SIGABRT, onAbort);
        flatbuffers::Verifier verifier(body, bodyLen, opts);
        const bool ok = ASTFormat::VerifyNodeBuffer(verifier);
        std::printf("verify=%d\n", ok ? 1 : 0);
        return ok ? 0 : 1;
    }

    if (std::strcmp(argv[1], "dump") == 0) {
        const auto* root = flatbuffers::GetRoot<ASTFormat::Node>(body);
        dumpTable(reinterpret_cast<const flatbuffers::Table*>(root), "Node", body);
        // 根 `ast_kind` 是字符串字段，`ast_verify.sh` 用它确认 dump 走到了根节点表。
        const auto* base = root->base();
        const auto* astKind = base != nullptr ? base->ast_kind() : nullptr;
        std::printf("ast_kind=%s\n", astKind != nullptr ? astKind->c_str() : "");
        std::printf("root_type=%s\n", ASTFormat::EnumNameAnyNode(root->root_type()));
        if (root->root_type() == ASTFormat::AnyNode_DECL && root->root_as_DECL() != nullptr) {
            dumpDecl(root->root_as_DECL(), body, 1);
        } else if (root->root_type() == ASTFormat::AnyNode_EXPR && root->root_as_EXPR() != nullptr) {
            dumpExpr(root->root_as_EXPR(), body, 1);
        }
        return 0;
    }

    std::fprintf(stderr, "未知命令 %s\n", argv[1]);
    return 2;
}

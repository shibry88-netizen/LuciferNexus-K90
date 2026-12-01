// 精简版 Zygisk API 头（只依赖 v1/v2/v4 都稳定的前三个字段）
// 不引入 Magisk 官方 zygisk.hpp 的原因：官方头随 AppSpecializeArgs 字段增删而变，
// 而本项目不需要读 args（改用 /proc/self/cmdline 判包名），保持 ABI 最小依赖更稳。
#pragma once

#include <jni.h>

namespace zygisk {

struct Api;
class ModuleBase;

// Api 前缀布局在 v1..v4 一致：version / impl / registerModule
struct Api {
    int version;
    void *impl;
    bool (*registerModule)(Api *, ModuleBase *);
};

// 虚表顺序必须与官方 ModuleBase 一致（onLoad → preApp → postApp → preServer → postServer）
class ModuleBase {
public:
    virtual void onLoad(Api *api, JNIEnv *env) {}
    virtual void preAppSpecialize(void *args) {}
    virtual void postAppSpecialize(const void *args) {}
    virtual void preServerSpecialize(void *args) {}
    virtual void postServerSpecialize(const void *args) {}
    virtual ~ModuleBase() = default;
};

} // namespace zygisk

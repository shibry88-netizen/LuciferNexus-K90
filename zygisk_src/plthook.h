// 极简 PLT/GOT hook：只做 aarch64 + Android linker 的常规布局，
// 目的是替换 libc 导出符号在其它 so 中的 PLT 跳转，不修改被 hook 函数本体。
#pragma once

#include <stddef.h>

struct PltHookEntry {
    const char *name;   // 符号名，如 "__system_property_get"
    void *repl;         // 替换函数
    void **backup;      // 输出：原函数指针（只写一次）
};

// 遍历当前已加载的所有 ELF，替换匹配符号的 GOT 槽位。
// 返回本次新挂上的槽位数（已挂过的不会重复计数）。
int plt_hook_apply(const PltHookEntry *entries, int n);

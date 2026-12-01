#include "plthook.h"

#include <elf.h>
#include <link.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define MAX_PATCHED 1024

static void *g_patched[MAX_PATCHED];
static int g_patched_n = 0;

static int already_patched(void *slot) {
    for (int i = 0; i < g_patched_n; i++) {
        if (g_patched[i] == slot) return 1;
    }
    return 0;
}

static void remember_patched(void *slot) {
    if (g_patched_n < MAX_PATCHED) g_patched[g_patched_n++] = slot;
}

// GOT 页在 RELRO 段时是只读的，写入前放开写权限。
// 写完不恢复只读：GOT 后续仍可能被 linker 写（lazy binding），保持可写更安全。
static int write_slot(void **slot, void *val) {
    uintptr_t addr = (uintptr_t)slot;
    size_t pg = (size_t)sysconf(_SC_PAGESIZE);
    if (pg == 0) pg = 4096;
    uintptr_t start = addr & ~(uintptr_t)(pg - 1);
    uintptr_t end = (addr + sizeof(void *) + pg - 1) & ~(uintptr_t)(pg - 1);
    if (mprotect((void *)start, end - start, PROT_READ | PROT_WRITE) != 0) return -1;
    *slot = val;
    return 0;
}

struct ScanCtx {
    const PltHookEntry *entries;
    int n;
    int hits;
};

static int scan_cb(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size;
    ScanCtx *ctx = (ScanCtx *)data;
    if (!info || !info->dlpi_phdr) return 0;

    uintptr_t base = (uintptr_t)info->dlpi_addr;
    const ElfW(Dyn) *dyn = nullptr;

    for (int i = 0; i < info->dlpi_phnum; i++) {
        if (info->dlpi_phdr[i].p_type == PT_DYNAMIC) {
            dyn = (const ElfW(Dyn) *)(base + info->dlpi_phdr[i].p_vaddr);
            break;
        }
    }
    if (!dyn) return 0;

    const ElfW(Sym) *symtab = nullptr;
    const char *strtab = nullptr;
    const ElfW(Rela) *jmprel = nullptr;
    size_t pltrelsz = 0;
    long pltrel = DT_RELA;

    for (const ElfW(Dyn) *d = dyn; d->d_tag != DT_NULL; d++) {
        switch (d->d_tag) {
            case DT_SYMTAB:  symtab = (const ElfW(Sym) *)(base + d->d_un.d_ptr); break;
            case DT_STRTAB:  strtab = (const char *)(base + d->d_un.d_ptr); break;
            case DT_JMPREL:  jmprel = (const ElfW(Rela) *)(base + d->d_un.d_ptr); break;
            case DT_PLTRELSZ: pltrelsz = (size_t)d->d_un.d_val; break;
            case DT_PLTREL:  pltrel = (long)d->d_un.d_val; break;
            default: break;
        }
    }

    // 只支持 RELA（aarch64 唯一形态）
    if (!symtab || !strtab || !jmprel || pltrelsz == 0) return 0;
    if (pltrel != DT_RELA) return 0;

    size_t cnt = pltrelsz / sizeof(ElfW(Rela));
    for (size_t i = 0; i < cnt; i++) {
        const ElfW(Rela) *r = &jmprel[i];
        unsigned type = (unsigned)ELF64_R_TYPE(r->r_info);
        if (type != R_AARCH64_JUMP_SLOT && type != R_AARCH64_GLOB_DAT) continue;

        size_t sidx = (size_t)ELF64_R_SYM(r->r_info);
        const char *name = strtab + symtab[sidx].st_name;
        if (!name || !*name) continue;

        for (int k = 0; k < ctx->n; k++) {
            if (strcmp(name, ctx->entries[k].name) != 0) continue;

            void **slot = (void **)(base + r->r_offset);
            if (already_patched(slot)) break;

            // 记录原函数（只记第一次，后续库共用同一实现）
            if (ctx->entries[k].backup && *ctx->entries[k].backup == nullptr) {
                *ctx->entries[k].backup = *slot;
            }
            if (write_slot(slot, ctx->entries[k].repl) == 0) {
                remember_patched(slot);
                ctx->hits++;
            }
            break;
        }
    }
    return 0;
}

int plt_hook_apply(const PltHookEntry *entries, int n) {
    if (!entries || n <= 0) return 0;
    ScanCtx ctx{entries, n, 0};
    dl_iterate_phdr(scan_cb, &ctx);
    return ctx.hits;
}

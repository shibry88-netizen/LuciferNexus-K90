// LuciferNexus Zygisk 伴生模块：per-app 机型伪装
//
// 设计取舍：
//   1) 不读 AppSpecializeArgs（字段随 API 版本增删，ABI 易错），
//      改用 /proc/self/cmdline 判断进程名，只依赖 onLoad/registerModule。
//   2) 配置在 preAppSpecialize 读（此时子进程仍是 root，能读 /data/adb）；
//      生效在 postAppSpecialize（此时已降权，但数据已在内存里）。
//   3) 双层改写：native 层 hook __system_property_get / read_callback，
//      Java 层反射写 android.os.Build 的静态字段（Build.* 在 zygote 预热时
//      已固化，只改属性对已 fork 的进程无效，必须两层都动）。
//   4) 只对白名单包名生效，其它进程完全不受影响。

#include <android/log.h>
#include <jni.h>
#include <pthread.h>
#include <sys/system_properties.h>
#include <unistd.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "plthook.h"
#include "zygisk.hpp"

#define LOG_TAG "LuciferNexus"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)

#define CONF_PATH "/data/adb/LuciferNexus/config/spoof_app.conf"
#define MAX_PKGS 16
#define MAX_PROPS 64

struct PropPair {
    char name[96];
    char value[256];
};

static PropPair g_props[MAX_PROPS];
static int g_props_n = 0;
static char g_pkgs[MAX_PKGS][128];
static int g_pkgs_n = 0;
static int g_enabled = 0;

static int (*g_orig_get)(const char *, char *) = nullptr;
static void (*g_orig_read_cb)(const prop_info *,
                              void (*)(void *, const char *, const char *, uint32_t),
                              void *) = nullptr;

static const char *lookup_override(const char *name) {
    if (!name) return nullptr;
    for (int i = 0; i < g_props_n; i++) {
        if (strcmp(name, g_props[i].name) == 0) return g_props[i].value;
    }
    return nullptr;
}

static int my_get(const char *name, char *value) {
    const char *ov = lookup_override(name);
    if (ov) {
        size_t n = strlen(ov);
        memcpy(value, ov, n + 1);
        return (int)n;
    }
    return g_orig_get ? g_orig_get(name, value) : 0;
}

struct CbCtx {
    void (*cb)(void *, const char *, const char *, uint32_t);
    void *cookie;
};

static void cb_trampoline(void *c, const char *name, const char *value, uint32_t serial) {
    CbCtx *x = (CbCtx *)c;
    const char *ov = lookup_override(name);
    x->cb(x->cookie, name, ov ? ov : value, serial);
}

static void my_read_cb(const prop_info *pi,
                       void (*cb)(void *, const char *, const char *, uint32_t),
                       void *cookie) {
    if (!g_orig_read_cb) return;
    CbCtx x{cb, cookie};
    g_orig_read_cb(pi, cb_trampoline, &x);
}

static PltHookEntry g_entries[] = {
    {"__system_property_get", (void *)my_get, (void **)&g_orig_get},
    {"__system_property_read_callback", (void *)my_read_cb, (void **)&g_orig_read_cb},
};

// ── 配置 ────────────────────────────────────────────────────
static int load_config() {
    g_props_n = 0;
    g_pkgs_n = 0;
    g_enabled = 0;

    FILE *f = fopen(CONF_PATH, "re");
    if (!f) return 0;

    char line[512];
    while (fgets(line, sizeof(line), f)) {
        size_t n = strlen(line);
        while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
        if (!n || line[0] == '#') continue;

        if (strncmp(line, "enabled=", 8) == 0) {
            g_enabled = atoi(line + 8);
        } else if (strncmp(line, "pkg=", 4) == 0 && g_pkgs_n < MAX_PKGS) {
            snprintf(g_pkgs[g_pkgs_n], sizeof(g_pkgs[0]), "%s", line + 4);
            if (g_pkgs[g_pkgs_n][0]) g_pkgs_n++;
        } else if (strncmp(line, "prop=", 5) == 0 && g_props_n < MAX_PROPS) {
            const char *kv = line + 5;
            const char *eq = strchr(kv, '=');
            if (!eq) continue;
            size_t nl = (size_t)(eq - kv);
            if (nl == 0 || nl >= sizeof(g_props[0].name)) continue;
            memcpy(g_props[g_props_n].name, kv, nl);
            g_props[g_props_n].name[nl] = 0;
            snprintf(g_props[g_props_n].value, sizeof(g_props[0].value), "%s", eq + 1);
            g_props_n++;
        }
    }
    fclose(f);
    return (g_enabled && g_props_n > 0) ? 1 : 0;
}

static const char *self_cmdline() {
    static char buf[256];
    int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return nullptr;
    ssize_t r = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (r <= 0) return nullptr;
    buf[r] = 0;
    return buf;   // cmdline 以 \0 分隔，首个字符串天然截断
}

static int match_pkg(const char *name) {
    if (!name || !*name) return 0;
    for (int i = 0; i < g_pkgs_n; i++) {
        size_t n = strlen(g_pkgs[i]);
        if (n == 0) continue;
        if (strncmp(name, g_pkgs[i], n) == 0 && (name[n] == 0 || name[n] == ':')) return 1;
    }
    return 0;
}

// ── Java 层 Build 字段 ─────────────────────────────────────
struct FieldMap {
    const char *prop;
    const char *field;
};

static const FieldMap kFieldMap[] = {
    {"ro.product.model", "MODEL"},
    {"ro.product.device", "DEVICE"},
    {"ro.product.brand", "BRAND"},
    {"ro.product.manufacturer", "MANUFACTURER"},
    {"ro.product.name", "PRODUCT"},
    {"ro.build.fingerprint", "FINGERPRINT"},
};
static const int kFieldMapN = (int)(sizeof(kFieldMap) / sizeof(kFieldMap[0]));

static void patch_build(JNIEnv *env) {
    if (!env) return;
    jclass cls = env->FindClass("android/os/Build");
    if (!cls) {
        env->ExceptionClear();
        return;
    }

    int hit = 0;
    for (int i = 0; i < kFieldMapN; i++) {
        const char *v = lookup_override(kFieldMap[i].prop);
        if (!v || !*v) continue;

        jfieldID fid = env->GetStaticFieldID(cls, kFieldMap[i].field, "Ljava/lang/String;");
        if (!fid) {
            env->ExceptionClear();
            continue;
        }
        jstring js = env->NewStringUTF(v);
        if (!js) {
            env->ExceptionClear();
            continue;
        }
        env->SetStaticObjectField(cls, fid, js);
        env->DeleteLocalRef(js);
        if (env->ExceptionCheck()) {
            env->ExceptionClear();
            continue;
        }
        hit++;
    }
    env->DeleteLocalRef(cls);
    LOGI("build fields patched: %d", hit);
}

// ── 安装 ────────────────────────────────────────────────────
static void install_hooks() {
    if (!g_orig_get) {
        g_orig_get = (int (*)(const char *, char *))dlsym(RTLD_DEFAULT, "__system_property_get");
    }
    if (!g_orig_read_cb) {
        g_orig_read_cb = (void (*)(const prop_info *,
                                   void (*)(void *, const char *, const char *, uint32_t),
                                   void *))dlsym(RTLD_DEFAULT, "__system_property_read_callback");
    }
    int n = plt_hook_apply(g_entries, (int)(sizeof(g_entries) / sizeof(g_entries[0])));
    LOGI("plt hooks: %d", n);
}

// 游戏引擎（UE/Unity）的 so 在进程启动后才 dlopen，
// 首次遍历拿不到，用短周期补扫把新库的 GOT 也挂上。
static void *rescan_thread(void *) {
    for (int i = 0; i < 40; i++) {
        usleep(250 * 1000);
        plt_hook_apply(g_entries, (int)(sizeof(g_entries) / sizeof(g_entries[0])));
    }
    return nullptr;
}

class NexusModule : public zygisk::ModuleBase {
public:
    void onLoad(zygisk::Api *api, JNIEnv *env) override {
        (void)api;
        this->env_ = env;
    }

    void preAppSpecialize(void *args) override {
        (void)args;
        load_config();   // 此时仍是 root，能读 /data/adb
    }

    void postAppSpecialize(const void *args) override {
        (void)args;
        if (!g_enabled || g_props_n == 0 || g_pkgs_n == 0) return;

        const char *name = self_cmdline();
        if (!match_pkg(name)) return;

        LOGI("per-app spoof on: %s (%d props)", name, g_props_n);
        install_hooks();
        patch_build(env_);

        pthread_t t;
        if (pthread_create(&t, nullptr, rescan_thread, nullptr) == 0) {
            pthread_detach(t);
        }
    }

private:
    JNIEnv *env_ = nullptr;
};

// 用静态对象而不是 new：避免链接 libc++（zygote 里多一份运行时不划算）
static NexusModule g_module;

extern "C" __attribute__((visibility("default"))) void *zygisk_module_entry(void *api, void *env) {
    (void)env;
    auto *a = static_cast<zygisk::Api *>(api);
    if (!a || !a->registerModule) return nullptr;
    a->registerModule(a, &g_module);
    return nullptr;
}

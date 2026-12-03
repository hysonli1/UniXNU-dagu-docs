/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/*
 * gpu-user-test.c — A650 (Adreno 650 / SM8250「dagu」) 用户态验收程序
 *
 * 目的：从**用户态**把内核已经真机验证过的 user client 面走一遍，证明
 *   IOServiceOpen -> Query -> GetDeviceInfo -> BoAlloc -> BoCpuMap
 *   -> IOConnectMapMemory64 -> Submit(CP_MEM_WRITE) -> WaitFence -> 读回 magic
 * 这条链在用户态可用，而不是只有内核内自测（SelfTestSubmitPath）能过。
 *
 * 线 ABI 的唯一来源（只读，不修改）：
 *   UniXNU-dagu/package/Gpu/service/A650Abi.h            16 个方法 + 定长记录，version 2
 *   UniXNU-dagu/package/Gpu/service/A650Accelerator.cpp  服务发布（NativeAdrenoGpu）与各方法实现
 * 调用顺序参考（内核内自测，真机可用，不直接复用）：
 *   refs/other/SM8250_UniXNU-tb371fc/drivers/AdrenoMetal/NativeAdrenoUserTest.h
 *
 * 本文件**逐字段**镜像 A650Abi.h 的记录，不直接 include 内核头：A650Abi.h 是 C++
 * （namespace dagu_gpu::abi）且带内核树的 include 路径，用户态 C 程序编不进去。
 * 尺寸与关键偏移由 static_assert 钉死，另由 abi-crosscheck.cpp 对真头文件再校验；
 * 内核侧记录改动时这里会先编译失败，而不是悄悄错位。
 *
 * 构建/运行见同目录 build.sh 与 README.md。
 */

#include <assert.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <mach/mach_time.h>

/* C11 的 static_assert 是 <assert.h> 里的宏；C++/C23 里它是关键字。 */
#if !defined(__cplusplus) && !defined(static_assert)
#define static_assert(cond, msg) _Static_assert(cond, msg)
#endif

/* ====================================================================== */
/* 1. 线 ABI 常量 —— 编号与 A650Abi.h 的 enum 一一对应（不可重排）          */
/* ====================================================================== */

enum {
    kAbiVersion     = 2,        /* A650Abi.h:16  kVersion = 2                     */
    kMaxBuffers     = 128,      /* A650Abi.h:17  kMaxBuffers = 128（一帧 IB 上限） */

    /* 方法号：A650Abi.h:25-40。已实现的在 A650Accelerator.cpp:119-224。 */
    kMethodQuery         = 1,
    kMethodBoAlloc       = 2,
    kMethodBoMap         = 3,   /* 未实现（返回 kIOReturnUnsupported）          */
    kMethodBoFree        = 4,
    kMethodSubmit        = 5,
    kMethodWaitFence     = 6,
    kMethodGetTimestamp  = 7,   /* 未实现                                        */
    kMethodGetStatus     = 8,   /* 未实现                                        */
    kMethodSetMetadata   = 9,   /* 未实现                                        */
    kMethodGetMetadata   = 10,  /* 未实现                                        */
    kMethodCreateQueue   = 11,  /* 未实现                                        */
    kMethodCloseQueue    = 12,  /* 未实现                                        */
    kMethodBoCpuMap      = 13,
    kMethodBoCpuUnmap    = 14,
    kMethodGetDeviceInfo = 15,
    kMethodBoImport      = 16,  /* 未实现                                        */
};

/*
 * 0x4147 == 'AG'：A650Abi.h:45 `enum : UINT32 { kPluginOpenType = 0x4147 };`
 * 同文件 43-44 行注释：Apple 的 Adreno/Metal 插件用 'AG' 打开，驱动据此区分客户端。
 * 注意 A650Accelerator.cpp:52-58：type 只被**记录**，不决定是否接受打开。
 */
#define kA650OpenTypePlugin 0x4147u

/*
 * PM4 type-7 头基址 0x70000000：A650Accelerator.cpp:330
 *     constexpr UINT32 kMemWriteHdr = 0x70000000u | 3u | (1u << 15) | (0x3du << 16);
 * 同文件 362 行的通用构造也是 `0x70000000u | count | (opcode << 16)`。
 * （BO 窗口基址 A650BoArena.h:34 恰好也是 0x70000000，纯属数值巧合，语义无关。）
 */
#define kPm4Type7Base       0x70000000u

/*
 * CP_MEM_WRITE 的 opcode 0x3d：A650Accelerator.cpp:301 `kCpMemWrite = 0x3du`。
 * 该包布局 = 头 + 目标 GPU VA 低 32 位 + 高 32 位 + 1 个数据 dword（count=3）。
 */
#define kCpMemWriteOpcode   0x3du

/*
 * magic 0xCAFEF00D：A650Accelerator.cpp:300 `kMagic = 0xCAFEF00Du`。
 * 内核内自测已经真机验证过它会被 CP 写进结果 BO（同文件 291-406）。
 */
#define kTestMagic          0xCAFEF00Du

/* 哨兵值：本程序自选，内核侧没有对应常量（用来证明「只写了 1 个 dword」）。 */
#define kSentinelDword      0xDEADBEEFu

/* 本程序写入 IB 的命令长度：4 dwords = 16 字节（不是整个 4 KiB BO）。 */
#define kIbBytes            16u

/* 单个 BO 默认 4 KiB；A650Abi.h:18 允到 256 MiB。 */
#define kDefaultBoBytes     4096u

/* ====================================================================== */
/* 2. 线 ABI 记录 —— 逐字段镜像 A650Abi.h:47-125                           */
/*    字段顺序、宽度、对齐必须与内核 __builtin_memcpy 的那份完全一致。       */
/* ====================================================================== */

/* A650Abi.h:47-53 */
struct abi_params {
    uint32_t abi_version;
    uint32_t input_bits;        /* GPU VA 位宽 */
    uint32_t output_bits;       /* 物理地址位宽 */
    uint32_t flags;
    uint64_t max_bo_bytes;
};

/* A650Abi.h:58-62 */
struct abi_bo_alloc {
    uint32_t size;
    uint32_t flags;             /* 保留，必须为 0（A650Accelerator.cpp:136） */
    uint64_t alignment;         /* 0 = 默认 16 KiB */
};

/* A650Abi.h:63-68 */
struct abi_bo_alloc_reply {
    uint32_t token;             /* >= 1 */
    uint32_t reserved;
    uint64_t gpu_va;
    uint64_t bytes;
};

/* A650Abi.h:69-72 */
struct abi_bo_free {
    uint32_t token;
    uint32_t reserved;
};

/* A650Abi.h:76-79 */
struct abi_bo_cpu_map {
    uint32_t token;             /* BO token */
    uint32_t flags;
};

/* A650Abi.h:80-84 */
struct abi_bo_cpu_map_reply {
    uint32_t map_token;         /* 交给 IOConnectMapMemory64 作为 type */
    uint32_t bytes;
    uint64_t gpu_va;
};

/* A650Abi.h:85-90 */
struct abi_bo_cpu_unmap {
    uint32_t token;
    uint32_t map_token;
    uint32_t flags;
    uint32_t reserved;
};

/* A650Abi.h:93-97 */
struct abi_submit_buffer {
    uint64_t gpu_va;
    uint32_t bytes;             /* 必须 4 字节对齐 */
    uint32_t reserved;
};

/* A650Abi.h:98-104 */
struct abi_submit {
    uint32_t queue_id;          /* 内核只校验 <= 1（A650Accelerator.cpp:156） */
    uint32_t buffer_count;      /* <= kMaxBuffers */
    uint32_t fence_value;       /* 0 = 由驱动分配 */
    uint32_t reserved;
    struct abi_submit_buffer buffers[kMaxBuffers];
};

/* A650Abi.h:105-108 */
struct abi_submit_reply {
    uint32_t fence_value;
    uint32_t reserved;
};

/* A650Abi.h:111-114 */
struct abi_wait_fence {
    uint32_t fence_value;
    uint32_t timeout_ms;        /* 驱动当前忽略该字段（A650Accelerator.cpp:185） */
};

/* A650Abi.h:117-125 */
struct abi_device_info {
    uint32_t abi_version;
    uint32_t input_bits;
    uint32_t output_bits;
    uint32_t gpu_id;            /* A650Accelerator.cpp:450 = 0x06050000 | 0x650 */
    uint32_t gmem_size;
    uint32_t reserved;
    uint64_t max_bo_bytes;
};

/* --- 尺寸自检（内核侧 sizeof 的期望值；任何一条不成立即编译失败）--------- */
static_assert(sizeof(struct abi_params) == 24, "abi::Params must be 24 bytes");
static_assert(sizeof(struct abi_bo_alloc) == 16, "abi::BoAlloc must be 16 bytes");
static_assert(sizeof(struct abi_bo_alloc_reply) == 24, "abi::BoAllocReply must be 24 bytes");
static_assert(sizeof(struct abi_bo_free) == 8, "abi::BoFree must be 8 bytes");
static_assert(sizeof(struct abi_bo_cpu_map) == 8, "abi::BoCpuMap must be 8 bytes");
static_assert(sizeof(struct abi_bo_cpu_map_reply) == 16, "abi::BoCpuMapReply must be 16 bytes");
static_assert(sizeof(struct abi_bo_cpu_unmap) == 16, "abi::BoCpuUnmap must be 16 bytes");
static_assert(sizeof(struct abi_submit_buffer) == 16, "abi::SubmitBuffer must be 16 bytes");
static_assert(sizeof(struct abi_submit) == 2064, "abi::Submit must be 2064 bytes (16 + 128*16)");
static_assert(sizeof(struct abi_submit_reply) == 8, "abi::SubmitReply must be 8 bytes");
static_assert(sizeof(struct abi_wait_fence) == 8, "abi::WaitFence must be 8 bytes");
static_assert(sizeof(struct abi_device_info) == 32, "abi::DeviceInfo must be 32 bytes");

/* --- 关键偏移自检（防编译器插桩/字段顺序被改）--------------------------- */
static_assert(offsetof(struct abi_params, max_bo_bytes) == 16, "Params.max_bo_bytes");
static_assert(offsetof(struct abi_bo_alloc_reply, gpu_va) == 8, "BoAllocReply.gpu_va");
static_assert(offsetof(struct abi_bo_cpu_map_reply, gpu_va) == 8, "BoCpuMapReply.gpu_va");
static_assert(offsetof(struct abi_submit, buffers) == 16, "Submit.buffers");
static_assert(offsetof(struct abi_submit_buffer, bytes) == 8, "SubmitBuffer.bytes");
static_assert(offsetof(struct abi_device_info, max_bo_bytes) == 24, "DeviceInfo.max_bo_bytes");
static_assert(sizeof(((struct abi_submit *)0)->buffers) == 2048, "Submit.buffers[128]");

/* ====================================================================== */
/* 3. 小工具                                                               */
/* ====================================================================== */

static int g_pass;
static int g_fail;

static uint64_t now_ns(void)
{
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) {
        (void)mach_timebase_info(&tb);
    }
    return mach_absolute_time() * (uint64_t)tb.numer / (uint64_t)tb.denom;
}

/* 逐项打印 PASS/FAIL 与耗时。detail 可为 NULL。 */
static void report(bool ok, const char *name, uint64_t t0_ns, const char *fmt, ...)
{
    char detail[384];
    detail[0] = '\0';
    if (fmt != NULL) {
        va_list ap;
        va_start(ap, fmt);
        vsnprintf(detail, sizeof detail, fmt, ap);
        va_end(ap);
    }
    const double ms = (double)(now_ns() - t0_ns) / 1e6;
    if (ok) {
        g_pass++;
    } else {
        g_fail++;
    }
    printf("[%s] %-46s %9.2f ms  %s\n", ok ? "PASS" : "FAIL", name, ms, detail);
    fflush(stdout);
}

static const char *kr_name(kern_return_t kr)
{
    switch (kr) {
    case kIOReturnSuccess:      return "kIOReturnSuccess";
    case kIOReturnUnsupported:  return "kIOReturnUnsupported";
    case kIOReturnNotOpen:      return "kIOReturnNotOpen";
    case kIOReturnBadArgument:  return "kIOReturnBadArgument";
    case kIOReturnNoMemory:     return "kIOReturnNoMemory";
    case kIOReturnNotReady:     return "kIOReturnNotReady";
    case kIOReturnTimeout:      return "kIOReturnTimeout";
    case kIOReturnNotPermitted: return "kIOReturnNotPermitted";
    case kIOReturnNoDevice:     return "kIOReturnNoDevice";
    case kIOReturnNotFound:     return "kIOReturnNotFound";
    default:                    return "?";
    }
}

/* non-cacheable 映射 + 外部观察者（GPU）：写完 IB 后排空一次再提交。
 * 与内核侧 selftest 的 dsb sy（A650Accelerator.cpp:372-374）和参考实现的
 * `__asm__ volatile("dsb sy")` 同一用法。 */
static inline void cpu_gpu_barrier(void)
{
#if defined(__aarch64__)
    __asm__ __volatile__("dsb sy" ::: "memory");
#else
    __sync_synchronize();
#endif
}

/* 与 A650Accelerator.cpp:361-364 内联构造同一规则：count 在 bits[13:0]，
 * 两个 popcount 奇偶校验位分别是 bit15 / bit23。 */
static uint32_t pm4_type7_header(uint32_t count, uint32_t opcode)
{
    uint32_t hdr = kPm4Type7Base | (count & 0x3fffu) | (opcode << 16);
    if ((__builtin_popcount(count) & 1) == 0) {
        hdr |= (1u << 15);
    }
    if ((__builtin_popcount(opcode) & 1) == 0) {
        hdr |= (1u << 23);
    }
    return hdr;
}

/* ====================================================================== */
/* 4. 服务发现 / 打开                                                      */
/* ====================================================================== */

/*
 * 内核发布点：A650Accelerator.cpp:431 `setName("NativeAdrenoGpu")`，
 * 432 行把 IOClass 属性写成 "A650AcceleratorService"，455 行 registerService()。
 *
 * 因此按**注册名**匹配（IOServiceNameMatching）是主路径；按类名匹配要写真实类名
 * "A650AcceleratorService"。任务里提到的类名 "AGXAccelerator" 在本驱动里
 * **不是类**，只是 436 行的布尔属性（`setProperty("AGXAccelerator", kOSBooleanTrue)`），
 * 所以额外保留「属性匹配」与「类名匹配」两条兼容路径，命中时会打印是哪条路径。
 */
struct match_try {
    const char *kind;           /* "name" / "class" / "property" */
    const char *value;          /* 匹配值；property 模式为属性名 */
};

static const struct match_try kMatchTries[] = {
    { "name",     "NativeAdrenoGpu" },        /* 主路径：setName 的注册名 */
    { "class",    "A650AcceleratorService" }, /* 真实类名：setProperty("IOClass") */
    { "class",    "AGXAccelerator" },         /* 任务要求的别名；本内核中不存在同名类 */
    { "property", "AGXAccelerator" },         /* 退路：按布尔属性匹配 */
};

static io_service_t try_match(const struct match_try *m, int *found_count)
{
    CFMutableDictionaryRef dict = NULL;

    if (strcmp(m->kind, "name") == 0) {
        dict = IOServiceNameMatching(m->value);
    } else if (strcmp(m->kind, "class") == 0) {
        dict = IOServiceMatching(m->value);
    } else {
        /* 按属性匹配必须用 IOPropertyMatch 包一层（kIOPropertyMatchKey = "IOPropertyMatch"，
         * IOKitKeys.h:91）。直接把属性名塞进匹配字典时，内核会忽略不认识的键，
         * 等于匹配所有 IOService —— 本程序在 macOS 上实测会命中 503 个无关条目。 */
        CFMutableDictionaryRef props = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        dict = IOServiceMatching("IOService");
        if (props != NULL && dict != NULL) {
            CFDictionarySetValue(props, CFSTR("AGXAccelerator"), kCFBooleanTrue);
            CFDictionarySetValue(dict, CFSTR("IOPropertyMatch"), props);
        }
        if (props != NULL) {
            CFRelease(props);
        }
    }

    *found_count = 0;
    if (dict == NULL) {
        return 0;
    }

    /* IOServiceGetMatchingServices 消费 dict 的一次引用，成功失败都不再 CFRelease。 */
    io_iterator_t iter = 0;
    kern_return_t kr = IOServiceGetMatchingServices(MACH_PORT_NULL, dict, &iter);
    if (kr != KERN_SUCCESS || iter == 0) {
        return 0;
    }

    io_service_t first = IOIteratorNext(iter);
    io_service_t extra = 0;
    while ((extra = IOIteratorNext(iter)) != 0) {
        (*found_count)++;
        IOObjectRelease(extra);
    }
    IOObjectRelease(iter);
    if (first != 0) {
        (*found_count)++;
    }
    return first;
}

static io_service_t find_gpu_service(void)
{
    for (size_t i = 0; i < sizeof kMatchTries / sizeof kMatchTries[0]; i++) {
        int count = 0;
        uint64_t t0 = now_ns();
        io_service_t svc = try_match(&kMatchTries[i], &count);
        const double ms = (double)(now_ns() - t0) / 1e6;
        printf("      [match] %-8s %-24s -> %d service(s), first=%u  (%.2f ms)\n",
               kMatchTries[i].kind, kMatchTries[i].value, count, (unsigned)svc, ms);
        if (svc != 0) {
            if (strcmp(kMatchTries[i].value, "AGXAccelerator") == 0) {
                printf("      [warn]  命中的是兼容路径；本内核的类名是 A650AcceleratorService，"
                       "\"AGXAccelerator\" 只是属性（A650Accelerator.cpp:432/436）\n");
            }
            return svc;
        }
    }
    return 0;
}

/* 找不到服务时，把注册表里看着像 GPU 的条目列出来，省一次盲猜。 */
static void dump_gpu_related_services(void)
{
    printf("\n-- 注册表诊断（最多扫 4096 个 IOService）--\n");
    CFMutableDictionaryRef dict = IOServiceMatching("IOService");
    if (dict == NULL) {
        printf("   IOServiceMatching(\"IOService\") 失败\n");
        return;
    }
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, dict, &iter) != KERN_SUCCESS || iter == 0) {
        printf("   无法枚举 IOService\n");
        return;
    }

    unsigned scanned = 0;
    unsigned printed = 0;
    for (unsigned i = 0; i < 4096; i++) {
        io_service_t svc = IOIteratorNext(iter);
        if (svc == 0) {
            break;
        }
        scanned++;

        io_name_t name;
        memset(name, 0, sizeof name);
        (void)IORegistryEntryGetName(svc, name);

        char cls[128];
        snprintf(cls, sizeof cls, "%s", "?");
        CFStringRef cls_ref = IOObjectCopyClass(svc);
        if (cls_ref != NULL) {
            (void)CFStringGetCString(cls_ref, cls, sizeof cls, kCFStringEncodingUTF8);
            CFRelease(cls_ref);
        }

        if (strstr(name, "Adreno") != NULL || strstr(cls, "Adreno") != NULL ||
            strstr(name, "A650") != NULL || strstr(cls, "A650") != NULL ||
            strstr(name, "AGX") != NULL || strstr(cls, "AGX") != NULL ||
            strstr(cls, "Accelerator") != NULL) {
            printf("   name=%-28s class=%s\n", name, cls);
            printed++;
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    printf("   扫过 %u 个条目，其中 %u 个与 GPU 相关\n", scanned, printed);
    if (printed == 0) {
        printf("   一个都没有：先确认内核日志有 'publish: === published: NativeAdrenoGpu'\n");
    }
}

static void print_property(io_service_t svc, const char *key)
{
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (k == NULL) {
        return;
    }
    CFTypeRef v = IORegistryEntryCreateCFProperty(svc, k, kCFAllocatorDefault, 0);
    CFRelease(k);
    if (v == NULL) {
        printf("      property %-26s = <absent>\n", key);
        return;
    }
    if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        long long n = 0;
        (void)CFNumberGetValue((CFNumberRef)v, kCFNumberLongLongType, &n);
        printf("      property %-26s = %lld (0x%llx)\n", key, n, (unsigned long long)n);
    } else if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        printf("      property %-26s = %s\n", key,
               CFBooleanGetValue((CFBooleanRef)v) ? "true" : "false");
    } else if (CFGetTypeID(v) == CFStringGetTypeID()) {
        char buf[128];
        snprintf(buf, sizeof buf, "%s", "?");
        (void)CFStringGetCString((CFStringRef)v, buf, sizeof buf, kCFStringEncodingUTF8);
        printf("      property %-26s = \"%s\"\n", key, buf);
    } else {
        printf("      property %-26s = <非数字/布尔/字符串类型>\n", key);
    }
    CFRelease(v);
}

static void print_service_properties(io_service_t svc)
{
    /* 属性在 A650Accelerator.cpp:432-436 发布；用于在 open 之前判断 ABI 版本。 */
    print_property(svc, "NativeAdrenoAbiVersion");
    print_property(svc, "NativeAdrenoInputBits");
    print_property(svc, "NativeAdrenoOutputBits");
    print_property(svc, "AGXAccelerator");
    print_property(svc, "IOClass");
}

/* ====================================================================== */
/* 5. 客户端状态与逐步调用                                                 */
/* ====================================================================== */

struct client {
    io_service_t service;
    io_connect_t conn;

    bool ib_alloc;
    bool tgt_alloc;
    uint32_t ib_token;
    uint32_t tgt_token;
    uint64_t ib_gpu_va;
    uint64_t tgt_gpu_va;

    uint32_t ib_map_token;
    uint32_t tgt_map_token;

    bool ib_mapped;
    bool tgt_mapped;
    mach_vm_address_t ib_addr;
    mach_vm_address_t tgt_addr;
    mach_vm_size_t ib_len;
    mach_vm_size_t tgt_len;
};

struct options {
    uint32_t open_type;
    uint32_t timeout_ms;
    uint32_t bo_size;
};

static void usage(const char *argv0)
{
    printf("usage: %s [options]\n", argv0);
    printf("  --type=<hex>      IOServiceOpen 的 type，默认 0x4147 (A650Abi.h:45)\n");
    printf("  --timeout-ms=<n>  WaitFence.timeout_ms，默认 5000（驱动当前忽略，见 A650Accelerator.cpp:185）\n");
    printf("  --bo-size=<n>     BO 字节数，默认 4096（下限 4096，上限 1<<28）\n");
    printf("  -h, --help\n");
}

/* 返回值：0 = 继续，1 = 打印了用法（-h），-1 = 参数错误。 */
static int parse_options(struct options *opt, int argc, char **argv)
{
    opt->open_type = kA650OpenTypePlugin;
    opt->timeout_ms = 5000;
    opt->bo_size = kDefaultBoBytes;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "-h") == 0 || strcmp(a, "--help") == 0) {
            usage(argv[0]);
            return 1;
        } else if (strncmp(a, "--type=", 7) == 0) {
            opt->open_type = (uint32_t)strtoul(a + 7, NULL, 0);
        } else if (strncmp(a, "--timeout-ms=", 13) == 0) {
            opt->timeout_ms = (uint32_t)strtoul(a + 13, NULL, 0);
        } else if (strncmp(a, "--bo-size=", 10) == 0) {
            opt->bo_size = (uint32_t)strtoul(a + 10, NULL, 0);
        } else {
            fprintf(stderr, "unknown argument: %s\n", a);
            usage(argv[0]);
            return -1;
        }
    }
    if (opt->bo_size < 4096u) {
        opt->bo_size = 4096u;
    }
    if (opt->bo_size > (1u << 28)) {
        opt->bo_size = 1u << 28;
    }
    return 0;
}

static kern_return_t call_struct(io_connect_t conn, uint32_t selector,
                                 const void *in, size_t in_size,
                                 void *out, size_t *out_size)
{
    return IOConnectCallStructMethod(conn, selector, in, in_size, out, out_size);
}

static bool open_client(struct client *c, struct options *opt)
{
    /* 第一次用 ABI 约定的 'AG'(0x4147)；失败则用 type=0 再试一次并打印两个 IOReturn，
     * 方便区分「服务没起」与「newUserClient 拒绝」两类失败。 */
    uint64_t t0 = now_ns();
    kern_return_t kr = IOServiceOpen(c->service, mach_task_self(), opt->open_type, &c->conn);
    printf("      IOServiceOpen(type=0x%x) -> 0x%08x (%s)\n",
           opt->open_type, (unsigned)kr, kr_name(kr));

    if (kr != KERN_SUCCESS && opt->open_type != 0) {
        printf("      打开失败，按任务要求用 type=0 重试一次（type 只影响内核日志，"
               "不决定是否接受：A650Accelerator.cpp:52-58）\n");
        t0 = now_ns();
        kr = IOServiceOpen(c->service, mach_task_self(), 0, &c->conn);
        printf("      IOServiceOpen(type=0x0) -> 0x%08x (%s)\n", (unsigned)kr, kr_name(kr));
    }

    const bool ok = (kr == KERN_SUCCESS) && c->conn != 0;
    report(ok, "IOServiceOpen (AGXDeviceUserClient)", t0,
           "IOReturn=0x%08x (%s) conn=%u", (unsigned)kr, kr_name(kr), (unsigned)c->conn);
    return ok;
}

/* ---- BO 分配 ---------------------------------------------------------- */

static bool bo_alloc(struct client *c, uint32_t size, struct abi_bo_alloc_reply *out,
                     const char *label)
{
    struct abi_bo_alloc in;
    memset(&in, 0, sizeof in);
    in.size = size;
    in.flags = 0;           /* 必须 0（A650Accelerator.cpp:136） */
    in.alignment = 0;       /* 0 = 默认 16 KiB */

    memset(out, 0x5A, sizeof *out);   /* 非零填充：内核没写就能看出来 */
    size_t out_size = sizeof *out;
    uint64_t t0 = now_ns();
    kern_return_t kr = call_struct(c->conn, kMethodBoAlloc, &in, sizeof in, out, &out_size);

    /* GPU VA 必须落在 arena 的 BO 窗口内：A650BoArena.h:34-35
     * kBoWindowIova = 0x70000000, kBoWindowBytes = 0x8000000 (128 MiB)。 */
    const uint64_t window_lo = 0x70000000ull;
    const uint64_t window_hi = window_lo + 0x8000000ull;
    const bool in_window = out->gpu_va >= window_lo && out->gpu_va < window_hi;

    const bool ok = kr == kIOReturnSuccess && out->token >= 1u &&
                    out->bytes >= size && in_window;
    report(ok, label, t0,
           "IOReturn=0x%08x (%s) token=%u gpu_va=0x%llx bytes=%llu in_window=%s",
           (unsigned)kr, kr_name(kr), out->token,
           (unsigned long long)out->gpu_va, (unsigned long long)out->bytes,
           in_window ? "yes" : "NO");
    return ok;
}

/* ---- BoCpuMap + IOConnectMapMemory64 ---------------------------------- */

static bool bo_cpu_map(struct client *c, uint32_t bo_token, uint32_t *map_token_out,
                       uint32_t *bytes_out, uint64_t *gpu_va_out, const char *label)
{
    struct abi_bo_cpu_map in;
    memset(&in, 0, sizeof in);
    in.token = bo_token;

    struct abi_bo_cpu_map_reply out;
    memset(&out, 0x5A, sizeof out);
    size_t out_size = sizeof out;

    uint64_t t0 = now_ns();
    kern_return_t kr = call_struct(c->conn, kMethodBoCpuMap, &in, sizeof in, &out, &out_size);

    /* 驱动保证 BO token 与 map_token 1:1（A650Accelerator.cpp:199），
     * 后者就是 IOConnectMapMemory64 的 type（A650Abi.h:74-75 注释）。 */
    const bool ok = kr == kIOReturnSuccess && out.map_token == bo_token &&
                    out.bytes >= kDefaultBoBytes;
    report(ok, label, t0,
           "IOReturn=0x%08x (%s) bo_token=%u map_token=%u bytes=%u gpu_va=0x%llx",
           (unsigned)kr, kr_name(kr), bo_token, out.map_token, out.bytes,
           (unsigned long long)out.gpu_va);
    if (ok) {
        *map_token_out = out.map_token;
        *bytes_out = out.bytes;
        *gpu_va_out = out.gpu_va;
    }
    return ok;
}

static bool map_memory(struct client *c, uint32_t map_token, mach_vm_address_t *addr,
                       mach_vm_size_t *len, const char *label)
{
    /* kIOMapAnywhere = 0x00000001（IOKit/IOMapTypes.h:52）。
     * 缓存属性由驱动在 clientMemoryForType 里加（kIOMapInhibitCache）。 */
    mach_vm_address_t a = 0;
    mach_vm_size_t l = 0;
    uint64_t t0 = now_ns();
    kern_return_t kr = IOConnectMapMemory64(c->conn, map_token, mach_task_self(), &a, &l,
                                            kIOMapAnywhere);
    const bool ok = kr == KERN_SUCCESS && a != 0 && l >= kDefaultBoBytes;
    report(ok, label, t0, "kr=0x%08x (%s) addr=0x%llx len=0x%llx", (unsigned)kr, kr_name(kr),
           (unsigned long long)a, (unsigned long long)l);
    if (ok) {
        *addr = a;
        *len = l;
    }
    return ok;
}

/* ---- 清理 -------------------------------------------------------------- */

static void unmap_memory(struct client *c, uint32_t map_token, mach_vm_address_t addr,
                         bool *mapped, const char *label)
{
    if (!*mapped) {
        return;
    }
    uint64_t t0 = now_ns();
    kern_return_t kr = IOConnectUnmapMemory64(c->conn, map_token, mach_task_self(), addr);
    report(kr == KERN_SUCCESS, label, t0, "kr=0x%08x (%s) addr=0x%llx", (unsigned)kr,
           kr_name(kr), (unsigned long long)addr);
    if (kr == KERN_SUCCESS) {
        *mapped = false;
    }
}

static void bo_cpu_unmap(struct client *c, uint32_t token, uint32_t map_token, const char *label)
{
    if (map_token == 0) {
        return;
    }
    struct abi_bo_cpu_unmap in;
    memset(&in, 0, sizeof in);
    in.token = token;
    in.map_token = map_token;
    in.flags = 0;
    in.reserved = 0;

    uint64_t t0 = now_ns();
    kern_return_t kr = call_struct(c->conn, kMethodBoCpuUnmap, &in, sizeof in, NULL, NULL);
    /* 驱动只记日志；真正的 unmap 由 IOConnectUnmapMemory64 完成（A650Accelerator.cpp:207-217）。 */
    report(kr == kIOReturnSuccess, label, t0, "IOReturn=0x%08x (%s)", (unsigned)kr, kr_name(kr));
}

static void bo_free(struct client *c, uint32_t token, bool *allocated, const char *label)
{
    if (!*allocated) {
        return;
    }
    struct abi_bo_free in;
    memset(&in, 0, sizeof in);
    in.token = token;

    uint64_t t0 = now_ns();
    kern_return_t kr = call_struct(c->conn, kMethodBoFree, &in, sizeof in, NULL, NULL);
    report(kr == kIOReturnSuccess, label, t0, "IOReturn=0x%08x (%s)", (unsigned)kr, kr_name(kr));
    if (kr == kIOReturnSuccess) {
        *allocated = false;
    }
}

static void close_client(struct client *c)
{
    /* 顺序：先解除映射，再通知驱动，再释放 BO，最后关连接。
     * 反了的话用户 PTE 会越过 BoFree 存活（A650BoArena.h:46-50 的坑）。 */
    unmap_memory(c, c->tgt_map_token, c->tgt_addr, &c->tgt_mapped, "IOConnectUnmapMemory64 (target)");
    unmap_memory(c, c->ib_map_token, c->ib_addr, &c->ib_mapped, "IOConnectUnmapMemory64 (IB)");

    bo_cpu_unmap(c, c->tgt_token, c->tgt_map_token, "BoCpuUnmap (target) kMethodBoCpuUnmap=14");
    bo_cpu_unmap(c, c->ib_token, c->ib_map_token, "BoCpuUnmap (IB) kMethodBoCpuUnmap=14");

    bo_free(c, c->tgt_token, &c->tgt_alloc, "BoFree (target) kMethodBoFree=4");
    bo_free(c, c->ib_token, &c->ib_alloc, "BoFree (IB) kMethodBoFree=4");

    if (c->conn != 0) {
        uint64_t t0 = now_ns();
        kern_return_t kr = IOServiceClose(c->conn);
        report(kr == KERN_SUCCESS, "IOServiceClose", t0, "kr=0x%08x (%s)", (unsigned)kr,
               kr_name(kr));
        c->conn = 0;
    }
}

/* ====================================================================== */
/* 6. main                                                                */
/* ====================================================================== */

int main(int argc, char **argv)
{
    struct options opt;
    {
        const int pr = parse_options(&opt, argc, argv);
        if (pr != 0) {
            return (pr > 0) ? 0 : 2;
        }
    }

    struct client c;
    memset(&c, 0, sizeof c);

    printf("=== A650 user client acceptance test (ABI v%d) ===\n", kAbiVersion);
    printf("    service=NativeAdrenoGpu  open type=0x%x  'AG'=0x%x (A650Abi.h:45)\n",
           opt.open_type, (unsigned)'A' << 8 | (unsigned)'G');

    /* ---- 第 0 步：ABI 记录布局 + PM4 头自检（不需要设备）----------- */
    {
        uint64_t t0 = now_ns();
        report(true, "ABI layout self-check (static_assert)", t0,
               "Params=24 BoAlloc=16 BoAllocReply=24 Submit=%zu SubmitReply=8 WaitFence=8 DeviceInfo=32",
               sizeof(struct abi_submit));
    }
    {
        uint64_t t0 = now_ns();
        /* 任务给定写法：0x70000000 | 3 | (1<<15) | (0x3d<<16)，来源 A650Accelerator.cpp:330。 */
        const uint32_t expected = 0x70000000u | 3u | (1u << 15) | (0x3du << 16);
        const uint32_t built = pm4_type7_header(3u, kCpMemWriteOpcode);
        report(built == expected, "PM4 type-7 header (CP_MEM_WRITE count=3)", t0,
               "built=0x%08x want=0x%08x", built, expected);
    }

    /* ---- 第 1 步：找服务 ------------------------------------------- */
    {
        uint64_t t0 = now_ns();
        c.service = find_gpu_service();
        report(c.service != 0, "IOServiceGetMatchingServices (NativeAdrenoGpu)", t0,
               "service=%u", (unsigned)c.service);
        if (c.service == 0) {
            dump_gpu_related_services();
            printf("\nRESULT: FAIL（内核没发布服务，或匹配名不对）\n");
            return 1;
        }
        print_service_properties(c.service);
    }

    /* ---- 第 2 步：IOServiceOpen ------------------------------------ */
    if (!open_client(&c, &opt)) {
        printf("\nRESULT: FAIL（IOServiceOpen 失败；先看内核日志的 publish: 行）\n");
        IOObjectRelease(c.service);
        return 1;
    }

    /* ---- 第 3 步：Query -------------------------------------------- */
    {
        struct abi_params p;
        memset(&p, 0xAA, sizeof p);       /* 内核没写就会是 0xAAAAAAAA */
        size_t out_size = sizeof p;
        uint64_t t0 = now_ns();
        kern_return_t kr = call_struct(c.conn, kMethodQuery, NULL, 0, &p, &out_size);

        const bool ok = kr == kIOReturnSuccess && p.abi_version == kAbiVersion &&
                        p.input_bits == 32u && p.output_bits == 36u && p.max_bo_bytes > 0;
        report(ok, "Query (kMethodQuery=1)", t0,
               "IOReturn=0x%08x (%s) abi=%u in=%u out=%u flags=0x%x max_bo=0x%llx",
               (unsigned)kr, kr_name(kr), p.abi_version, p.input_bits, p.output_bits, p.flags,
               (unsigned long long)p.max_bo_bytes);
        if (!ok) {
            printf("\nRESULT: FAIL（Query 不匹配；ABI 版本/位宽与内核不一致）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
    }

    /* ---- 第 4 步：GetDeviceInfo ------------------------------------ */
    {
        struct abi_device_info info;
        memset(&info, 0xAA, sizeof info);
        size_t out_size = sizeof info;
        uint64_t t0 = now_ns();
        kern_return_t kr = call_struct(c.conn, kMethodGetDeviceInfo, NULL, 0, &info, &out_size);

        const bool ok = kr == kIOReturnSuccess && info.abi_version == kAbiVersion &&
                        info.gpu_id != 0 && info.input_bits == 32u && info.output_bits == 36u;
        report(ok, "GetDeviceInfo (kMethodGetDeviceInfo=15)", t0,
               "IOReturn=0x%08x (%s) abi=%u gpu_id=0x%08x gmem=%u max_bo=0x%llx",
               (unsigned)kr, kr_name(kr), info.abi_version, info.gpu_id, info.gmem_size,
               (unsigned long long)info.max_bo_bytes);
        if (!ok) {
            printf("\nRESULT: FAIL（GetDeviceInfo 失败/字段异常）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
    }

    /* ---- 第 5 步：分配两个 BO（IB / 结果区）------------------------ */
    {
        struct abi_bo_alloc_reply ib_bo;
        if (!bo_alloc(&c, opt.bo_size, &ib_bo, "BoAlloc #1 (IB, 4 KiB) kMethodBoAlloc=2")) {
            printf("\nRESULT: FAIL（IB 分配失败；看内核 bo/arena 日志）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        c.ib_alloc = true;
        c.ib_token = ib_bo.token;
        c.ib_gpu_va = ib_bo.gpu_va;
        printf("      BO#1: token=%u gpu_va=0x%llx bytes=%llu\n", c.ib_token,
               (unsigned long long)c.ib_gpu_va, (unsigned long long)ib_bo.bytes);

        struct abi_bo_alloc_reply tgt_bo;
        if (!bo_alloc(&c, opt.bo_size, &tgt_bo, "BoAlloc #2 (target, 4 KiB) kMethodBoAlloc=2")) {
            printf("\nRESULT: FAIL（结果 BO 分配失败）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        c.tgt_alloc = true;
        c.tgt_token = tgt_bo.token;
        c.tgt_gpu_va = tgt_bo.gpu_va;
        printf("      BO#2: token=%u gpu_va=0x%llx bytes=%llu\n", c.tgt_token,
               (unsigned long long)c.tgt_gpu_va, (unsigned long long)tgt_bo.bytes);

        if (c.ib_token == c.tgt_token || c.ib_gpu_va == c.tgt_gpu_va) {
            report(false, "BO token/VA uniqueness", now_ns(),
                   "两个 BO 撞了：token %u/%u gpu_va 0x%llx/0x%llx", c.ib_token, c.tgt_token,
                   (unsigned long long)c.ib_gpu_va, (unsigned long long)c.tgt_gpu_va);
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
    }

    /* ---- 第 6 步：BoCpuMap + IOConnectMapMemory64（两个 BO）-------- */
    {
        uint32_t bytes = 0;
        uint64_t gpu_va = 0;

        if (!bo_cpu_map(&c, c.ib_token, &c.ib_map_token, &bytes, &gpu_va,
                        "BoCpuMap (IB) kMethodBoCpuMap=13")) {
            printf("\nRESULT: FAIL（IB 的 BoCpuMap 失败）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        if (gpu_va != c.ib_gpu_va) {
            report(false, "BoCpuMap gpu_va == BoAlloc gpu_va (IB)", now_ns(),
                   "0x%llx != 0x%llx", (unsigned long long)gpu_va,
                   (unsigned long long)c.ib_gpu_va);
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        if (!map_memory(&c, c.ib_map_token, &c.ib_addr, &c.ib_len,
                        "IOConnectMapMemory64 (IB)")) {
            printf("\nRESULT: FAIL（IB 映射失败；看内核 clientMemoryForType 日志）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        c.ib_mapped = true;

        if (!bo_cpu_map(&c, c.tgt_token, &c.tgt_map_token, &bytes, &gpu_va,
                        "BoCpuMap (target) kMethodBoCpuMap=13")) {
            printf("\nRESULT: FAIL（结果 BO 的 BoCpuMap 失败）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        if (gpu_va != c.tgt_gpu_va) {
            report(false, "BoCpuMap gpu_va == BoAlloc gpu_va (target)", now_ns(),
                   "0x%llx != 0x%llx", (unsigned long long)gpu_va,
                   (unsigned long long)c.tgt_gpu_va);
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        if (!map_memory(&c, c.tgt_map_token, &c.tgt_addr, &c.tgt_len,
                        "IOConnectMapMemory64 (target)")) {
            printf("\nRESULT: FAIL（结果 BO 映射失败；看内核 clientMemoryForType 日志）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
        c.tgt_mapped = true;
    }

    /* ---- 第 7 步：写 IB（CP_MEM_WRITE），并读回验证 ----------------- */
    volatile uint32_t *ib = (volatile uint32_t *)(uintptr_t)c.ib_addr;
    volatile uint32_t *tgt = (volatile uint32_t *)(uintptr_t)c.tgt_addr;
    {
        uint64_t t0 = now_ns();

        /* 结果区先铺哨兵：证明「CP 只写了 1 个 dword」，而不是整页被冲掉。 */
        for (unsigned i = 0; i < 64; i++) {
            tgt[i] = kSentinelDword;
        }

        /* 头 = 0x70000000 | 3 | (1<<15) | (0x3d<<16)，逐项来源 A650Accelerator.cpp:330。
         * 0x70000000 = PM4 type-7；3 = 载荷 dwords（VA 低/高 + 1 个数据）；
         * 0x3d = CP_MEM_WRITE；bit15 = count 的偶校验位（popcount(3)=2 为偶，故置位）。 */
        const uint32_t hdr = kPm4Type7Base | 3u | (1u << 15) | (kCpMemWriteOpcode << 16);
        const uint32_t va_lo = (uint32_t)(c.tgt_gpu_va & 0xffffffffull);
        const uint32_t va_hi = (uint32_t)(c.tgt_gpu_va >> 32);

        ib[0] = hdr;
        ib[1] = va_lo;
        ib[2] = va_hi;
        ib[3] = kTestMagic;
        cpu_gpu_barrier();

        const bool ok = ib[0] == hdr && ib[1] == va_lo && ib[2] == va_hi &&
                        ib[3] == kTestMagic && tgt[0] == kSentinelDword;
        report(ok, "write IB (4 dwords) + CPU readback", t0,
               "ib=%08x %08x %08x %08x tgt[0]=%08x",
               ib[0], ib[1], ib[2], ib[3], tgt[0]);
        if (!ok) {
            printf("\nRESULT: FAIL（映射不可写或写入没落地）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
    }

    /* ---- 第 8 步：Submit（bytes 必须是实际 16 字节）----------------- */
    struct abi_submit_reply submit_reply;
    {
        struct abi_submit sub;
        memset(&sub, 0, sizeof sub);
        sub.queue_id = 0;         /* 内核只校验 <= 1，本路径不使用该字段 */
        sub.buffer_count = 1;
        sub.fence_value = 0;      /* 0 = 由驱动分配（A650Abi.h:99） */
        sub.buffers[0].gpu_va = c.ib_gpu_va;
        /* **必须是实际命令长度 4*4=16 字节**，不是整个 4 KiB BO。
         * 传 4096 会让 CP 执行完 4 个有效词后读到全 0 -> type-0 包 -> CP_OPCODE_ERROR。
         * 这条已踩过坑，见 A650Accelerator.cpp:375-379。 */
        sub.buffers[0].bytes = kIbBytes;
        sub.buffers[0].reserved = 0;

        memset(&submit_reply, 0x5A, sizeof submit_reply);
        size_t out_size = sizeof submit_reply;
        uint64_t t0 = now_ns();
        kern_return_t kr = call_struct(c.conn, kMethodSubmit, &sub, sizeof sub, &submit_reply,
                                       &out_size);

        const bool ok = kr == kIOReturnSuccess && submit_reply.fence_value != 0;
        report(ok, "Submit (kMethodSubmit=5, bytes=16)", t0,
               "IOReturn=0x%08x (%s) fence=%u ib_gpu_va=0x%llx bytes=%u",
               (unsigned)kr, kr_name(kr), submit_reply.fence_value,
               (unsigned long long)c.ib_gpu_va, kIbBytes);
        if (!ok) {
            printf("\nRESULT: FAIL（Submit 被拒；看内核 cp: ib[0] / ring submit 日志）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
    }

    /* ---- 第 9 步：WaitFence ---------------------------------------- */
    {
        struct abi_wait_fence wf;
        memset(&wf, 0, sizeof wf);
        wf.fence_value = submit_reply.fence_value;
        wf.timeout_ms = opt.timeout_ms;

        uint64_t t0 = now_ns();
        /* 无输出结构：驱动只读 structureInput（A650Accelerator.cpp:178-186）。 */
        kern_return_t kr = call_struct(c.conn, kMethodWaitFence, &wf, sizeof wf, NULL, NULL);
        report(kr == kIOReturnSuccess, "WaitFence (kMethodWaitFence=6)", t0,
               "IOReturn=0x%08x (%s) fence=%u timeout_ms=%u", (unsigned)kr, kr_name(kr),
               wf.fence_value, wf.timeout_ms);
        if (kr != kIOReturnSuccess) {
            printf("\nRESULT: FAIL（fence 没等到；看内核 cp 日志的 fence/not consumed）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
    }

    /* ---- 第 10 步：读回结果 BO，检查 magic -------------------------- */
    {
        uint64_t t0 = now_ns();
        cpu_gpu_barrier();

        /* fence 已经完成，理论上第一次读就该命中；留 200 ms 轮询兜底。 */
        int polls = 0;
        for (; polls <= 200; polls++) {
            if (tgt[0] == kTestMagic) {
                break;
            }
            usleep(1000);
        }

        const bool magic_ok = (tgt[0] == kTestMagic);
        const bool sentinel_ok = (tgt[1] == kSentinelDword);
        report(magic_ok && sentinel_ok, "read back target BO (CP_MEM_WRITE magic)", t0,
               "tgt[0]=0x%08x (want 0x%08x) tgt[1]=0x%08x (want 0x%08x) polls=%d",
               tgt[0], kTestMagic, tgt[1], kSentinelDword, polls);

        printf("      target BO 前 8 个 dword: %08x %08x %08x %08x %08x %08x %08x %08x\n",
               tgt[0], tgt[1], tgt[2], tgt[3], tgt[4], tgt[5], tgt[6], tgt[7]);

        if (!(magic_ok && sentinel_ok)) {
            printf("\nRESULT: FAIL（CP 没把 magic 写进结果 BO）\n");
            close_client(&c);
            IOObjectRelease(c.service);
            printf("=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
            return 1;
        }
    }

    /* ---- 第 11 步：清理 -------------------------------------------- */
    close_client(&c);
    IOObjectRelease(c.service);

    printf("\n=== summary: %d pass, %d fail ===\n", g_pass, g_fail);
    if (g_fail == 0) {
        printf("RESULT: PASS\n");
        return 0;
    }
    printf("RESULT: FAIL\n");
    printf("内核日志关键字：publish: / clientMemoryForType / BoCpuMap / cp: ib[0] / "
           "ring submit / not consumed / cp_int=\n");
    return 1;
}

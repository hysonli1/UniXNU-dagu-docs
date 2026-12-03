// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// abi-crosscheck.cpp — 让**编译器**核对 gpu-user-test.c 里的镜像记录与内核真头文件
// A650Abi.h 是否逐字节一致。
//
// 为什么不直接把 A650Abi.h include 进 gpu-user-test.c：它依赖 GpuTypes.h -> types.h
// 的类型/命名空间，只在宿主里能编（C++），用户态目标是 C。所以拆成两半：
//   - gpu-user-test.c 用同样的期望值（24/16/64/2064…）写 static_assert；
//   - 这个文件 include 真头文件，对**真类型**断言同样的期望值。
// 只要两边都编得过，尺寸/偏移/方法号就没有漂移；改内核记录会先在这里炸。
//
// 由 build.sh --abi-check 编译运行（只读内核树，不产生任何仓库改动）。

#include <cstddef>
#include <cstdio>

#include "A650Abi.h"

using namespace dagu_gpu::abi;

#define SZ(t, n) static_assert(sizeof(t) == (n), #t " size mismatch: expect " #n)
#define OFF(t, f, n) static_assert(offsetof(t, f) == (n), #t "." #f " offset mismatch: expect " #n)

// 与 gpu-user-test.c 中的 static_assert 期望值一一对应。
SZ(Params, 24);
SZ(BoAlloc, 16);
SZ(BoAllocReply, 24);
SZ(BoFree, 8);
SZ(BoCpuMap, 8);
SZ(BoCpuMapReply, 16);
SZ(BoCpuUnmap, 16);
SZ(SubmitBuffer, 16);
SZ(Submit, 2064);
SZ(SubmitReply, 8);
SZ(WaitFence, 8);
SZ(DeviceInfo, 32);

OFF(Params, max_bo_bytes, 16);
OFF(BoAllocReply, gpu_va, 8);
OFF(BoCpuMapReply, gpu_va, 8);
OFF(Submit, buffers, 16);
OFF(SubmitBuffer, bytes, 8);
OFF(DeviceInfo, max_bo_bytes, 24);

static_assert(kVersion == 2, "ABI version must stay 2");
static_assert(kMaxBuffers == 128, "kMaxBuffers must stay 128");
static_assert(kPluginOpenType == 0x4147, "open type must stay 0x4147");

static_assert(kMethodQuery == 1, "method id drift");
static_assert(kMethodBoAlloc == 2, "method id drift");
static_assert(kMethodBoFree == 4, "method id drift");
static_assert(kMethodSubmit == 5, "method id drift");
static_assert(kMethodWaitFence == 6, "method id drift");
static_assert(kMethodBoCpuMap == 13, "method id drift");
static_assert(kMethodBoCpuUnmap == 14, "method id drift");
static_assert(kMethodGetDeviceInfo == 15, "method id drift");

int main()
{
    std::printf("A650Abi.h 真类型: Params=%zu BoAlloc=%zu BoAllocReply=%zu Submit=%zu "
                "SubmitReply=%zu WaitFence=%zu DeviceInfo=%zu\n",
                sizeof(Params), sizeof(BoAlloc), sizeof(BoAllocReply), sizeof(Submit),
                sizeof(SubmitReply), sizeof(WaitFence), sizeof(DeviceInfo));
    std::printf("A650Abi.h 常量:   kVersion=%u kMaxBuffers=%u kPluginOpenType=0x%x\n",
                (unsigned)kVersion, (unsigned)kMaxBuffers, (unsigned)kPluginOpenType);
    std::printf("A650Abi.h 方法号: Query=%u BoAlloc=%u BoFree=%u Submit=%u WaitFence=%u "
                "BoCpuMap=%u BoCpuUnmap=%u GetDeviceInfo=%u\n",
                (unsigned)kMethodQuery, (unsigned)kMethodBoAlloc, (unsigned)kMethodBoFree,
                (unsigned)kMethodSubmit, (unsigned)kMethodWaitFence, (unsigned)kMethodBoCpuMap,
                (unsigned)kMethodBoCpuUnmap, (unsigned)kMethodGetDeviceInfo);
    std::printf("ABI cross-check: OK（与 gpu-user-test.c 的 static_assert 期望值一致）\n");
    return 0;
}

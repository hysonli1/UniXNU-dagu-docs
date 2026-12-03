// Hosted harness for package/BootLog.cpp (the real file, minus the weak_import attribute).
// Simulates the 32 MiB window, the kernel msgbuf and the writer loop, then decodes the window
// exactly the way _work/tools/forensics/bootlog-tools/decode-window.py does.
#include "stub/prelude.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cassert>
#include <string>
#include <vector>

#include "BootLog_under_test.cpp"
static uint64_t g_counter;
char *debug_buf_base = nullptr; char *debug_buf_ptr = nullptr;
static uint64_t host_counter(void) { return ++g_counter; }

// ---- fake window -------------------------------------------------------------------------
static const uint32_t kWindowBlocks = 8192;
static uint8_t *g_window;
static bool g_devReadable = true;

extern "C" int native_ufs_log_open(uint64_t *first, uint64_t *blocks, const char **why) {
  if (why) *why = "test";
  if (first) *first = 30641920;
  if (blocks) *blocks = kWindowBlocks;
  return 1;
}
extern "C" int native_ufs_log_read(uint64_t rel, uint32_t blocks, void *dst) {
  if (!g_devReadable) return 0;
  if (rel + blocks > kWindowBlocks) return 0;
  memcpy(dst, g_window + rel * 4096ull, blocks * 4096ull);
  return 1;
}
extern "C" int native_ufs_log_write(uint64_t rel, uint32_t blocks, const void *src) {
  if (rel + blocks > kWindowBlocks) { fprintf(stderr, "OOB write rel=%llu blocks=%u\n", (unsigned long long)rel, blocks); abort(); }
  memcpy(g_window + rel * 4096ull, src, blocks * 4096ull);
  return 1;
}
extern "C" int native_ufs_log_sync(void) { return 1; }
extern "C" int native_ufs_log_panic(void) { return 1; }

// ---- fake msgbuf -------------------------------------------------------------------------
static const int kMsgSize = 1024 * 1024;
static char g_msgbuf_data[kMsgSize];
static struct boot_log_msgbuf g_msgbuf = {0x063061, kMsgSize, 0, 0, g_msgbuf_data};
struct boot_log_msgbuf *msgbufp = &g_msgbuf;
static std::string g_source;           // everything the kernel ever printed, in order
static std::vector<std::string> g_gpuLines;

static void kernel_print(const std::string &line) {
  for (char c : line) {
    g_msgbuf.msg_bufc[g_msgbuf.msg_bufx++] = c;
    if (g_msgbuf.msg_bufx >= g_msgbuf.msg_size) g_msgbuf.msg_bufx = 0;
    g_source.push_back(c);
  }
  if (line.find("GPU::") != std::string::npos) g_gpuLines.push_back(line);
}

// ---- stubs the file calls -----------------------------------------------------------------
extern "C" {
void *IOMallocAligned(vm_size_t size, vm_size_t align) { (void)align; return calloc(1, size); }
void IOFree(void *p, vm_size_t n) { (void)n; free(p); }
void IOSleep(unsigned) {}
void IOLog(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vfprintf(stdout, fmt, ap); va_end(ap); }
unsigned PE_parse_boot_argn(const char *, void *, unsigned) { return 0; }
struct thread *current_thread(void) { return nullptr; }
void thread_set_thread_name(struct thread *, const char *) {}
int kernel_thread_start(void (*)(void *, wait_result_t), void *, struct thread **) { return -1; }
void thread_deallocate(struct thread *) {}
}

// ---- writer loop, copied from writer() (the function itself never returns) ---------------
static void sim_round(uint32_t *lastCommit) {
  struct boot_log_header &h = boot_log_header_store;
  const uint64_t f = log_freq();
  (void)f;
  h.uptime_s += 1;
  const int bufx = msgbufp ? msgbufp->msg_bufx : -1;
  const int msize = msgbufp ? msgbufp->msg_size : -1;
  if (bufx == boot_log_msgbuf_x && msize == boot_log_msgbuf_size &&
      h.uptime_s < *lastCommit + LogIdleHeaderSeconds)
    return;
  h.state = LogStateBusy;
  int ok = commit_header();
  uint32_t consumed = 0;
  if (ok) ok = boot_log_round(&consumed);
  h.rounds++;
  h.state = ok ? LogStateRound : LogStateError;
  if (ok && !commit_header()) ok = 0;
  if (ok && !native_ufs_log_sync()) ok = 0;
  *lastCommit = h.uptime_s;
  assert(ok && "round failed");
}

// ---- decoder (mirrors decode-window.py) --------------------------------------------------
struct Decoded { std::string msg, gpu; };

static Decoded decode() {
  struct boot_log_header h;
  memcpy(&h, g_window, sizeof h);
  assert(memcmp(h.magic, "SHLOG001", 8) == 0);
  assert(h.version == 6);
  Decoded d;
  {
    const uint64_t head = (uint64_t)h.msg_head_lo | ((uint64_t)h.msg_head_hi << 32);
    const uint32_t cap = h.msg_blocks * 4096;
    const uint8_t *area = g_window + (uint64_t)h.msg_first * 4096;
    if (head <= cap) {
      d.msg.assign((const char *)area, (size_t)head);
    } else {
      const uint32_t at = (uint32_t)(head % cap);
      d.msg.assign((const char *)area + at, cap - at);
      d.msg.append((const char *)area, at);
      size_t firstNonZero = d.msg.find_first_not_of('\0');
      if (firstNonZero == std::string::npos) d.msg.clear();
      else d.msg.erase(0, firstNonZero);
    }
  }
  {
    const uint64_t head = (uint64_t)h.gpu_head_lo | ((uint64_t)h.gpu_head_hi << 32);
    const uint32_t cap = h.gpu_blocks * 4096;
    const uint8_t *area = g_window + (uint64_t)h.gpu_first * 4096;
    if (head <= cap) d.gpu.assign((const char *)area, (size_t)head);
    else {
      const uint32_t at = (uint32_t)(head % cap);
      d.gpu.assign((const char *)area + at, cap - at);
      d.gpu.append((const char *)area, at);
      size_t z = d.gpu.find_first_not_of('\0');
      if (z == std::string::npos) d.gpu.clear(); else d.gpu.erase(0, z);
    }
  }
  return d;
}

static void boot_reset_hardware(const char *note) {
  printf("--- %s ---\n", note);
  memset(g_msgbuf_data, 0, kMsgSize);
  g_msgbuf.msg_bufx = 0;
  boot_log_prepared = 0;
  boot_log_live = nullptr;
  boot_log_panicked = 0;
  boot_log_msg.head = boot_log_msg.fill = 0;
  boot_log_gpu.head = boot_log_gpu.fill = 0;
  boot_log_msgbuf_size = -1;
  boot_log_msgbuf_x = 0;
  boot_log_drain_busy = 0;
  boot_log_line_len = boot_log_line_matched = 0;
  g_source.clear();
  g_gpuLines.clear();
  assert(boot_log_prepare());
  boot_log_mark_boot();
}

static void print_line(char *buf, size_t n, unsigned idx) {
  if (idx % 10 == 0)
    snprintf(buf, n, "[%8.6f]: [I GPU::client] A650UserClient.cpp:330 runInner() DeviceInfo -> chip=0x6050002 gmem=1179648 idx=%u\n", 100.0 + idx * 0.4, idx);
  else
    snprintf(buf, n, "[%8.6f]: ustate: caching container path {'PERSONA_ID_501:x' : '/private/var/%u'} noise\n", 100.0 + idx * 0.4, idx);
}

int main() {
  g_window = (uint8_t *)calloc(1, kWindowBlocks * 4096ull);
  uint32_t lastCommit = 0;

  // ---------- boot 1: 6 MB of log, GPU ring must be exact ----------
  boot_reset_hardware("boot 1");
  char line[512];
  unsigned idx = 0;
  uint64_t produced = 0;
  while (produced < 6u * 1024 * 1024) {
    print_line(line, sizeof line, idx++);
    kernel_print(line);
    produced += strlen(line);
    if (idx % 7 == 0) sim_round(&lastCommit);
  }
  sim_round(&lastCommit);
  Decoded d1 = decode();
  printf("boot1: source=%zu msg=%zu gpu=%zu gpuLines=%zu head=%llu\n",
         g_source.size(), d1.msg.size(), d1.gpu.size(), g_gpuLines.size(),
         (unsigned long long)((uint64_t)boot_log_header_store.msg_head_lo | ((uint64_t)boot_log_header_store.msg_head_hi << 32)));
  // msg stream must be the exact tail of what the kernel printed
  assert(d1.msg.size() >= 6u * 1024 * 1024 - 8192);
  {
    const size_t tail = 200000;
    assert(d1.msg.size() > tail && g_source.size() > tail);
    assert(g_source.compare(g_source.size() - tail, tail, d1.msg, d1.msg.size() - tail, tail) == 0);
    printf("boot1: msg tail matches source tail = YES\n");
  }
  // gpu stream must be exactly the GPU lines
  std::string want_gpu;
  for (auto &l : g_gpuLines) want_gpu += l;
  printf("boot1: gpu exact=%s\n", want_gpu == d1.gpu ? "YES" : "NO");
  assert(want_gpu == d1.gpu);

  // ---------- boot 2: reboot, stream must continue (no reset of head) ----------
  std::string firstHalf = g_source.substr(g_source.size() - 300000);
  boot_reset_hardware("boot 2 (reboot)");
  printf("boot2: restored head=%llu fill=%u boot_index=%u prev_state=%u\n",
         (unsigned long long)boot_log_msg.head, boot_log_msg.fill,
         boot_log_header_store.boot_index, boot_log_header_store.prev_state);
  assert(boot_log_header_store.boot_index == 1);
  produced = 0;
  while (produced < 400u * 1024) {
    print_line(line, sizeof line, idx++);
    kernel_print(line);
    produced += strlen(line);
    if (idx % 7 == 0) sim_round(&lastCommit);
  }
  sim_round(&lastCommit);
  Decoded d2 = decode();
  printf("boot2: msg=%zu\n", d2.msg.size());
  // the tail of boot 1 must still be in front of boot 2's own content
  assert(d2.msg.find("=== boot 1 started") != std::string::npos);
  assert(d2.msg.find(firstHalf.substr(firstHalf.size() - 1000)) != std::string::npos);

  // ---------- boot 3..N: push past the 16 MiB ring so it wraps ----------
  for (int b = 3; b <= 6; b++) {
    boot_reset_hardware("boot (wrap stress)");
    produced = 0;
    while (produced < 5u * 1024 * 1024) {
      print_line(line, sizeof line, idx++);
      kernel_print(line);
      produced += strlen(line);
      if (idx % 5 == 0) sim_round(&lastCommit);
    }
    sim_round(&lastCommit);
  }
  Decoded dN = decode();
  printf("wrap: msg=%zu gpu=%zu gpuLR=%zu\n", dN.msg.size(), dN.gpu.size(),
         g_gpuLines.empty() ? 0 : g_gpuLines.back().size());
  assert(dN.msg.size() >= 16u * 1024 * 1024 - 8192);
  // after wrapping, the retained text is still the newest contiguous tail of the source
  {
    const size_t tail = 400000;
    assert(dN.msg.size() > tail && g_source.size() > tail);
    assert(g_source.compare(g_source.size() - tail, tail, dN.msg, dN.msg.size() - tail, tail) == 0);
    printf("wrap: msg tail matches source tail = YES\n");
  }
  std::string want_gpu2;
  {
    size_t total = 0;
    for (auto it = g_gpuLines.rbegin(); it != g_gpuLines.rend(); ++it) {
      total += it->size();
      if (total > 8u * 1024 * 1024) break;
      want_gpu2.insert(0, *it);
    }
  }
  printf("DIAG gpu tail: [%s]\n", dN.gpu.substr(dN.gpu.size() - 260).c_str());
  printf("DIAG want  tail: [%s]\n", want_gpu2.substr(want_gpu2.size() - 260).c_str());
  const bool gpu_tail_ok = dN.gpu.size() >= want_gpu2.size() &&
      dN.gpu.compare(dN.gpu.size() - want_gpu2.size(), want_gpu2.size(), want_gpu2) == 0;
  printf("wrap: gpu ends with this boot's GPU lines = %s (this boot %zu of %zu retained)\n",
         gpu_tail_ok ? "YES" : "NO", want_gpu2.size(), dN.gpu.size());
  assert(gpu_tail_ok);
  {
    FILE *f = fopen("window.bin", "wb");
    fwrite(g_window, 1, kWindowBlocks * 4096ull, f);
    fclose(f);
    printf("wrote window.bin (%u bytes)\n", kWindowBlocks * 4096);
  }
  printf("ALL OK\n");
  return 0;
}

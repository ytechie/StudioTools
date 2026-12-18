#ifndef STUDIOTOOLS_RT_H
#define STUDIOTOOLS_RT_H
// Lock-free 64-bit words shared between the main thread and the audio I/O thread.
// Each control is one word, so a reader always sees a coherent value. Wait-free on
// arm64 and x86_64; no locks or allocation.
#include <stdint.h>

static inline uint64_t st_load(const uint64_t *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
static inline void st_store(uint64_t *p, uint64_t v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
static inline uint64_t st_add(uint64_t *p, uint64_t v) { return __atomic_add_fetch(p, v, __ATOMIC_ACQ_REL); }
static inline int st_is_lock_free(void) { return __atomic_always_lock_free(sizeof(uint64_t), 0); }


// Process identity and clocks for the background service (not used on the I/O thread
// except st_pulse, which only does atomic loads/stores and reads a clock).
#define ST_PATH_MAX 4096
/// Process ID of the other end of a connected Unix socket, or -1.
int st_peer_pid(int fd);
/// Executable path of `pid` into `buffer` (at least ST_PATH_MAX bytes); length or <= 0.
int st_pid_path(int pid, char *buffer, int size);
/// Monotonic nanoseconds that stop while the Mac sleeps.
uint64_t st_uptime_ns(void);
/// Records one audio callback of `frames` frames in a heartbeat page.
void st_pulse(uint64_t *page, uint64_t frames);

typedef struct STMatch STMatch;
typedef struct { double b0, b1, b2, a1, a2; int side; } STSection;
// Eight matching sections plus three shared cuts per side at each of two adjacent levels.
enum { STMaxSections = 8, STBankCapacity = STMaxSections + 12 };
STMatch *st_match_create(void);
void st_match_destroy(STMatch *match);
// One control-thread writer and one audio-thread reader.
void st_match_publish(STMatch *match, const STSection *sections, int count);
void st_match_process(STMatch *match, float *left, float *right, int frames, double step);

#endif

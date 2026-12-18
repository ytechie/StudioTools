#include "StudioToolsRT.h"
#include <errno.h>
#include <libproc.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <stdlib.h>
#include <math.h>
#include <stdatomic.h>

typedef struct {
    STSection sections[STBankCapacity];
    double z1[STBankCapacity], z2[STBankCapacity];
    int count;
} STBank;

// The writer and reader each own one slot. The third is exchanged atomically;
// neither thread can overwrite the other's live state, even on rapid A/B changes.
struct STMatch {
    STBank banks[3];
    STBank previous;
    int writer, reader;
    _Atomic int middle;
    double wet;
};
enum { STDirty = 4 };

STMatch *st_match_create(void) {
    STMatch *m = calloc(1, sizeof(STMatch));
    if (m) { m->writer = 1; atomic_init(&m->middle, 2); }
    return m;
}

void st_match_destroy(STMatch *m) { free(m); }

void st_match_publish(STMatch *m, const STSection *sections, int count) {
    STBank *bank = &m->banks[m->writer];
    *bank = (STBank){0};
    if (count > 0 && count <= STBankCapacity && sections) {
        bank->count = count;
        for (int i = 0; i < count; i++) bank->sections[i] = sections[i];
    }
    m->writer = atomic_exchange(&m->middle, m->writer | STDirty) & ~STDirty;
}

static inline void render_bank(STBank *bank, double x[2]) {
    if (!bank->count) return;
    for (int j = 0; j < bank->count; j++) {
        const STSection *f = &bank->sections[j];
        double in = x[f->side];
        double out = f->b0 * in + bank->z1[j];
        double z1 = f->b1 * in - f->a1 * out + bank->z2[j];
        double z2 = f->b2 * in - f->a2 * out;
        bank->z1[j] = fabs(z1) < 1e-24 ? 0 : z1;
        bank->z2[j] = fabs(z2) < 1e-24 ? 0 : z2;
        x[f->side] = out;
    }
    // Reserve 1 dB for transients. Bound overshoot from filter phase shifts.
    x[0] = fmax(-1, fmin(1, x[0] * 0.89125094));
    x[1] = fmax(-1, fmin(1, x[1] * 0.89125094));
}

void st_match_process(STMatch *m, float *left, float *right, int frames, double step) {
    // Crossfade directly between banks, avoiding a jump through Original at
    // every volume step. Coalesce new changes until the current fade finishes.
    if ((atomic_load(&m->middle) & STDirty) && (m->wet >= 1 || m->wet == 0)) {
        m->previous = m->banks[m->reader];
        m->reader = atomic_exchange(&m->middle, m->reader) & ~STDirty;
        m->wet = 0;
    }
    STBank *bank = &m->banks[m->reader];
    if (!bank->count && (m->wet >= 1 || !m->previous.count)) return;
    for (int i = 0; i < frames; i++) {
        double x[2] = {isfinite(left[i]) ? left[i] : 0, isfinite(right[i]) ? right[i] : 0};
        if (m->wet < 1) {
            double old[2] = {x[0], x[1]};
            render_bank(&m->previous, old);
            render_bank(bank, x);
            m->wet = fmin(1, m->wet + step);
            x[0] = old[0] * (1 - m->wet) + x[0] * m->wet;
            x[1] = old[1] * (1 - m->wet) + x[1] * m->wet;
        } else {
            render_bank(bank, x);
        }
        left[i] = x[0];
        right[i] = x[1];
    }
}

int st_peer_pid(int fd) {
    pid_t pid = 0;
    socklen_t len = sizeof(pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) != 0) return -1;
    return (int)pid;
}

int st_pid_path(int pid, char *buffer, int size) {
    if (size < PROC_PIDPATHINFO_MAXSIZE) return -1;
    return proc_pidpath(pid, buffer, (uint32_t)size);
}

uint64_t st_uptime_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

void st_pulse(uint64_t *page, uint64_t frames) {
    // Word 4 frames, 5 last callback time, 6 callbacks, 7 longest gap (ns).
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = __atomic_load_n(page + 5, __ATOMIC_ACQUIRE);
    if (prev != 0 && now > prev) {
        uint64_t gap = now - prev;
        if (gap > __atomic_load_n(page + 7, __ATOMIC_ACQUIRE)) __atomic_store_n(page + 7, gap, __ATOMIC_RELEASE);
    }
    __atomic_store_n(page + 5, now, __ATOMIC_RELEASE);
    __atomic_add_fetch(page + 4, frames, __ATOMIC_ACQ_REL);
    __atomic_add_fetch(page + 6, 1, __ATOMIC_ACQ_REL);
}

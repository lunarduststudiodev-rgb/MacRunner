/* Henge's x86_64 (Intel) execution engine & System V AMD64 <-> ARM64 AAPCS64 bridge.
   Runs x86_64 user-space Mach-O binaries in-process alongside native arm64 system frameworks. */
#if !defined(__APPLE__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "tl_x86.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <dlfcn.h>

#define TL_X86_RET_SENTINEL 0xDEAD000000000001ULL
#define TL_X86_MAX_RANGES   256
#define TL_X86_MAX_CBS      1024

typedef struct TlX86Range {
    uint64_t start;
    uint64_t end;
} TlX86Range;

static TlX86Range g_ranges[TL_X86_MAX_RANGES];
static int g_nranges;
static pthread_mutex_t g_range_lock = PTHREAD_MUTEX_INITIALIZER;

void tl_x86_register_code_range(uint64_t start, uint64_t end) {
    if (end <= start) return;
    pthread_mutex_lock(&g_range_lock);
    if (g_nranges < TL_X86_MAX_RANGES) {
        g_ranges[g_nranges].start = start;
        g_ranges[g_nranges].end = end;
        g_nranges++;
    }
    pthread_mutex_unlock(&g_range_lock);
}

int tl_x86_is_guest_code(uint64_t addr) {
    for (int i = 0; i < g_nranges; i++) {
        if (addr >= g_ranges[i].start && addr < g_ranges[i].end) return 1;
    }
    return 0;
}

/* ---- Thread-local current CPU for reentrant callbacks ---- */
static _Thread_local TlX86CPU *tls_cpu = NULL;
static _Thread_local uint64_t tls_gs_page[512];
static _Thread_local uint64_t tls_fs_page[512];

/* ---- Host -> Guest callback trampolines ---- */
#if defined(__aarch64__)
extern void tl_x86_host_call_arm64(void *fn, uint64_t gp[8], uint64_t xmm[16], const uint64_t *stk, int nstk);
extern void tl_x86_cb_dispatch_arm64(void);
#endif

static TlX86AllocTrampolineFn g_tramp_alloc = NULL;
static struct {
    uint64_t guest_rip;
    void *trampoline;
} g_cbs[TL_X86_MAX_CBS];
static int g_ncbs;
static pthread_mutex_t g_cb_lock = PTHREAD_MUTEX_INITIALIZER;

void tl_x86_set_trampoline_allocator(TlX86AllocTrampolineFn fn) { g_tramp_alloc = fn; }

void *tl_x86_wrap_callback(uint64_t guest_rip) {
    if (!guest_rip || !tl_x86_is_guest_code(guest_rip)) return (void *)(uintptr_t)guest_rip;
    pthread_mutex_lock(&g_cb_lock);
    for (int i = 0; i < g_ncbs; i++) {
        if (g_cbs[i].guest_rip == guest_rip) {
            void *t = g_cbs[i].trampoline;
            pthread_mutex_unlock(&g_cb_lock);
            return t;
        }
    }
    void *tramp = NULL;
#if defined(__aarch64__)
    if (g_tramp_alloc) {
        tramp = g_tramp_alloc(guest_rip, (void *)&tl_x86_cb_dispatch_arm64);
    }
#endif
    if (tramp && g_ncbs < TL_X86_MAX_CBS) {
        g_cbs[g_ncbs].guest_rip = guest_rip;
        g_cbs[g_ncbs].trampoline = tramp;
        g_ncbs++;
    }
    pthread_mutex_unlock(&g_cb_lock);
    return tramp ? tramp : (void *)(uintptr_t)guest_rip;
}

/* ---- CPU lifecycle ---- */

int tl_x86_cpu_init(TlX86CPU *cpu, size_t stack_bytes) {
    memset(cpu, 0, sizeof *cpu);
    if (stack_bytes < 65536) stack_bytes = 2u << 20;
    uint8_t *stk = mmap(NULL, stack_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (stk == MAP_FAILED) return -1;
    cpu->stack_base = stk;
    cpu->stack_size = stack_bytes;
    cpu->r[X86_RSP] = ((uint64_t)(uintptr_t)(stk + stack_bytes - 256)) & ~15ULL;
    cpu->rflags = 0x202; /* IF=1, reserved bit1=1 */
    cpu->mxcsr = 0x1F80;
    tls_gs_page[0] = (uint64_t)(uintptr_t)pthread_self();
    tls_fs_page[0] = (uint64_t)(uintptr_t)tls_fs_page;
    tls_fs_page[5] = 0x5A5A12349876CDEFULL; /* offset 0x28 stack guard */
    cpu->gs_base = (uint64_t)(uintptr_t)tls_gs_page;
    cpu->fs_base = (uint64_t)(uintptr_t)tls_fs_page;
    return 0;
}

void tl_x86_cpu_destroy(TlX86CPU *cpu) {
    if (cpu && cpu->stack_base) {
        munmap(cpu->stack_base, cpu->stack_size);
        cpu->stack_base = NULL;
        cpu->stack_size = 0;
    }
}

/* ---- Register & memory helpers ---- */

static inline uint64_t r_read(const TlX86CPU *c, int reg, int sz, int has_rex) {
    if (sz == 1) {
        if (!has_rex && reg >= 4 && reg < 8) return (c->r[reg - 4] >> 8) & 0xFFu;
        return c->r[reg & 15] & 0xFFu;
    }
    if (sz == 2) return c->r[reg & 15] & 0xFFFFu;
    if (sz == 4) return c->r[reg & 15] & 0xFFFFFFFFu;
    return c->r[reg & 15];
}

static inline void r_write(TlX86CPU *c, int reg, int sz, int has_rex, uint64_t v) {
    if (sz == 1) {
        if (!has_rex && reg >= 4 && reg < 8) {
            c->r[reg - 4] = (c->r[reg - 4] & ~0xFF00ULL) | ((v & 0xFFu) << 8);
        } else {
            c->r[reg & 15] = (c->r[reg & 15] & ~0xFFULL) | (v & 0xFFu);
        }
    } else if (sz == 2) {
        c->r[reg & 15] = (c->r[reg & 15] & ~0xFFFFULL) | (v & 0xFFFFu);
    } else if (sz == 4) {
        /* 32-bit write ALWAYS zero-extends to 64 bits on x86_64 */
        c->r[reg & 15] = (uint32_t)v;
    } else {
        c->r[reg & 15] = v;
    }
}

static inline uint64_t m_read(uint64_t addr, int sz) {
    uint64_t v = 0;
    memcpy(&v, (const void *)(uintptr_t)addr, (size_t)sz);
    return v;
}

static inline void m_write(uint64_t addr, int sz, uint64_t v) {
    memcpy((void *)(uintptr_t)addr, &v, (size_t)sz);
}

static inline void m_read128(uint64_t addr, TlXmm *out) {
    memcpy(out->u8, (const void *)(uintptr_t)addr, 16);
}

static inline void m_write128(uint64_t addr, const TlXmm *in) {
    memcpy((void *)(uintptr_t)addr, in->u8, 16);
}

static inline void push64(TlX86CPU *c, uint64_t v) {
    c->r[X86_RSP] -= 8;
    m_write(c->r[X86_RSP], 8, v);
}

static inline uint64_t pop64(TlX86CPU *c) {
    uint64_t v = m_read(c->r[X86_RSP], 8);
    c->r[X86_RSP] += 8;
    return v;
}

static inline uint8_t fetch8(TlX86CPU *c) {
    uint8_t v = *(const uint8_t *)(uintptr_t)c->rip;
    c->rip += 1;
    return v;
}

static inline uint16_t fetch16(TlX86CPU *c) {
    uint16_t v;
    memcpy(&v, (const void *)(uintptr_t)c->rip, 2);
    c->rip += 2;
    return v;
}

static inline uint32_t fetch32(TlX86CPU *c) {
    uint32_t v;
    memcpy(&v, (const void *)(uintptr_t)c->rip, 4);
    c->rip += 4;
    return v;
}

static inline uint64_t fetch64(TlX86CPU *c) {
    uint64_t v;
    memcpy(&v, (const void *)(uintptr_t)c->rip, 8);
    c->rip += 8;
    return v;
}

static inline int64_t sext(uint64_t v, int sz) {
    if (sz == 1) return (int64_t)(int8_t)v;
    if (sz == 2) return (int64_t)(int16_t)v;
    if (sz == 4) return (int64_t)(int32_t)v;
    return (int64_t)v;
}

static inline uint64_t mask_sz(uint64_t v, int sz) {
    if (sz == 1) return v & 0xFFu;
    if (sz == 2) return v & 0xFFFFu;
    if (sz == 4) return v & 0xFFFFFFFFu;
    return v;
}

/* ---- Flags ---- */

static inline uint64_t parity_flag(uint8_t b) {
    b ^= b >> 4;
    b ^= b >> 2;
    b ^= b >> 1;
    return (b & 1) ? 0 : X86_PF;
}

static inline void flags_zsp(TlX86CPU *c, uint64_t res, int sz) {
    uint64_t m = mask_sz(res, sz);
    uint64_t sign = 1ULL << (sz * 8 - 1);
    c->rflags &= ~(X86_ZF | X86_SF | X86_PF);
    if (m == 0) c->rflags |= X86_ZF;
    if (m & sign) c->rflags |= X86_SF;
    c->rflags |= parity_flag((uint8_t)m);
}

static inline void flags_logic(TlX86CPU *c, uint64_t res, int sz) {
    c->rflags &= ~(X86_CF | X86_OF | X86_AF);
    flags_zsp(c, res, sz);
}

static inline uint64_t alu_add(TlX86CPU *c, uint64_t a, uint64_t b, uint64_t cin, int sz) {
    uint64_t ma = mask_sz(a, sz), mb = mask_sz(b, sz);
    __uint128_t full = (__uint128_t)ma + (__uint128_t)mb + cin;
    uint64_t res = mask_sz((uint64_t)full, sz);
    uint64_t sign = 1ULL << (sz * 8 - 1);
    c->rflags &= ~(X86_CF | X86_OF | X86_AF | X86_ZF | X86_SF | X86_PF);
    if ((full >> (sz * 8)) != 0) c->rflags |= X86_CF;
    if (((~(ma ^ mb)) & (ma ^ res)) & sign) c->rflags |= X86_OF;
    if (((ma ^ mb ^ res) & 0x10u) != 0) c->rflags |= X86_AF;
    flags_zsp(c, res, sz);
    return res;
}

static inline uint64_t alu_sub(TlX86CPU *c, uint64_t a, uint64_t b, uint64_t bin, int sz) {
    uint64_t ma = mask_sz(a, sz), mb = mask_sz(b, sz);
    __uint128_t sub = (__uint128_t)mb + bin;
    uint64_t res = mask_sz((uint64_t)((__uint128_t)ma - sub), sz);
    uint64_t sign = 1ULL << (sz * 8 - 1);
    c->rflags &= ~(X86_CF | X86_OF | X86_AF | X86_ZF | X86_SF | X86_PF);
    if ((__uint128_t)ma < sub) c->rflags |= X86_CF;
    if (((ma ^ mb) & (ma ^ res)) & sign) c->rflags |= X86_OF;
    if (((ma ^ mb ^ res) & 0x10u) != 0) c->rflags |= X86_AF;
    flags_zsp(c, res, sz);
    return res;
}

static inline int cond_eval(const TlX86CPU *c, int cc) {
    int cf = (c->rflags & X86_CF) != 0;
    int pf = (c->rflags & X86_PF) != 0;
    int zf = (c->rflags & X86_ZF) != 0;
    int sf = (c->rflags & X86_SF) != 0;
    int of = (c->rflags & X86_OF) != 0;
    switch (cc & 0xF) {
    case 0x0: return of;
    case 0x1: return !of;
    case 0x2: return cf;
    case 0x3: return !cf;
    case 0x4: return zf;
    case 0x5: return !zf;
    case 0x6: return cf || zf;
    case 0x7: return !cf && !zf;
    case 0x8: return sf;
    case 0x9: return !sf;
    case 0xA: return pf;
    case 0xB: return !pf;
    case 0xC: return sf != of;
    case 0xD: return sf == of;
    case 0xE: return zf || (sf != of);
    case 0xF: return !zf && (sf == of);
    }
    return 0;
}

/* ---- ModRM / SIB decoding ---- */

enum {
    SEG_NONE = 0,
    SEG_FS   = 1,
    SEG_GS   = 2,
};

typedef struct DecPrefix {
    uint8_t rex;
    int has_rex;
    int op66;
    int addr67;
    int rep_f2;
    int rep_f3;
    int seg;
} DecPrefix;

typedef struct ModRM {
    int mod;
    int reg;    /* includes REX.R */
    int rm;     /* includes REX.B */
    int is_mem;
    uint64_t ea;
} ModRM;

static inline int rex_w(const DecPrefix *p) { return (p->rex & 8) != 0; }
static inline int rex_r(const DecPrefix *p) { return (p->rex & 4) ? 8 : 0; }
static inline int rex_x(const DecPrefix *p) { return (p->rex & 2) ? 8 : 0; }
static inline int rex_b(const DecPrefix *p) { return (p->rex & 1) ? 8 : 0; }

static inline int op_size(const DecPrefix *p) {
    if (rex_w(p)) return 8;
    if (p->op66) return 2;
    return 4;
}

static ModRM decode_modrm(TlX86CPU *c, const DecPrefix *p, int imm_bytes) {
    uint8_t b = fetch8(c);
    ModRM m;
    m.mod = (b >> 6) & 3;
    m.reg = ((b >> 3) & 7) | rex_r(p);
    int rm3 = b & 7;
    m.rm = rm3 | rex_b(p);
    m.is_mem = (m.mod != 3);
    m.ea = 0;
    if (!m.is_mem) return m;

    uint64_t addr = 0;
    int rip_rel = 0;
    if (rm3 == 4) {
        uint8_t sib = fetch8(c);
        int scale = (sib >> 6) & 3;
        int idx3 = (sib >> 3) & 7;
        int base3 = sib & 7;
        int idx = idx3 | rex_x(p);
        int base = base3 | rex_b(p);
        if (m.mod == 0 && base3 == 5) {
            addr = (uint64_t)(int64_t)(int32_t)fetch32(c);
        } else {
            addr = c->r[base];
        }
        if (idx != 4) { /* RSP cannot be an index; R12 (idx=12) CAN */
            addr += c->r[idx] << scale;
        }
        if (m.mod == 1) addr += (int64_t)(int8_t)fetch8(c);
        else if (m.mod == 2) addr += (int64_t)(int32_t)fetch32(c);
    } else if (m.mod == 0 && rm3 == 5) {
        int32_t disp = (int32_t)fetch32(c);
        addr = c->rip + (uint64_t)imm_bytes + (int64_t)disp;
        rip_rel = 1;
    } else {
        addr = c->r[m.rm];
        if (m.mod == 1) addr += (int64_t)(int8_t)fetch8(c);
        else if (m.mod == 2) addr += (int64_t)(int32_t)fetch32(c);
    }
    if (p->addr67 && !rip_rel) addr = (uint32_t)addr;
    if (p->seg == SEG_GS) addr += c->gs_base;
    else if (p->seg == SEG_FS) addr += c->fs_base;
    m.ea = addr;
    return m;
}

static inline uint64_t rm_read(const TlX86CPU *c, const DecPrefix *p, const ModRM *m, int sz) {
    return m->is_mem ? m_read(m->ea, sz) : r_read(c, m->rm, sz, p->has_rex);
}

static inline void rm_write(TlX86CPU *c, const DecPrefix *p, const ModRM *m, int sz, uint64_t v) {
    if (m->is_mem) m_write(m->ea, sz, v);
    else r_write(c, m->rm, sz, p->has_rex, v);
}

static inline TlXmm xmm_rm_read(const TlX86CPU *c, const ModRM *m) {
    if (m->is_mem) {
        TlXmm x;
        m_read128(m->ea, &x);
        return x;
    }
    return c->xmm[m->rm & 15];
}

/* ---- Native host ABI call & Darwin variadic adapters ---- */

/* Re-entrant callback entry called from native arm64 trampoline (tl_x86_abi.S). */
void tl_x86_callback_enter(uint64_t guest_rip, uint64_t gp[8], uint64_t xmm[16]) {
    TlX86CPU *cur = tls_cpu;
    TlX86CPU local;
    int owned = 0;
    if (!cur) {
        if (tl_x86_cpu_init(&local, 1u << 20) != 0) return;
        cur = &local;
        tls_cpu = cur;
        owned = 1;
    }
    /* Save caller state so nested callbacks (e.g., qsort comparator called inside guest main) preserve everything. */
    uint64_t saved_r[16];
    TlXmm saved_xmm[16];
    uint64_t saved_rip = cur->rip, saved_flags = cur->rflags;
    int saved_halted = cur->halted;
    memcpy(saved_r, cur->r, sizeof saved_r);
    memcpy(saved_xmm, cur->xmm, sizeof saved_xmm);

    /* Ensure 16-byte stack alignment + push args 6..7 if needed, then push return sentinel. */
    uint64_t rsp = (cur->r[X86_RSP] - 64) & ~15ULL;
    cur->r[X86_RSP] = rsp;
    /* Stack args beyond 6 integer regs (arm64 x6, x7 -> x86_64 stack [rsp+8], [rsp+16]) */
    push64(cur, gp[7]);
    push64(cur, gp[6]);
    push64(cur, TL_X86_RET_SENTINEL);
    cur->r[X86_RDI] = gp[0];
    cur->r[X86_RSI] = gp[1];
    cur->r[X86_RDX] = gp[2];
    cur->r[X86_RCX] = gp[3];
    cur->r[X86_R8]  = gp[4];
    cur->r[X86_R9]  = gp[5];
    for (int i = 0; i < 8; i++) {
        cur->xmm[i].u64[0] = xmm[i * 2];
        cur->xmm[i].u64[1] = xmm[i * 2 + 1];
    }
    cur->rip = guest_rip;
    cur->halted = 0;
    tl_x86_run(cur);

    gp[0] = cur->r[X86_RAX];
    gp[1] = cur->r[X86_RDX];
    xmm[0] = cur->xmm[0].u64[0];
    xmm[1] = cur->xmm[0].u64[1];
    xmm[2] = cur->xmm[1].u64[0];
    xmm[3] = cur->xmm[1].u64[1];

    memcpy(cur->r, saved_r, sizeof saved_r);
    memcpy(cur->xmm, saved_xmm, sizeof saved_xmm);
    cur->rip = saved_rip;
    cur->rflags = saved_flags;
    cur->halted = saved_halted;
    if (owned) {
        tls_cpu = NULL;
        tl_x86_cpu_destroy(&local);
    }
}

/* Format-string variadic dispatcher for printf/fprintf/sprintf/snprintf so x86_64 register varargs
   work cleanly on ARM64 Darwin (where varargs live on the stack instead of x0..x7/d0..d7). */
typedef struct X86VarArgCursor {
    const uint64_t *gp;
    const TlXmm *xmm;
    const uint64_t *stk;
    int gp_idx;
    int xmm_idx;
    int stk_idx;
} X86VarArgCursor;

static uint64_t va_next_gp(X86VarArgCursor *v) {
    if (v->gp_idx < 6) return v->gp[v->gp_idx++];
    return v->stk[v->stk_idx++];
}

static double va_next_fp(X86VarArgCursor *v) {
    if (v->xmm_idx < 8) return v->xmm[v->xmm_idx++].f64[0];
    uint64_t raw = v->stk[v->stk_idx++];
    double d;
    memcpy(&d, &raw, 8);
    return d;
}

static int x86_format_into(char *out, size_t cap, const char *fmt, X86VarArgCursor *va) {
    size_t pos = 0;
    if (!fmt) fmt = "";
    const char *p = fmt;
    while (*p) {
        if (*p != '%') {
            if (pos + 1 < cap) out[pos] = *p;
            pos++;
            p++;
            continue;
        }
        const char *spec_start = p++;
        if (*p == '%') {
            if (pos + 1 < cap) out[pos] = '%';
            pos++;
            p++;
            continue;
        }
        char spec[64];
        size_t sl = 0;
        spec[sl++] = '%';
        /* flags */
        while (*p && strchr("-+ #0'", *p) && sl < sizeof(spec) - 8) spec[sl++] = *p++;
        int width = 0, has_w_star = 0, prec = 0, has_p_star = 0;
        if (*p == '*') { has_w_star = 1; width = (int)va_next_gp(va); p++; sl += (size_t)snprintf(spec + sl, sizeof(spec) - sl, "%d", width); }
        else while (*p && isdigit((unsigned char)*p) && sl < sizeof(spec) - 8) spec[sl++] = *p++;
        if (*p == '.') {
            if (sl < sizeof(spec) - 8) spec[sl++] = *p++;
            if (*p == '*') { has_p_star = 1; prec = (int)va_next_gp(va); p++; sl += (size_t)snprintf(spec + sl, sizeof(spec) - sl, "%d", prec); }
            else while (*p && isdigit((unsigned char)*p) && sl < sizeof(spec) - 8) spec[sl++] = *p++;
        }
        (void)has_w_star; (void)has_p_star;
        int len_mod = 0; /* 0=default, 1=l, 2=ll, 3=z/t/j */
        while (*p && (*p == 'h' || *p == 'l' || *p == 'z' || *p == 't' || *p == 'j' || *p == 'L') && sl < sizeof(spec) - 4) {
            if (*p == 'l') len_mod = (len_mod == 1) ? 2 : 1;
            else if (*p == 'z' || *p == 't' || *p == 'j') len_mod = 3;
            spec[sl++] = *p++;
        }
        char conv = *p ? *p++ : '\0';
        if (!conv) break;
        spec[sl++] = conv;
        spec[sl] = '\0';

        char tmp[512];
        int n = 0;
        switch (conv) {
        case 'd': case 'i': {
            uint64_t v = va_next_gp(va);
            if (len_mod >= 1) n = snprintf(tmp, sizeof tmp, spec, (long long)v);
            else n = snprintf(tmp, sizeof tmp, spec, (int)v);
            break;
        }
        case 'u': case 'x': case 'X': case 'o': {
            uint64_t v = va_next_gp(va);
            if (len_mod >= 1) n = snprintf(tmp, sizeof tmp, spec, (unsigned long long)v);
            else n = snprintf(tmp, sizeof tmp, spec, (unsigned int)v);
            break;
        }
        case 'c': {
            int ch = (int)va_next_gp(va);
            n = snprintf(tmp, sizeof tmp, spec, ch);
            break;
        }
        case 's': {
            const char *s = (const char *)(uintptr_t)va_next_gp(va);
            if (!s) s = "(null)";
            /* Large strings bypass tmp[512] when no complex padding is needed */
            if (sl == 2) {
                size_t slen = strlen(s);
                if (pos < cap) {
                    size_t avail = cap - 1 - pos;
                    size_t copy = slen < avail ? slen : avail;
                    memcpy(out + pos, s, copy);
                }
                pos += slen;
                continue;
            }
            n = snprintf(tmp, sizeof tmp, spec, s);
            break;
        }
        case 'p': {
            void *ptr = (void *)(uintptr_t)va_next_gp(va);
            n = snprintf(tmp, sizeof tmp, spec, ptr);
            break;
        }
        case 'f': case 'F': case 'e': case 'E': case 'g': case 'G': case 'a': case 'A': {
            double d = va_next_fp(va);
            n = snprintf(tmp, sizeof tmp, spec, d);
            break;
        }
        case 'n': {
            int *dst = (int *)(uintptr_t)va_next_gp(va);
            if (dst) *dst = (int)pos;
            n = 0;
            break;
        }
        default: {
            size_t raw_len = (size_t)(p - spec_start);
            if (raw_len >= sizeof tmp) raw_len = sizeof tmp - 1;
            memcpy(tmp, spec_start, raw_len);
            tmp[raw_len] = '\0';
            n = (int)raw_len;
            break;
        }
        }
        if (n > 0) {
            size_t u = (size_t)n;
            if (u >= sizeof tmp) u = sizeof tmp - 1;
            if (pos < cap) {
                size_t avail = cap - 1 - pos;
                size_t copy = u < avail ? u : avail;
                memcpy(out + pos, tmp, copy);
            }
            pos += (size_t)n;
        }
    }
    if (cap > 0) out[pos < cap ? pos : cap - 1] = '\0';
    return (int)pos;
}

typedef struct X86PthreadArg {
    uint64_t guest_start;
    uint64_t arg;
} X86PthreadArg;

static void *x86_pthread_trampoline(void *p) {
    X86PthreadArg *a = (X86PthreadArg *)p;
    uint64_t fn = a->guest_start, arg = a->arg;
    free(a);
    TlX86CPU cpu;
    if (tl_x86_cpu_init(&cpu, 2u << 20) != 0) return NULL;
    tls_cpu = &cpu;
    uint64_t ret = tl_x86_call(&cpu, fn, arg, 0, 0, 0, 0, 0);
    tls_cpu = NULL;
    tl_x86_cpu_destroy(&cpu);
    return (void *)(uintptr_t)ret;
}

static _Thread_local uint64_t tls_qsort_cmp = 0;
static int x86_qsort_cmp_trampoline(const void *a, const void *b) {
    TlX86CPU *cpu = tls_cpu;
    if (!cpu || !tls_qsort_cmp) return 0;
    uint64_t gp[8] = {(uint64_t)(uintptr_t)a, (uint64_t)(uintptr_t)b, 0, 0, 0, 0, 0, 0};
    uint64_t xmm[16] = {0};
    tl_x86_callback_enter(tls_qsort_cmp, gp, xmm);
    return (int)gp[0];
}

static int try_special_host_call(TlX86CPU *c, void *fn, const uint64_t gp6[6], const uint64_t *stk) {
    /* Variadic C library functions & callback-taking functions */
    if (fn == (void *)&printf) {
        char buf[4096];
        X86VarArgCursor va = {gp6, c->xmm, stk, 1, 0, 0};
        int n = x86_format_into(buf, sizeof buf, (const char *)(uintptr_t)gp6[0], &va);
        size_t w = (size_t)(n < (int)sizeof(buf) ? n : (int)sizeof(buf) - 1);
        if (w > 0) fwrite(buf, 1, w, stdout);
        c->r[X86_RAX] = (uint64_t)(int64_t)n;
        return 1;
    }
    if (fn == (void *)&fprintf) {
        char buf[4096];
        X86VarArgCursor va = {gp6, c->xmm, stk, 2, 0, 0};
        int n = x86_format_into(buf, sizeof buf, (const char *)(uintptr_t)gp6[1], &va);
        size_t w = (size_t)(n < (int)sizeof(buf) ? n : (int)sizeof(buf) - 1);
        FILE *fp = (FILE *)(uintptr_t)gp6[0];
        if (fp && w > 0) fwrite(buf, 1, w, fp);
        c->r[X86_RAX] = (uint64_t)(int64_t)n;
        return 1;
    }
    if (fn == (void *)&snprintf) {
        X86VarArgCursor va = {gp6, c->xmm, stk, 3, 0, 0};
        int n = x86_format_into((char *)(uintptr_t)gp6[0], (size_t)gp6[1], (const char *)(uintptr_t)gp6[2], &va);
        c->r[X86_RAX] = (uint64_t)(int64_t)n;
        return 1;
    }
    if (fn == (void *)&sprintf) {
        X86VarArgCursor va = {gp6, c->xmm, stk, 2, 0, 0};
        int n = x86_format_into((char *)(uintptr_t)gp6[0], 65536, (const char *)(uintptr_t)gp6[1], &va);
        c->r[X86_RAX] = (uint64_t)(int64_t)n;
        return 1;
    }
    static void *p_snprintf_chk = NULL, *p_sprintf_chk = NULL;
    static int chk_init = 0;
    if (!chk_init) {
        chk_init = 1;
        p_snprintf_chk = dlsym(RTLD_DEFAULT, "__snprintf_chk");
        p_sprintf_chk = dlsym(RTLD_DEFAULT, "__sprintf_chk");
    }
    if (p_snprintf_chk && fn == p_snprintf_chk) {
        /* int __snprintf_chk(char *s, size_t maxlen, int flag, size_t slen, const char *fmt, ...) */
        X86VarArgCursor va = {gp6, c->xmm, stk, 5, 0, 0};
        int n = x86_format_into((char *)(uintptr_t)gp6[0], (size_t)gp6[1], (const char *)(uintptr_t)gp6[4], &va);
        c->r[X86_RAX] = (uint64_t)(int64_t)n;
        return 1;
    }
    if (p_sprintf_chk && fn == p_sprintf_chk) {
        /* int __sprintf_chk(char *s, int flag, size_t slen, const char *fmt, ...) */
        X86VarArgCursor va = {gp6, c->xmm, stk, 4, 0, 0};
        int n = x86_format_into((char *)(uintptr_t)gp6[0], (size_t)(gp6[2] ? gp6[2] : 65536), (const char *)(uintptr_t)gp6[3], &va);
        c->r[X86_RAX] = (uint64_t)(int64_t)n;
        return 1;
    }
    if (fn == (void *)&dprintf) {
        char buf[4096];
        X86VarArgCursor va = {gp6, c->xmm, stk, 2, 0, 0};
        int n = x86_format_into(buf, sizeof buf, (const char *)(uintptr_t)gp6[1], &va);
        size_t w = (size_t)(n < (int)sizeof(buf) ? n : (int)sizeof(buf) - 1);
        if (w > 0) { ssize_t wr = write((int)gp6[0], buf, w); (void)wr; }
        c->r[X86_RAX] = (uint64_t)(int64_t)n;
        return 1;
    }
    if (fn == (void *)&open) {
        int r = open((const char *)(uintptr_t)gp6[0], (int)gp6[1], (mode_t)gp6[2]);
        c->r[X86_RAX] = (uint64_t)(int64_t)r;
        return 1;
    }
    if (fn == (void *)&openat) {
        int r = openat((int)gp6[0], (const char *)(uintptr_t)gp6[1], (int)gp6[2], (mode_t)gp6[3]);
        c->r[X86_RAX] = (uint64_t)(int64_t)r;
        return 1;
    }
    if (fn == (void *)&fcntl) {
        int r = fcntl((int)gp6[0], (int)gp6[1], (uintptr_t)gp6[2]);
        c->r[X86_RAX] = (uint64_t)(int64_t)r;
        return 1;
    }
    if (fn == (void *)&ioctl) {
        int r = ioctl((int)gp6[0], (unsigned long)gp6[1], (void *)(uintptr_t)gp6[2]);
        c->r[X86_RAX] = (uint64_t)(int64_t)r;
        return 1;
    }
    if (fn == (void *)&qsort && tl_x86_is_guest_code(gp6[3])) {
        uint64_t prev = tls_qsort_cmp;
        tls_qsort_cmp = gp6[3];
        qsort((void *)(uintptr_t)gp6[0], (size_t)gp6[1], (size_t)gp6[2], x86_qsort_cmp_trampoline);
        tls_qsort_cmp = prev;
        return 1;
    }
    if (fn == (void *)&bsearch && tl_x86_is_guest_code(gp6[4])) {
        uint64_t prev = tls_qsort_cmp;
        tls_qsort_cmp = gp6[4];
        void *res = bsearch((const void *)(uintptr_t)gp6[0], (const void *)(uintptr_t)gp6[1],
                            (size_t)gp6[2], (size_t)gp6[3], x86_qsort_cmp_trampoline);
        tls_qsort_cmp = prev;
        c->r[X86_RAX] = (uint64_t)(uintptr_t)res;
        return 1;
    }
    if (fn == (void *)&pthread_create && tl_x86_is_guest_code(gp6[2])) {
        X86PthreadArg *a = malloc(sizeof *a);
        a->guest_start = gp6[2];
        a->arg = gp6[3];
        int r = pthread_create((pthread_t *)(uintptr_t)gp6[0], (const pthread_attr_t *)(uintptr_t)gp6[1],
                               x86_pthread_trampoline, a);
        if (r != 0) free(a);
        c->r[X86_RAX] = (uint64_t)(int64_t)r;
        return 1;
    }
    return 0;
}

static void tl_x86_call_host(TlX86CPU *c, uint64_t target) {
    uint64_t ret_rip = pop64(c);
    if (!target) {
        fprintf(stderr, "tl_x86: NULL call from rip=%#llx\n", (unsigned long long)ret_rip);
        c->fault = 1;
        c->halted = 1;
        return;
    }
    uint64_t gp6[6] = {
        c->r[X86_RDI], c->r[X86_RSI], c->r[X86_RDX],
        c->r[X86_RCX], c->r[X86_R8],  c->r[X86_R9],
    };
    const uint64_t *stk = (const uint64_t *)(uintptr_t)c->r[X86_RSP];

    if (try_special_host_call(c, (void *)(uintptr_t)target, gp6, stk)) {
        c->rip = ret_rip;
        return;
    }

    uint64_t gp[8] = {gp6[0], gp6[1], gp6[2], gp6[3], gp6[4], gp6[5], stk[0], stk[1]};
    uint64_t xmm[16];
    for (int i = 0; i < 8; i++) {
        xmm[i * 2]     = c->xmm[i].u64[0];
        xmm[i * 2 + 1] = c->xmm[i].u64[1];
    }

#if defined(__aarch64__)
    tl_x86_host_call_arm64((void *)(uintptr_t)target, gp, xmm, stk + 2, 14);
#else
    /* Native x86_64 host path (used for local Linux unit testing). */
    typedef uint64_t (*HostFn)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
    gp[0] = ((HostFn)(uintptr_t)target)(gp[0], gp[1], gp[2], gp[3], gp[4], gp[5], gp[6], gp[7]);
#endif

    c->r[X86_RAX] = gp[0];
    c->r[X86_RDX] = gp[1];
    c->xmm[0].u64[0] = xmm[0];
    c->xmm[0].u64[1] = xmm[1];
    c->xmm[1].u64[0] = xmm[2];
    c->xmm[1].u64[1] = xmm[3];
    c->rip = ret_rip;
}

/* ---- Direct macOS BSD syscall fallback (0x0F 0x05) ---- */

static void handle_syscall(TlX86CPU *c) {
    uint64_t num = c->r[X86_RAX] & 0xFFFFFFu; /* strip macOS 0x2000000 BSD class */
    uint64_t a0 = c->r[X86_RDI], a1 = c->r[X86_RSI], a2 = c->r[X86_RDX];
    uint64_t a3 = c->r[X86_R10], a4 = c->r[X86_R8],  a5 = c->r[X86_R9];
    int64_t res = -ENOSYS;
    switch (num) {
    case 1: /* exit */
        c->r[X86_RAX] = a0;
        c->halted = 1;
        return;
    case 3: res = read((int)a0, (void *)(uintptr_t)a1, (size_t)a2); break;
    case 4: res = write((int)a0, (const void *)(uintptr_t)a1, (size_t)a2); break;
    case 5: res = open((const char *)(uintptr_t)a0, (int)a1, (mode_t)a2); break;
    case 6: res = close((int)a0); break;
    case 20: res = getpid(); break;
    case 73: res = munmap((void *)(uintptr_t)a0, (size_t)a1); break;
    case 74: res = mprotect((void *)(uintptr_t)a0, (size_t)a1, (int)a2); break;
    case 197: {
        void *p = mmap((void *)(uintptr_t)a0, (size_t)a1, (int)a2, (int)a3, (int)a4, (off_t)a5);
        res = (p == MAP_FAILED) ? -1 : (int64_t)(uintptr_t)p;
        break;
    }
    default:
        fprintf(stderr, "tl_x86: unsupported syscall %llu\n", (unsigned long long)num);
        res = -1;
        errno = ENOSYS;
        break;
    }
    if (res < 0) {
        c->rflags |= X86_CF;
        c->r[X86_RAX] = (uint64_t)errno;
    } else {
        c->rflags &= ~X86_CF;
        c->r[X86_RAX] = (uint64_t)res;
    }
}

/* ---- ALU / Shift helpers ---- */

static uint64_t do_alu(TlX86CPU *c, int op, uint64_t dst, uint64_t src, int sz) {
    switch (op & 7) {
    case 0: return alu_add(c, dst, src, 0, sz);
    case 1: { uint64_t r = mask_sz(dst | src, sz); flags_logic(c, r, sz); return r; }
    case 2: return alu_add(c, dst, src, (c->rflags & X86_CF) ? 1 : 0, sz);
    case 3: return alu_sub(c, dst, src, (c->rflags & X86_CF) ? 1 : 0, sz);
    case 4: { uint64_t r = mask_sz(dst & src, sz); flags_logic(c, r, sz); return r; }
    case 5: return alu_sub(c, dst, src, 0, sz);
    case 6: { uint64_t r = mask_sz(dst ^ src, sz); flags_logic(c, r, sz); return r; }
    case 7: (void)alu_sub(c, dst, src, 0, sz); return dst; /* CMP */
    }
    return dst;
}

static uint64_t do_shift(TlX86CPU *c, int op, uint64_t val, unsigned count, int sz) {
    unsigned bits = (unsigned)(sz * 8);
    count &= (sz == 8) ? 63u : 31u;
    if (count == 0) return val;
    uint64_t m = mask_sz(val, sz);
    uint64_t sign = 1ULL << (bits - 1);
    uint64_t res = m;
    int cf = (c->rflags & X86_CF) != 0;
    int of = (c->rflags & X86_OF) != 0;

    switch (op & 7) {
    case 0: { /* ROL */
        unsigned r = count % bits;
        res = r ? mask_sz((m << r) | (m >> (bits - r)), sz) : m;
        cf = (int)(res & 1);
        of = (int)(((res & sign) != 0) ^ cf);
        c->rflags &= ~(X86_CF | X86_OF);
        if (cf) c->rflags |= X86_CF;
        if (of) c->rflags |= X86_OF;
        return res;
    }
    case 1: { /* ROR */
        unsigned r = count % bits;
        res = r ? mask_sz((m >> r) | (m << (bits - r)), sz) : m;
        cf = (int)((res & sign) != 0);
        of = (int)(((res & sign) != 0) ^ ((res & (sign >> 1)) != 0));
        c->rflags &= ~(X86_CF | X86_OF);
        if (cf) c->rflags |= X86_CF;
        if (of) c->rflags |= X86_OF;
        return res;
    }
    case 2: { /* RCL */
        unsigned r = count % (bits + 1);
        for (unsigned i = 0; i < r; i++) {
            int msb = (m & sign) != 0;
            m = mask_sz((m << 1) | (uint64_t)cf, sz);
            cf = msb;
        }
        res = m;
        of = (int)(((res & sign) != 0) ^ cf);
        c->rflags &= ~(X86_CF | X86_OF);
        if (cf) c->rflags |= X86_CF;
        if (of) c->rflags |= X86_OF;
        return res;
    }
    case 3: { /* RCR */
        unsigned r = count % (bits + 1);
        of = (int)(((m & sign) != 0) ^ cf);
        for (unsigned i = 0; i < r; i++) {
            int lsb = (int)(m & 1);
            m = (m >> 1) | ((uint64_t)cf << (bits - 1));
            cf = lsb;
        }
        res = mask_sz(m, sz);
        c->rflags &= ~(X86_CF | X86_OF);
        if (cf) c->rflags |= X86_CF;
        if (of) c->rflags |= X86_OF;
        return res;
    }
    case 4: case 6: { /* SHL / SAL */
        cf = (count <= bits) ? (int)((m >> (bits - count)) & 1) : 0;
        res = (count < bits) ? mask_sz(m << count, sz) : 0;
        of = (int)(((res & sign) != 0) ^ cf);
        c->rflags &= ~(X86_CF | X86_OF);
        if (cf) c->rflags |= X86_CF;
        if (of) c->rflags |= X86_OF;
        flags_zsp(c, res, sz);
        return res;
    }
    case 5: { /* SHR */
        cf = (count <= bits) ? (int)((m >> (count - 1)) & 1) : 0;
        res = (count < bits) ? (m >> count) : 0;
        of = (int)((m & sign) != 0);
        c->rflags &= ~(X86_CF | X86_OF);
        if (cf) c->rflags |= X86_CF;
        if (of) c->rflags |= X86_OF;
        flags_zsp(c, res, sz);
        return res;
    }
    case 7: { /* SAR */
        int64_t sv = sext(m, sz);
        cf = (count < bits) ? (int)((sv >> (count - 1)) & 1) : (sv < 0 ? 1 : 0);
        res = (count < bits) ? mask_sz((uint64_t)(sv >> count), sz) : (sv < 0 ? mask_sz(~0ULL, sz) : 0);
        c->rflags &= ~(X86_CF | X86_OF);
        if (cf) c->rflags |= X86_CF;
        flags_zsp(c, res, sz);
        return res;
    }
    }
    return res;
}

/* ---- SSE / SSE2 / SSSE3 / SSE4 helpers ---- */

static inline int sse_cmp_f32(float a, float b, uint8_t pred) {
    int unord = isnan(a) || isnan(b);
    switch (pred & 7) {
    case 0: return !unord && a == b;
    case 1: return !unord && a < b;
    case 2: return !unord && a <= b;
    case 3: return unord;
    case 4: return unord || a != b;
    case 5: return unord || !(a < b);
    case 6: return unord || !(a <= b);
    case 7: return !unord;
    }
    return 0;
}

static inline int sse_cmp_f64(double a, double b, uint8_t pred) {
    int unord = isnan(a) || isnan(b);
    switch (pred & 7) {
    case 0: return !unord && a == b;
    case 1: return !unord && a < b;
    case 2: return !unord && a <= b;
    case 3: return unord;
    case 4: return unord || a != b;
    case 5: return unord || !(a < b);
    case 6: return unord || !(a <= b);
    case 7: return !unord;
    }
    return 0;
}

static inline double sse_round_f64(double v, uint8_t imm) {
    switch (imm & 3) {
    case 0: return rint(v);
    case 1: return floor(v);
    case 2: return ceil(v);
    case 3: return trunc(v);
    }
    return v;
}

static inline float sse_round_f32(float v, uint8_t imm) {
    switch (imm & 3) {
    case 0: return rintf(v);
    case 1: return floorf(v);
    case 2: return ceilf(v);
    case 3: return truncf(v);
    }
    return v;
}

static inline void set_ucomi_flags(TlX86CPU *c, double a, double b) {
    c->rflags &= ~(X86_ZF | X86_PF | X86_CF | X86_OF | X86_AF | X86_SF);
    if (isnan(a) || isnan(b)) {
        c->rflags |= (X86_ZF | X86_PF | X86_CF);
    } else if (a == b) {
        c->rflags |= X86_ZF;
    } else if (a < b) {
        c->rflags |= X86_CF;
    }
}

static int exec_0f38(TlX86CPU *c, const DecPrefix *p) {
    uint8_t op = fetch8(c);
    if (p->rep_f2 && (op == 0xF0 || op == 0xF1)) {
        /* CRC32 r32/r64, r/m8 or r/m16/32/64 */
        ModRM m = decode_modrm(c, p, 0);
        int sz = (op == 0xF0) ? 1 : op_size(p);
        uint64_t v = rm_read(c, p, &m, sz);
        uint32_t crc = (uint32_t)c->r[m.reg & 15];
        for (int b = 0; b < sz; b++) {
            crc ^= (uint8_t)((v >> (b * 8)) & 0xFFu);
            for (int k = 0; k < 8; k++) crc = (crc & 1) ? ((crc >> 1) ^ 0x82F63B78u) : (crc >> 1);
        }
        c->r[m.reg & 15] = crc;
        return 0;
    }
    ModRM m = decode_modrm(c, p, 0);
    TlXmm *d = &c->xmm[m.reg & 15];
    TlXmm s = xmm_rm_read(c, &m);
    switch (op) {
    case 0x00: { /* PSHUFB */
        TlXmm r = {0};
        for (int i = 0; i < 16; i++) r.u8[i] = (s.u8[i] & 0x80) ? 0 : d->u8[s.u8[i] & 15];
        *d = r;
        return 0;
    }
    case 0x17: { /* PTEST */
        uint64_t and0 = d->u64[0] & s.u64[0], and1 = d->u64[1] & s.u64[1];
        uint64_t nand0 = (~d->u64[0]) & s.u64[0], nand1 = (~d->u64[1]) & s.u64[1];
        c->rflags &= ~(X86_ZF | X86_CF | X86_OF | X86_AF | X86_SF | X86_PF);
        if ((and0 | and1) == 0) c->rflags |= X86_ZF;
        if ((nand0 | nand1) == 0) c->rflags |= X86_CF;
        return 0;
    }
    case 0x1C: for (int i = 0; i < 16; i++) d->i8[i]  = s.i8[i]  < 0 ? (int8_t)-s.i8[i]   : s.i8[i];  return 0; /* PABSB */
    case 0x1D: for (int i = 0; i < 8;  i++) d->i16[i] = s.i16[i] < 0 ? (int16_t)-s.i16[i] : s.i16[i]; return 0; /* PABSW */
    case 0x1E: for (int i = 0; i < 4;  i++) d->i32[i] = s.i32[i] < 0 ? (int32_t)-s.i32[i] : s.i32[i]; return 0; /* PABSD */
    case 0x20: for (int i = 0; i < 8; i++) d->i16[i] = (int16_t)s.i8[i];  return 0; /* PMOVSXBW */
    case 0x21: for (int i = 0; i < 4; i++) d->i32[i] = (int32_t)s.i8[i];  return 0; /* PMOVSXBD */
    case 0x22: for (int i = 0; i < 2; i++) d->i64[i] = (int64_t)s.i8[i];  return 0; /* PMOVSXBQ */
    case 0x23: for (int i = 0; i < 4; i++) d->i32[i] = (int32_t)s.i16[i]; return 0; /* PMOVSXWD */
    case 0x24: for (int i = 0; i < 2; i++) d->i64[i] = (int64_t)s.i16[i]; return 0; /* PMOVSXWQ */
    case 0x25: for (int i = 0; i < 2; i++) d->i64[i] = (int64_t)s.i32[i]; return 0; /* PMOVSXDQ */
    case 0x29: for (int i = 0; i < 2; i++) d->u64[i] = (d->u64[i] == s.u64[i]) ? ~0ULL : 0ULL; return 0; /* PCMPEQQ */
    case 0x30: for (int i = 0; i < 8; i++) d->u16[i] = s.u8[i];  return 0; /* PMOVZXBW */
    case 0x31: for (int i = 0; i < 4; i++) d->u32[i] = s.u8[i];  return 0; /* PMOVZXBD */
    case 0x32: for (int i = 0; i < 2; i++) d->u64[i] = s.u8[i];  return 0; /* PMOVZXBQ */
    case 0x33: for (int i = 0; i < 4; i++) d->u32[i] = s.u16[i]; return 0; /* PMOVZXWD */
    case 0x34: for (int i = 0; i < 2; i++) d->u64[i] = s.u16[i]; return 0; /* PMOVZXWQ */
    case 0x35: for (int i = 0; i < 2; i++) d->u64[i] = s.u32[i]; return 0; /* PMOVZXDQ */
    case 0x37: for (int i = 0; i < 2; i++) d->u64[i] = (d->i64[i] > s.i64[i]) ? ~0ULL : 0ULL; return 0; /* PCMPGTQ */
    case 0x38: for (int i = 0; i < 16; i++) d->i8[i]  = d->i8[i]  < s.i8[i]  ? d->i8[i]  : s.i8[i];  return 0; /* PMINSB */
    case 0x39: for (int i = 0; i < 4;  i++) d->i32[i] = d->i32[i] < s.i32[i] ? d->i32[i] : s.i32[i]; return 0; /* PMINSD */
    case 0x3A: for (int i = 0; i < 8;  i++) d->u16[i] = d->u16[i] < s.u16[i] ? d->u16[i] : s.u16[i]; return 0; /* PMINUW */
    case 0x3B: for (int i = 0; i < 4;  i++) d->u32[i] = d->u32[i] < s.u32[i] ? d->u32[i] : s.u32[i]; return 0; /* PMINUD */
    case 0x3C: for (int i = 0; i < 16; i++) d->i8[i]  = d->i8[i]  > s.i8[i]  ? d->i8[i]  : s.i8[i];  return 0; /* PMAXSB */
    case 0x3D: for (int i = 0; i < 4;  i++) d->i32[i] = d->i32[i] > s.i32[i] ? d->i32[i] : s.i32[i]; return 0; /* PMAXSD */
    case 0x3E: for (int i = 0; i < 8;  i++) d->u16[i] = d->u16[i] > s.u16[i] ? d->u16[i] : s.u16[i]; return 0; /* PMAXUW */
    case 0x3F: for (int i = 0; i < 4;  i++) d->u32[i] = d->u32[i] > s.u32[i] ? d->u32[i] : s.u32[i]; return 0; /* PMAXUD */
    case 0x40: for (int i = 0; i < 4;  i++) d->i32[i] *= s.i32[i]; return 0; /* PMULLD */
    case 0x10: { /* PBLENDVB (mask in xmm0) */
        for (int i = 0; i < 16; i++) if (c->xmm[0].u8[i] & 0x80) d->u8[i] = s.u8[i];
        return 0;
    }
    case 0x14: { /* BLENDVPS */
        for (int i = 0; i < 4; i++) if (c->xmm[0].u32[i] & 0x80000000u) d->u32[i] = s.u32[i];
        return 0;
    }
    case 0x15: { /* BLENDVPD */
        for (int i = 0; i < 2; i++) if (c->xmm[0].u64[i] & (1ULL << 63)) d->u64[i] = s.u64[i];
        return 0;
    }
    case 0xF0: case 0xF1: { /* MOVBE */
        int sz = op_size(p);
        if (op == 0xF0) {
            uint64_t v = m_read(m.ea, sz);
            uint64_t sw = (sz == 2) ? __builtin_bswap16((uint16_t)v) : (sz == 4) ? __builtin_bswap32((uint32_t)v) : __builtin_bswap64(v);
            r_write(c, m.reg, sz, p->has_rex, sw);
        } else {
            uint64_t v = r_read(c, m.reg, sz, p->has_rex);
            uint64_t sw = (sz == 2) ? __builtin_bswap16((uint16_t)v) : (sz == 4) ? __builtin_bswap32((uint32_t)v) : __builtin_bswap64(v);
            m_write(m.ea, sz, sw);
        }
        return 0;
    }
    }
    fprintf(stderr, "tl_x86: unimplemented 0F 38 %02X at rip=%#llx\n", op, (unsigned long long)c->rip);
    return -1;
}

static int exec_0f3a(TlX86CPU *c, const DecPrefix *p) {
    uint8_t op = fetch8(c);
    ModRM m = decode_modrm(c, p, 1);
    uint8_t imm = fetch8(c);
    TlXmm *d = &c->xmm[m.reg & 15];
    switch (op) {
    case 0x08: { TlXmm s = xmm_rm_read(c, &m); for (int i = 0; i < 4; i++) d->f32[i] = sse_round_f32(s.f32[i], imm); return 0; }
    case 0x09: { TlXmm s = xmm_rm_read(c, &m); for (int i = 0; i < 2; i++) d->f64[i] = sse_round_f64(s.f64[i], imm); return 0; }
    case 0x0A: { float v = m.is_mem ? *(const float *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f32[0]; d->f32[0] = sse_round_f32(v, imm); return 0; }
    case 0x0B: { double v = m.is_mem ? *(const double *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f64[0]; d->f64[0] = sse_round_f64(v, imm); return 0; }
    case 0x0C: { TlXmm s = xmm_rm_read(c, &m); for (int i = 0; i < 4; i++) if (imm & (1u << i)) d->u32[i] = s.u32[i]; return 0; }
    case 0x0D: { TlXmm s = xmm_rm_read(c, &m); for (int i = 0; i < 2; i++) if (imm & (1u << i)) d->u64[i] = s.u64[i]; return 0; }
    case 0x0E: { TlXmm s = xmm_rm_read(c, &m); for (int i = 0; i < 8; i++) if (imm & (1u << i)) d->u16[i] = s.u16[i]; return 0; }
    case 0x0F: { /* PALIGNR */
        TlXmm s = xmm_rm_read(c, &m);
        uint8_t cat[32];
        memcpy(cat, s.u8, 16);
        memcpy(cat + 16, d->u8, 16);
        for (int i = 0; i < 16; i++) d->u8[i] = (i + imm < 32) ? cat[i + imm] : 0;
        return 0;
    }
    case 0x14: { uint8_t v = d->u8[imm & 15]; if (m.is_mem) m_write(m.ea, 1, v); else r_write(c, m.rm, 4, p->has_rex, v); return 0; } /* PEXTRB */
    case 0x15: { uint16_t v = d->u16[imm & 7]; if (m.is_mem) m_write(m.ea, 2, v); else r_write(c, m.rm, 4, p->has_rex, v); return 0; } /* PEXTRW */
    case 0x16: { /* PEXTRD / PEXTRQ */
        if (rex_w(p)) rm_write(c, p, &m, 8, d->u64[imm & 1]);
        else rm_write(c, p, &m, 4, d->u32[imm & 3]);
        return 0;
    }
    case 0x17: { rm_write(c, p, &m, 4, d->u32[imm & 3]); return 0; } /* EXTRACTPS */
    case 0x20: { uint8_t v = (uint8_t)rm_read(c, p, &m, 1); d->u8[imm & 15] = v; return 0; } /* PINSRB */
    case 0x21: { /* INSERTPS */
        uint32_t src = m.is_mem ? (uint32_t)m_read(m.ea, 4) : c->xmm[m.rm & 15].u32[(imm >> 6) & 3];
        d->u32[(imm >> 4) & 3] = src;
        for (int i = 0; i < 4; i++) if (imm & (1u << i)) d->u32[i] = 0;
        return 0;
    }
    case 0x22: { /* PINSRD / PINSRQ */
        if (rex_w(p)) d->u64[imm & 1] = rm_read(c, p, &m, 8);
        else d->u32[imm & 3] = (uint32_t)rm_read(c, p, &m, 4);
        return 0;
    }
    case 0x40: { /* DPPS */
        TlXmm s = xmm_rm_read(c, &m);
        float sum = 0.0f;
        for (int i = 0; i < 4; i++) if (imm & (1u << (4 + i))) sum += d->f32[i] * s.f32[i];
        for (int i = 0; i < 4; i++) d->f32[i] = (imm & (1u << i)) ? sum : 0.0f;
        return 0;
    }
    case 0x41: { /* DPPD */
        TlXmm s = xmm_rm_read(c, &m);
        double sum = 0.0;
        for (int i = 0; i < 2; i++) if (imm & (1u << (4 + i))) sum += d->f64[i] * s.f64[i];
        for (int i = 0; i < 2; i++) d->f64[i] = (imm & (1u << i)) ? sum : 0.0;
        return 0;
    }
    }
    fprintf(stderr, "tl_x86: unimplemented 0F 3A %02X at rip=%#llx\n", op, (unsigned long long)c->rip);
    return -1;
}

/* ---- Two-byte 0x0F opcodes ---- */

static int exec_0f(TlX86CPU *c, const DecPrefix *p) {
    uint8_t op = fetch8(c);
    int sz = op_size(p);

    if (op == 0x38) return exec_0f38(c, p);
    if (op == 0x3A) return exec_0f3a(c, p);

    /* Jcc rel32 */
    if ((op & 0xF0) == 0x80) {
        int32_t rel = (int32_t)fetch32(c);
        if (cond_eval(c, op & 0xF)) c->rip += (int64_t)rel;
        return 0;
    }
    /* SETcc r/m8 */
    if ((op & 0xF0) == 0x90) {
        ModRM m = decode_modrm(c, p, 0);
        rm_write(c, p, &m, 1, cond_eval(c, op & 0xF) ? 1 : 0);
        return 0;
    }
    /* CMOVcc r, r/m */
    if ((op & 0xF0) == 0x40) {
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = rm_read(c, p, &m, sz);
        if (cond_eval(c, op & 0xF)) r_write(c, m.reg, sz, p->has_rex, v);
        else if (sz == 4) c->r[m.reg & 15] = (uint32_t)c->r[m.reg & 15]; /* x86_64 CMOVcc32 always zeroes upper 32 bits! */
        return 0;
    }
    /* BSWAP r32/r64 */
    if ((op & 0xF8) == 0xC8) {
        int reg = (op & 7) | rex_b(p);
        if (rex_w(p)) c->r[reg] = __builtin_bswap64(c->r[reg]);
        else c->r[reg] = __builtin_bswap32((uint32_t)c->r[reg]);
        return 0;
    }

    switch (op) {
    case 0x05: handle_syscall(c); return 0;
    case 0x0B: /* UD2 */
        fprintf(stderr, "tl_x86: UD2 trap at rip=%#llx\n", (unsigned long long)(c->rip - 2));
        c->fault = 1; c->halted = 1;
        return 0;
    case 0x18: case 0x19: case 0x1A: case 0x1B: case 0x1C: case 0x1D: case 0x1E: case 0x1F: {
        /* PREFETCH / NOP / ENDBR64 */
        (void)decode_modrm(c, p, 0);
        return 0;
    }
    case 0x31: { /* RDTSC */
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        uint64_t t = (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
        c->r[X86_RAX] = (uint32_t)t;
        c->r[X86_RDX] = (uint32_t)(t >> 32);
        return 0;
    }
    case 0xA2: { /* CPUID: report clean x86_64 + SSE4.2 (no AVX) */
        uint32_t leaf = (uint32_t)c->r[X86_RAX];
        if (leaf == 0) {
            c->r[X86_RAX] = 1;
            c->r[X86_RBX] = 0x756e6547u; /* "Genu" */
            c->r[X86_RDX] = 0x49656e69u; /* "ineI" */
            c->r[X86_RCX] = 0x6c65746eu; /* "ntel" */
        } else if (leaf == 1) {
            c->r[X86_RAX] = 0x000306C3u;
            c->r[X86_RBX] = 0x00010800u;
            c->r[X86_RCX] = (1u << 0) | (1u << 9) | (1u << 13) | (1u << 19) | (1u << 20) | (1u << 23); /* SSE3,SSSE3,CMPXCHG16B,SSE4.1,SSE4.2,POPCNT */
            c->r[X86_RDX] = (1u << 0) | (1u << 4) | (1u << 8) | (1u << 15) | (1u << 23) | (1u << 24) | (1u << 25) | (1u << 26); /* FPU,TSC,CX8,CMOV,MMX,FXSR,SSE,SSE2 */
        } else {
            c->r[X86_RAX] = c->r[X86_RBX] = c->r[X86_RCX] = c->r[X86_RDX] = 0;
        }
        return 0;
    }
    case 0xAE: { /* LFENCE/MFENCE/SFENCE/LDMXCSR/STMXCSR */
        ModRM m = decode_modrm(c, p, 0);
        int g = m.reg & 7;
        if (m.is_mem) {
            if (g == 2) c->mxcsr = (uint32_t)m_read(m.ea, 4);
            else if (g == 3) m_write(m.ea, 4, c->mxcsr);
        } else {
            __sync_synchronize();
        }
        return 0;
    }
    case 0xAF: { /* IMUL r, r/m */
        ModRM m = decode_modrm(c, p, 0);
        int64_t a = sext(r_read(c, m.reg, sz, p->has_rex), sz);
        int64_t b = sext(rm_read(c, p, &m, sz), sz);
        __int128 prod = (__int128)a * (__int128)b;
        uint64_t res = mask_sz((uint64_t)prod, sz);
        r_write(c, m.reg, sz, p->has_rex, res);
        int ovf = ((__int128)sext(res, sz) != prod);
        c->rflags &= ~(X86_CF | X86_OF);
        if (ovf) c->rflags |= (X86_CF | X86_OF);
        return 0;
    }
    case 0xB6: { /* MOVZX r, r/m8 */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = rm_read(c, p, &m, 1) & 0xFFu;
        r_write(c, m.reg, sz, p->has_rex, v);
        return 0;
    }
    case 0xB7: { /* MOVZX r, r/m16 */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = rm_read(c, p, &m, 2) & 0xFFFFu;
        r_write(c, m.reg, sz, p->has_rex, v);
        return 0;
    }
    case 0xBE: { /* MOVSX r, r/m8 */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = (uint64_t)(int64_t)(int8_t)rm_read(c, p, &m, 1);
        r_write(c, m.reg, sz, p->has_rex, v);
        return 0;
    }
    case 0xBF: { /* MOVSX r, r/m16 */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = (uint64_t)(int64_t)(int16_t)rm_read(c, p, &m, 2);
        r_write(c, m.reg, sz, p->has_rex, v);
        return 0;
    }
    case 0xB8: { /* POPCNT (F3 0F B8) */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = mask_sz(rm_read(c, p, &m, sz), sz);
        uint64_t cnt = (uint64_t)__builtin_popcountll(v);
        r_write(c, m.reg, sz, p->has_rex, cnt);
        c->rflags &= ~(X86_CF | X86_OF | X86_SF | X86_AF | X86_PF | X86_ZF);
        if (v == 0) c->rflags |= X86_ZF;
        return 0;
    }
    case 0xBC: { /* BSF / TZCNT */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = mask_sz(rm_read(c, p, &m, sz), sz);
        c->rflags &= ~(X86_ZF | X86_CF);
        if (v == 0) {
            c->rflags |= p->rep_f3 ? X86_CF : X86_ZF;
            if (p->rep_f3) r_write(c, m.reg, sz, p->has_rex, (uint64_t)(sz * 8));
        } else {
            uint64_t idx = (uint64_t)__builtin_ctzll(v);
            r_write(c, m.reg, sz, p->has_rex, idx);
            if (p->rep_f3 && idx == 0) c->rflags |= X86_ZF;
        }
        return 0;
    }
    case 0xBD: { /* BSR / LZCNT */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t v = mask_sz(rm_read(c, p, &m, sz), sz);
        c->rflags &= ~(X86_ZF | X86_CF);
        if (v == 0) {
            c->rflags |= p->rep_f3 ? X86_CF : X86_ZF;
            if (p->rep_f3) r_write(c, m.reg, sz, p->has_rex, (uint64_t)(sz * 8));
        } else {
            uint64_t msb = (uint64_t)(63 - __builtin_clzll(v));
            uint64_t res = p->rep_f3 ? ((uint64_t)(sz * 8 - 1) - msb) : msb;
            r_write(c, m.reg, sz, p->has_rex, res);
            if (p->rep_f3 && res == 0) c->rflags |= X86_ZF;
        }
        return 0;
    }
    case 0xA3: case 0xAB: case 0xB3: case 0xBB: case 0xBA: { /* BT, BTS, BTR, BTC */
        int is_imm = (op == 0xBA);
        ModRM m = decode_modrm(c, p, is_imm ? 1 : 0);
        int sub = is_imm ? (m.reg & 7) : (op == 0xA3 ? 4 : op == 0xAB ? 5 : op == 0xB3 ? 6 : 7);
        int64_t bit = is_imm ? (int64_t)fetch8(c) : sext(r_read(c, m.reg, sz, p->has_rex), sz);
        unsigned bits = (unsigned)(sz * 8);
        uint64_t idx = (uint64_t)bit & (bits - 1);
        uint64_t addr = m.ea;
        if (m.is_mem && !is_imm) {
            int64_t byte_off = (bit >= 0) ? (bit / 8) : ((bit - 7) / 8);
            addr += (uint64_t)(byte_off & ~(int64_t)(sz - 1));
        }
        uint64_t val = m.is_mem ? m_read(addr, sz) : r_read(c, m.rm, sz, p->has_rex);
        int old_bit = (int)((val >> idx) & 1);
        c->rflags = (c->rflags & ~X86_CF) | (old_bit ? X86_CF : 0);
        if (sub == 5) val |= (1ULL << idx);
        else if (sub == 6) val &= ~(1ULL << idx);
        else if (sub == 7) val ^= (1ULL << idx);
        if (sub != 4) {
            if (m.is_mem) m_write(addr, sz, val);
            else r_write(c, m.rm, sz, p->has_rex, val);
        }
        return 0;
    }
    case 0xA4: case 0xA5: case 0xAC: case 0xAD: { /* SHLD / SHRD */
        int is_imm = (op == 0xA4 || op == 0xAC);
        ModRM m = decode_modrm(c, p, is_imm ? 1 : 0);
        unsigned cnt = is_imm ? fetch8(c) : (unsigned)(c->r[X86_RCX] & 0xFFu);
        unsigned bits = (unsigned)(sz * 8);
        cnt &= (sz == 8) ? 63u : 31u;
        if (cnt == 0) return 0;
        uint64_t dst = mask_sz(rm_read(c, p, &m, sz), sz);
        uint64_t src = mask_sz(r_read(c, m.reg, sz, p->has_rex), sz);
        uint64_t res = 0;
        int cf = 0;
        if (op == 0xA4 || op == 0xA5) { /* SHLD */
            if (cnt < bits) {
                cf = (int)((dst >> (bits - cnt)) & 1);
                res = mask_sz((dst << cnt) | (src >> (bits - cnt)), sz);
            } else {
                cf = (int)((src >> (2 * bits - cnt)) & 1);
                res = mask_sz(src << (cnt - bits), sz);
            }
        } else { /* SHRD */
            if (cnt < bits) {
                cf = (int)((dst >> (cnt - 1)) & 1);
                res = mask_sz((dst >> cnt) | (src << (bits - cnt)), sz);
            } else {
                cf = (int)((src >> (cnt - bits - 1)) & 1);
                res = mask_sz(src >> (cnt - bits), sz);
            }
        }
        rm_write(c, p, &m, sz, res);
        c->rflags = (c->rflags & ~X86_CF) | (cf ? X86_CF : 0);
        flags_zsp(c, res, sz);
        return 0;
    }
    case 0xB0: case 0xB1: { /* CMPXCHG */
        int osz = (op == 0xB0) ? 1 : sz;
        ModRM m = decode_modrm(c, p, 0);
        uint64_t acc = r_read(c, X86_RAX, osz, p->has_rex);
        uint64_t dst = rm_read(c, p, &m, osz);
        (void)alu_sub(c, acc, dst, 0, osz);
        if (mask_sz(acc, osz) == mask_sz(dst, osz)) {
            rm_write(c, p, &m, osz, r_read(c, m.reg, osz, p->has_rex));
            c->rflags |= X86_ZF;
        } else {
            r_write(c, X86_RAX, osz, p->has_rex, dst);
            c->rflags &= ~X86_ZF;
        }
        return 0;
    }
    case 0xC0: case 0xC1: { /* XADD */
        int osz = (op == 0xC0) ? 1 : sz;
        ModRM m = decode_modrm(c, p, 0);
        uint64_t dst = rm_read(c, p, &m, osz);
        uint64_t src = r_read(c, m.reg, osz, p->has_rex);
        uint64_t res = alu_add(c, dst, src, 0, osz);
        rm_write(c, p, &m, osz, res);
        r_write(c, m.reg, osz, p->has_rex, dst);
        return 0;
    }
    case 0xC7: { /* CMPXCHG8B / CMPXCHG16B / RDRAND */
        ModRM m = decode_modrm(c, p, 0);
        if (m.is_mem && (m.reg & 7) == 1) {
            if (rex_w(p)) {
                uint64_t lo = m_read(m.ea, 8), hi = m_read(m.ea + 8, 8);
                if (lo == c->r[X86_RAX] && hi == c->r[X86_RDX]) {
                    m_write(m.ea, 8, c->r[X86_RBX]);
                    m_write(m.ea + 8, 8, c->r[X86_RCX]);
                    c->rflags |= X86_ZF;
                } else {
                    c->r[X86_RAX] = lo;
                    c->r[X86_RDX] = hi;
                    c->rflags &= ~X86_ZF;
                }
            } else {
                uint32_t lo = (uint32_t)m_read(m.ea, 4), hi = (uint32_t)m_read(m.ea + 4, 4);
                if (lo == (uint32_t)c->r[X86_RAX] && hi == (uint32_t)c->r[X86_RDX]) {
                    m_write(m.ea, 4, (uint32_t)c->r[X86_RBX]);
                    m_write(m.ea + 4, 4, (uint32_t)c->r[X86_RCX]);
                    c->rflags |= X86_ZF;
                } else {
                    c->r[X86_RAX] = lo;
                    c->r[X86_RDX] = hi;
                    c->rflags &= ~X86_ZF;
                }
            }
            return 0;
        }
        /* RDRAND / RDSEED */
        uint64_t rnd = ((uint64_t)rand() << 32) ^ (uint64_t)rand();
        r_write(c, m.rm, sz, p->has_rex, rnd);
        c->rflags |= X86_CF;
        return 0;
    }

    /* ---- SSE / SSE2 Moves ---- */
    case 0x10: { /* MOVUPS / MOVUPD / MOVSS / MOVSD (load) */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15];
        if (p->rep_f3) {
            if (m.is_mem) { memset(d, 0, 16); memcpy(&d->u32[0], (const void *)(uintptr_t)m.ea, 4); }
            else d->u32[0] = c->xmm[m.rm & 15].u32[0];
        } else if (p->rep_f2) {
            if (m.is_mem) { memset(d, 0, 16); memcpy(&d->u64[0], (const void *)(uintptr_t)m.ea, 8); }
            else d->u64[0] = c->xmm[m.rm & 15].u64[0];
        } else {
            *d = xmm_rm_read(c, &m);
        }
        return 0;
    }
    case 0x11: { /* MOVUPS / MOVUPD / MOVSS / MOVSD (store) */
        ModRM m = decode_modrm(c, p, 0);
        const TlXmm *s = &c->xmm[m.reg & 15];
        if (p->rep_f3) {
            if (m.is_mem) m_write(m.ea, 4, s->u32[0]);
            else c->xmm[m.rm & 15].u32[0] = s->u32[0];
        } else if (p->rep_f2) {
            if (m.is_mem) m_write(m.ea, 8, s->u64[0]);
            else c->xmm[m.rm & 15].u64[0] = s->u64[0];
        } else {
            if (m.is_mem) m_write128(m.ea, s);
            else c->xmm[m.rm & 15] = *s;
        }
        return 0;
    }
    case 0x12: { /* MOVLPS/MOVLPD (mem), MOVHLPS (reg), MOVSLDUP (F3), MOVDDUP (F2) */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15];
        if (p->rep_f3) {
            TlXmm s = xmm_rm_read(c, &m);
            d->u32[0] = d->u32[1] = s.u32[0];
            d->u32[2] = d->u32[3] = s.u32[2];
        } else if (p->rep_f2) {
            uint64_t lo = m.is_mem ? m_read(m.ea, 8) : c->xmm[m.rm & 15].u64[0];
            d->u64[0] = d->u64[1] = lo;
        } else if (m.is_mem) {
            d->u64[0] = m_read(m.ea, 8);
        } else {
            d->u64[0] = c->xmm[m.rm & 15].u64[1];
        }
        return 0;
    }
    case 0x13: { /* MOVLPS/MOVLPD store */
        ModRM m = decode_modrm(c, p, 0);
        if (m.is_mem) m_write(m.ea, 8, c->xmm[m.reg & 15].u64[0]);
        return 0;
    }
    case 0x14: { /* UNPCKLPS / UNPCKLPD */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15], s = xmm_rm_read(c, &m), r;
        if (p->op66) { r.u64[0] = d->u64[0]; r.u64[1] = s.u64[0]; }
        else { r.u32[0] = d->u32[0]; r.u32[1] = s.u32[0]; r.u32[2] = d->u32[1]; r.u32[3] = s.u32[1]; }
        *d = r;
        return 0;
    }
    case 0x15: { /* UNPCKHPS / UNPCKHPD */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15], s = xmm_rm_read(c, &m), r;
        if (p->op66) { r.u64[0] = d->u64[1]; r.u64[1] = s.u64[1]; }
        else { r.u32[0] = d->u32[2]; r.u32[1] = s.u32[2]; r.u32[2] = d->u32[3]; r.u32[3] = s.u32[3]; }
        *d = r;
        return 0;
    }
    case 0x16: { /* MOVHPS/MOVHPD (mem), MOVLHPS (reg), MOVSHDUP (F3) */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15];
        if (p->rep_f3) {
            TlXmm s = xmm_rm_read(c, &m);
            d->u32[0] = d->u32[1] = s.u32[1];
            d->u32[2] = d->u32[3] = s.u32[3];
        } else if (m.is_mem) {
            d->u64[1] = m_read(m.ea, 8);
        } else {
            d->u64[1] = c->xmm[m.rm & 15].u64[0];
        }
        return 0;
    }
    case 0x17: { /* MOVHPS/MOVHPD store */
        ModRM m = decode_modrm(c, p, 0);
        if (m.is_mem) m_write(m.ea, 8, c->xmm[m.reg & 15].u64[1]);
        return 0;
    }
    case 0x28: case 0x6F: { /* MOVAPS / MOVAPD / MOVDQA / MOVDQU (load) */
        ModRM m = decode_modrm(c, p, 0);
        c->xmm[m.reg & 15] = xmm_rm_read(c, &m);
        return 0;
    }
    case 0x29: case 0x2B: case 0x7F: case 0xE7: { /* MOVAPS/APD/NTPS/NTPD/DQA/DQU/NTDQ (store) */
        ModRM m = decode_modrm(c, p, 0);
        if (m.is_mem) m_write128(m.ea, &c->xmm[m.reg & 15]);
        else c->xmm[m.rm & 15] = c->xmm[m.reg & 15];
        return 0;
    }
    case 0x6E: { /* MOVD / MOVQ xmm, r/m32|64 */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15];
        memset(d, 0, 16);
        if (rex_w(p)) d->u64[0] = rm_read(c, p, &m, 8);
        else d->u32[0] = (uint32_t)rm_read(c, p, &m, 4);
        return 0;
    }
    case 0x7E: { /* F3: MOVQ xmm, xmm/m64; 66: MOVD/MOVQ r/m, xmm */
        ModRM m = decode_modrm(c, p, 0);
        if (p->rep_f3) {
            uint64_t lo = m.is_mem ? m_read(m.ea, 8) : c->xmm[m.rm & 15].u64[0];
            memset(&c->xmm[m.reg & 15], 0, 16);
            c->xmm[m.reg & 15].u64[0] = lo;
        } else {
            if (rex_w(p)) rm_write(c, p, &m, 8, c->xmm[m.reg & 15].u64[0]);
            else rm_write(c, p, &m, 4, c->xmm[m.reg & 15].u32[0]);
        }
        return 0;
    }
    case 0xD6: { /* 66: MOVQ xmm/m64, xmm */
        ModRM m = decode_modrm(c, p, 0);
        uint64_t lo = c->xmm[m.reg & 15].u64[0];
        if (m.is_mem) m_write(m.ea, 8, lo);
        else { memset(&c->xmm[m.rm & 15], 0, 16); c->xmm[m.rm & 15].u64[0] = lo; }
        return 0;
    }
    case 0x50: { /* MOVMSKPS / MOVMSKPD */
        ModRM m = decode_modrm(c, p, 0);
        const TlXmm *s = &c->xmm[m.rm & 15];
        uint32_t mask = 0;
        if (p->op66) {
            for (int i = 0; i < 2; i++) if (s->u64[i] >> 63) mask |= (1u << i);
        } else {
            for (int i = 0; i < 4; i++) if (s->u32[i] >> 31) mask |= (1u << i);
        }
        c->r[m.reg & 15] = mask;
        return 0;
    }
    case 0xD7: { /* PMOVMSKB */
        ModRM m = decode_modrm(c, p, 0);
        const TlXmm *s = &c->xmm[m.rm & 15];
        uint32_t mask = 0;
        for (int i = 0; i < 16; i++) if (s->u8[i] & 0x80) mask |= (1u << i);
        c->r[m.reg & 15] = mask;
        return 0;
    }

    /* ---- SSE FP Comparisons & Conversions ---- */
    case 0x2E: case 0x2F: { /* UCOMISS/UCOMISD/COMISS/COMISD */
        ModRM m = decode_modrm(c, p, 0);
        if (p->op66) {
            double a = c->xmm[m.reg & 15].f64[0];
            double b = m.is_mem ? *(const double *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f64[0];
            set_ucomi_flags(c, a, b);
        } else {
            float a = c->xmm[m.reg & 15].f32[0];
            float b = m.is_mem ? *(const float *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f32[0];
            set_ucomi_flags(c, (double)a, (double)b);
        }
        return 0;
    }
    case 0x2A: { /* CVTSI2SS / CVTSI2SD */
        ModRM m = decode_modrm(c, p, 0);
        int isz = rex_w(p) ? 8 : 4;
        int64_t iv = sext(rm_read(c, p, &m, isz), isz);
        if (p->rep_f3) c->xmm[m.reg & 15].f32[0] = (float)iv;
        else if (p->rep_f2) c->xmm[m.reg & 15].f64[0] = (double)iv;
        return 0;
    }
    case 0x2C: case 0x2D: { /* CVTTSS2SI / CVTTSD2SI / CVTSS2SI / CVTSD2SI */
        ModRM m = decode_modrm(c, p, 0);
        int osz = rex_w(p) ? 8 : 4;
        int64_t iv = 0;
        if (p->rep_f3) {
            float fv = m.is_mem ? *(const float *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f32[0];
            iv = (op == 0x2C) ? (int64_t)fv : (int64_t)llrintf(fv);
        } else if (p->rep_f2) {
            double dv = m.is_mem ? *(const double *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f64[0];
            iv = (op == 0x2C) ? (int64_t)dv : (int64_t)llrint(dv);
        }
        r_write(c, m.reg, osz, p->has_rex, (uint64_t)iv);
        return 0;
    }
    case 0x5A: { /* CVTSS2SD / CVTSD2SS / CVTPS2PD / CVTPD2PS */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15];
        if (p->rep_f3) {
            float fv = m.is_mem ? *(const float *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f32[0];
            d->f64[0] = (double)fv;
        } else if (p->rep_f2) {
            double dv = m.is_mem ? *(const double *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f64[0];
            d->f32[0] = (float)dv;
        } else if (p->op66) {
            TlXmm s = xmm_rm_read(c, &m);
            d->f32[0] = (float)s.f64[0]; d->f32[1] = (float)s.f64[1];
            d->u32[2] = d->u32[3] = 0;
        } else {
            uint64_t raw = m.is_mem ? m_read(m.ea, 8) : c->xmm[m.rm & 15].u64[0];
            float f[2];
            memcpy(f, &raw, 8);
            d->f64[0] = (double)f[0]; d->f64[1] = (double)f[1];
        }
        return 0;
    }
    case 0x5B: { /* CVTDQ2PS / CVTPS2DQ / CVTTPS2DQ */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15], s = xmm_rm_read(c, &m);
        if (p->rep_f3) { for (int i = 0; i < 4; i++) d->i32[i] = (int32_t)s.f32[i]; }
        else if (p->op66) { for (int i = 0; i < 4; i++) d->i32[i] = (int32_t)lrintf(s.f32[i]); }
        else { for (int i = 0; i < 4; i++) d->f32[i] = (float)s.i32[i]; }
        return 0;
    }
    case 0xE6: { /* CVTTPD2DQ / CVTDQ2PD / CVTPD2DQ */
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15];
        if (p->rep_f3) {
            uint64_t raw = m.is_mem ? m_read(m.ea, 8) : c->xmm[m.rm & 15].u64[0];
            int32_t v[2]; memcpy(v, &raw, 8);
            d->f64[0] = (double)v[0]; d->f64[1] = (double)v[1];
        } else if (p->op66) {
            TlXmm s = xmm_rm_read(c, &m);
            d->i32[0] = (int32_t)s.f64[0]; d->i32[1] = (int32_t)s.f64[1]; d->u64[1] = 0;
        } else if (p->rep_f2) {
            TlXmm s = xmm_rm_read(c, &m);
            d->i32[0] = (int32_t)lrint(s.f64[0]); d->i32[1] = (int32_t)lrint(s.f64[1]); d->u64[1] = 0;
        }
        return 0;
    }

    /* ---- SSE FP Arithmetic & Bitwise ---- */
    case 0x51: case 0x52: case 0x53: case 0x58: case 0x59: case 0x5C: case 0x5D: case 0x5E: case 0x5F: {
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15];
        if (p->rep_f3) { /* scalar float */
            float a = d->f32[0];
            float b = m.is_mem ? *(const float *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f32[0];
            switch (op) {
            case 0x51: d->f32[0] = sqrtf(b); break;
            case 0x52: d->f32[0] = 1.0f / sqrtf(b); break;
            case 0x53: d->f32[0] = 1.0f / b; break;
            case 0x58: d->f32[0] = a + b; break;
            case 0x59: d->f32[0] = a * b; break;
            case 0x5C: d->f32[0] = a - b; break;
            case 0x5D: d->f32[0] = (a < b) ? a : b; break;
            case 0x5E: d->f32[0] = a / b; break;
            case 0x5F: d->f32[0] = (a > b) ? a : b; break;
            }
        } else if (p->rep_f2) { /* scalar double */
            double a = d->f64[0];
            double b = m.is_mem ? *(const double *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f64[0];
            switch (op) {
            case 0x51: d->f64[0] = sqrt(b); break;
            case 0x58: d->f64[0] = a + b; break;
            case 0x59: d->f64[0] = a * b; break;
            case 0x5C: d->f64[0] = a - b; break;
            case 0x5D: d->f64[0] = (a < b) ? a : b; break;
            case 0x5E: d->f64[0] = a / b; break;
            case 0x5F: d->f64[0] = (a > b) ? a : b; break;
            }
        } else if (p->op66) { /* packed double */
            TlXmm s = xmm_rm_read(c, &m);
            for (int i = 0; i < 2; i++) {
                double a = d->f64[i], b = s.f64[i];
                switch (op) {
                case 0x51: d->f64[i] = sqrt(b); break;
                case 0x58: d->f64[i] = a + b; break;
                case 0x59: d->f64[i] = a * b; break;
                case 0x5C: d->f64[i] = a - b; break;
                case 0x5D: d->f64[i] = (a < b) ? a : b; break;
                case 0x5E: d->f64[i] = a / b; break;
                case 0x5F: d->f64[i] = (a > b) ? a : b; break;
                }
            }
        } else { /* packed float */
            TlXmm s = xmm_rm_read(c, &m);
            for (int i = 0; i < 4; i++) {
                float a = d->f32[i], b = s.f32[i];
                switch (op) {
                case 0x51: d->f32[i] = sqrtf(b); break;
                case 0x52: d->f32[i] = 1.0f / sqrtf(b); break;
                case 0x53: d->f32[i] = 1.0f / b; break;
                case 0x58: d->f32[i] = a + b; break;
                case 0x59: d->f32[i] = a * b; break;
                case 0x5C: d->f32[i] = a - b; break;
                case 0x5D: d->f32[i] = (a < b) ? a : b; break;
                case 0x5E: d->f32[i] = a / b; break;
                case 0x5F: d->f32[i] = (a > b) ? a : b; break;
                }
            }
        }
        return 0;
    }
    case 0x54: case 0xDB: { ModRM m = decode_modrm(c, p, 0); TlXmm s = xmm_rm_read(c, &m); c->xmm[m.reg&15].u64[0] &= s.u64[0]; c->xmm[m.reg&15].u64[1] &= s.u64[1]; return 0; }
    case 0x55: case 0xDF: { ModRM m = decode_modrm(c, p, 0); TlXmm s = xmm_rm_read(c, &m); c->xmm[m.reg&15].u64[0] = ~c->xmm[m.reg&15].u64[0] & s.u64[0]; c->xmm[m.reg&15].u64[1] = ~c->xmm[m.reg&15].u64[1] & s.u64[1]; return 0; }
    case 0x56: case 0xEB: { ModRM m = decode_modrm(c, p, 0); TlXmm s = xmm_rm_read(c, &m); c->xmm[m.reg&15].u64[0] |= s.u64[0]; c->xmm[m.reg&15].u64[1] |= s.u64[1]; return 0; }
    case 0x57: case 0xEF: { ModRM m = decode_modrm(c, p, 0); TlXmm s = xmm_rm_read(c, &m); c->xmm[m.reg&15].u64[0] ^= s.u64[0]; c->xmm[m.reg&15].u64[1] ^= s.u64[1]; return 0; }
    case 0xC2: { /* CMPPS/PD/SS/SD */
        ModRM m = decode_modrm(c, p, 1);
        uint8_t pred = fetch8(c);
        TlXmm *d = &c->xmm[m.reg & 15];
        if (p->rep_f3) {
            float b = m.is_mem ? *(const float *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f32[0];
            d->u32[0] = sse_cmp_f32(d->f32[0], b, pred) ? ~0u : 0u;
        } else if (p->rep_f2) {
            double b = m.is_mem ? *(const double *)(uintptr_t)m.ea : c->xmm[m.rm & 15].f64[0];
            d->u64[0] = sse_cmp_f64(d->f64[0], b, pred) ? ~0ULL : 0ULL;
        } else if (p->op66) {
            TlXmm s = xmm_rm_read(c, &m);
            for (int i = 0; i < 2; i++) d->u64[i] = sse_cmp_f64(d->f64[i], s.f64[i], pred) ? ~0ULL : 0ULL;
        } else {
            TlXmm s = xmm_rm_read(c, &m);
            for (int i = 0; i < 4; i++) d->u32[i] = sse_cmp_f32(d->f32[i], s.f32[i], pred) ? ~0u : 0u;
        }
        return 0;
    }

    /* ---- SSE2 Packed Integer ---- */
    case 0x60: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; for (int i=0;i<8;i++){r.u8[2*i]=d->u8[i];r.u8[2*i+1]=s.u8[i];} *d=r; return 0; }
    case 0x61: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; for (int i=0;i<4;i++){r.u16[2*i]=d->u16[i];r.u16[2*i+1]=s.u16[i];} *d=r; return 0; }
    case 0x62: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; for (int i=0;i<2;i++){r.u32[2*i]=d->u32[i];r.u32[2*i+1]=s.u32[i];} *d=r; return 0; }
    case 0x68: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; for (int i=0;i<8;i++){r.u8[2*i]=d->u8[8+i];r.u8[2*i+1]=s.u8[8+i];} *d=r; return 0; }
    case 0x69: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; for (int i=0;i<4;i++){r.u16[2*i]=d->u16[4+i];r.u16[2*i+1]=s.u16[4+i];} *d=r; return 0; }
    case 0x6A: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; for (int i=0;i<2;i++){r.u32[2*i]=d->u32[2+i];r.u32[2*i+1]=s.u32[2+i];} *d=r; return 0; }
    case 0x6C: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; r.u64[0]=d->u64[0]; r.u64[1]=s.u64[0]; *d=r; return 0; }
    case 0x6D: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r; r.u64[0]=d->u64[1]; r.u64[1]=s.u64[1]; *d=r; return 0; }
    case 0x64: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<16;i++) d->u8[i]=(d->i8[i]>s.i8[i])?0xFFu:0; return 0; }
    case 0x65: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<8;i++) d->u16[i]=(d->i16[i]>s.i16[i])?0xFFFFu:0; return 0; }
    case 0x66: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<4;i++) d->u32[i]=(d->i32[i]>s.i32[i])?0xFFFFFFFFu:0; return 0; }
    case 0x74: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<16;i++) d->u8[i]=(d->u8[i]==s.u8[i])?0xFFu:0; return 0; }
    case 0x75: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<8;i++) d->u16[i]=(d->u16[i]==s.u16[i])?0xFFFFu:0; return 0; }
    case 0x76: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<4;i++) d->u32[i]=(d->u32[i]==s.u32[i])?0xFFFFFFFFu:0; return 0; }
    case 0x70: { /* PSHUFD (66) / PSHUFHW (F3) / PSHUFLW (F2) */
        ModRM m = decode_modrm(c, p, 1);
        uint8_t imm = fetch8(c);
        TlXmm s = xmm_rm_read(c, &m), r = s;
        if (p->rep_f3) {
            for (int i = 0; i < 4; i++) r.u16[4 + i] = s.u16[4 + ((imm >> (2 * i)) & 3)];
        } else if (p->rep_f2) {
            for (int i = 0; i < 4; i++) r.u16[i] = s.u16[(imm >> (2 * i)) & 3];
        } else {
            for (int i = 0; i < 4; i++) r.u32[i] = s.u32[(imm >> (2 * i)) & 3];
        }
        c->xmm[m.reg & 15] = r;
        return 0;
    }
    case 0xC6: { /* SHUFPS / SHUFPD */
        ModRM m = decode_modrm(c, p, 1);
        uint8_t imm = fetch8(c);
        TlXmm *d = &c->xmm[m.reg & 15], s = xmm_rm_read(c, &m), r;
        if (p->op66) {
            r.u64[0] = d->u64[imm & 1];
            r.u64[1] = s.u64[(imm >> 1) & 1];
        } else {
            r.u32[0] = d->u32[imm & 3];
            r.u32[1] = d->u32[(imm >> 2) & 3];
            r.u32[2] = s.u32[(imm >> 4) & 3];
            r.u32[3] = s.u32[(imm >> 6) & 3];
        }
        *d = r;
        return 0;
    }
    case 0x71: case 0x72: case 0x73: { /* PSRLW/D/Q, PSRAW/D, PSLLW/D/Q, PSRLDQ, PSLLDQ */
        ModRM m = decode_modrm(c, p, 1);
        uint8_t imm = fetch8(c);
        TlXmm *d = &c->xmm[m.rm & 15];
        int sub = m.reg & 7;
        if (op == 0x71) {
            for (int i = 0; i < 8; i++) {
                if (sub == 2) d->u16[i] = (imm < 16) ? (uint16_t)(d->u16[i] >> imm) : 0;
                else if (sub == 4) d->i16[i] = (int16_t)(d->i16[i] >> (imm < 16 ? imm : 15));
                else if (sub == 6) d->u16[i] = (imm < 16) ? (uint16_t)(d->u16[i] << imm) : 0;
            }
        } else if (op == 0x72) {
            for (int i = 0; i < 4; i++) {
                if (sub == 2) d->u32[i] = (imm < 32) ? (d->u32[i] >> imm) : 0;
                else if (sub == 4) d->i32[i] = d->i32[i] >> (imm < 32 ? imm : 31);
                else if (sub == 6) d->u32[i] = (imm < 32) ? (d->u32[i] << imm) : 0;
            }
        } else {
            if (sub == 2) { for (int i = 0; i < 2; i++) d->u64[i] = (imm < 64) ? (d->u64[i] >> imm) : 0; }
            else if (sub == 6) { for (int i = 0; i < 2; i++) d->u64[i] = (imm < 64) ? (d->u64[i] << imm) : 0; }
            else if (sub == 3) { /* PSRLDQ */
                TlXmm r = {0};
                if (imm < 16) memcpy(r.u8, d->u8 + imm, 16 - imm);
                *d = r;
            } else if (sub == 7) { /* PSLLDQ */
                TlXmm r = {0};
                if (imm < 16) memcpy(r.u8 + imm, d->u8, 16 - imm);
                *d = r;
            }
        }
        return 0;
    }
    case 0xD4: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<2;i++) d->u64[i]+=s.u64[i]; return 0; }
    case 0xD5: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<8;i++) d->i16[i]*=s.i16[i]; return 0; }
    case 0xDA: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<16;i++) if (s.u8[i]<d->u8[i]) d->u8[i]=s.u8[i]; return 0; }
    case 0xDE: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<16;i++) if (s.u8[i]>d->u8[i]) d->u8[i]=s.u8[i]; return 0; }
    case 0xEA: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<8;i++) if (s.i16[i]<d->i16[i]) d->i16[i]=s.i16[i]; return 0; }
    case 0xEE: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<8;i++) if (s.i16[i]>d->i16[i]) d->i16[i]=s.i16[i]; return 0; }
    case 0xF4: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); d->u64[0]=(uint64_t)d->u32[0]*s.u32[0]; d->u64[1]=(uint64_t)d->u32[2]*s.u32[2]; return 0; }
    case 0xF8: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<16;i++) d->u8[i]-=s.u8[i]; return 0; }
    case 0xF9: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<8;i++) d->u16[i]-=s.u16[i]; return 0; }
    case 0xFA: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<4;i++) d->u32[i]-=s.u32[i]; return 0; }
    case 0xFB: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<2;i++) d->u64[i]-=s.u64[i]; return 0; }
    case 0xFC: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<16;i++) d->u8[i]+=s.u8[i]; return 0; }
    case 0xFD: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<8;i++) d->u16[i]+=s.u16[i]; return 0; }
    case 0xFE: { ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m); for (int i=0;i<4;i++) d->u32[i]+=s.u32[i]; return 0; }
    case 0x67: { /* PACKUSWB */
        ModRM m = decode_modrm(c, p, 0); TlXmm *d = &c->xmm[m.reg&15], s = xmm_rm_read(c, &m), r;
        for (int i = 0; i < 8; i++) {
            int16_t a = d->i16[i], b = s.i16[i];
            r.u8[i]     = a < 0 ? 0 : (a > 255 ? 255 : (uint8_t)a);
            r.u8[8 + i] = b < 0 ? 0 : (b > 255 ? 255 : (uint8_t)b);
        }
        *d = r;
        return 0;
    }
    case 0xC4: { /* PINSRW */
        ModRM m = decode_modrm(c, p, 1);
        uint8_t imm = fetch8(c);
        c->xmm[m.reg & 15].u16[imm & 7] = (uint16_t)rm_read(c, p, &m, 2);
        return 0;
    }
    case 0xC5: { /* PEXTRW r, xmm, imm8 */
        ModRM m = decode_modrm(c, p, 1);
        uint8_t imm = fetch8(c);
        c->r[m.reg & 15] = c->xmm[m.rm & 15].u16[imm & 7];
        return 0;
    }
    case 0xD1: case 0xD2: case 0xD3: case 0xE1: case 0xE2: case 0xF1: case 0xF2: case 0xF3: {
        ModRM m = decode_modrm(c, p, 0);
        TlXmm *d = &c->xmm[m.reg & 15], s = xmm_rm_read(c, &m);
        uint64_t cnt = s.u64[0];
        if (op == 0xD1) { for (int i=0;i<8;i++) d->u16[i] = cnt<16 ? (uint16_t)(d->u16[i]>>cnt) : 0; }
        else if (op == 0xD2) { for (int i=0;i<4;i++) d->u32[i] = cnt<32 ? (d->u32[i]>>cnt) : 0; }
        else if (op == 0xD3) { for (int i=0;i<2;i++) d->u64[i] = cnt<64 ? (d->u64[i]>>cnt) : 0; }
        else if (op == 0xE1) { for (int i=0;i<8;i++) d->i16[i] = (int16_t)(d->i16[i]>>(cnt<16?cnt:15)); }
        else if (op == 0xE2) { for (int i=0;i<4;i++) d->i32[i] = d->i32[i]>>(cnt<32?cnt:31); }
        else if (op == 0xF1) { for (int i=0;i<8;i++) d->u16[i] = cnt<16 ? (uint16_t)(d->u16[i]<<cnt) : 0; }
        else if (op == 0xF2) { for (int i=0;i<4;i++) d->u32[i] = cnt<32 ? (d->u32[i]<<cnt) : 0; }
        else if (op == 0xF3) { for (int i=0;i<2;i++) d->u64[i] = cnt<64 ? (d->u64[i]<<cnt) : 0; }
        return 0;
    }
    case 0x77: /* EMMS */ return 0;
    }

    fprintf(stderr, "tl_x86: unimplemented 0F %02X (66=%d F2=%d F3=%d) at rip=%#llx\n",
            op, p->op66, p->rep_f2, p->rep_f3, (unsigned long long)c->rip);
    return -1;
}

/* ---- Main x86_64 execution loop ---- */

int tl_x86_run(TlX86CPU *c) {
    while (!c->halted) {
        if (c->rip == TL_X86_RET_SENTINEL) break;
        c->insn_count++;

        DecPrefix p = {0};
        uint8_t op = 0;
        for (;;) {
            op = fetch8(c);
            if (op == 0x66) { p.op66 = 1; continue; }
            if (op == 0x67) { p.addr67 = 1; continue; }
            if (op == 0xF2) { p.rep_f2 = 1; continue; }
            if (op == 0xF3) { p.rep_f3 = 1; continue; }
            if (op == 0xF0) { continue; } /* LOCK */
            if (op == 0x64) { p.seg = SEG_FS; continue; }
            if (op == 0x65) { p.seg = SEG_GS; continue; }
            if (op == 0x2E || op == 0x3E || op == 0x26 || op == 0x36) { continue; }
            if ((op & 0xF0) == 0x40) { p.rex = op; p.has_rex = 1; continue; }
            break;
        }

        int sz = op_size(&p);

        if (op == 0x0F) {
            if (exec_0f(c, &p) != 0) { c->fault = 1; c->halted = 1; return -1; }
            continue;
        }

        /* Standard ALU ops 0x00..0x3D */
        if (op < 0x40 && (op & 7) < 6) {
            int alu = (op >> 3) & 7;
            int sub = op & 7;
            if (sub == 0 || sub == 1) {
                int osz = (sub == 0) ? 1 : sz;
                ModRM m = decode_modrm(c, &p, 0);
                uint64_t r = do_alu(c, alu, rm_read(c, &p, &m, osz), r_read(c, m.reg, osz, p.has_rex), osz);
                if (alu != 7) rm_write(c, &p, &m, osz, r);
            } else if (sub == 2 || sub == 3) {
                int osz = (sub == 2) ? 1 : sz;
                ModRM m = decode_modrm(c, &p, 0);
                uint64_t r = do_alu(c, alu, r_read(c, m.reg, osz, p.has_rex), rm_read(c, &p, &m, osz), osz);
                if (alu != 7) r_write(c, m.reg, osz, p.has_rex, r);
            } else if (sub == 4) {
                uint8_t imm = fetch8(c);
                uint64_t r = do_alu(c, alu, r_read(c, X86_RAX, 1, p.has_rex), imm, 1);
                if (alu != 7) r_write(c, X86_RAX, 1, p.has_rex, r);
            } else {
                int isz = (sz == 2) ? 2 : 4;
                uint64_t imm = (isz == 2) ? (uint64_t)fetch16(c) : (uint64_t)(int64_t)(int32_t)fetch32(c);
                uint64_t r = do_alu(c, alu, r_read(c, X86_RAX, sz, p.has_rex), imm, sz);
                if (alu != 7) r_write(c, X86_RAX, sz, p.has_rex, r);
            }
            continue;
        }

        /* PUSH / POP reg */
        if ((op & 0xF8) == 0x50) { push64(c, c->r[(op & 7) | rex_b(&p)]); continue; }
        if ((op & 0xF8) == 0x58) { c->r[(op & 7) | rex_b(&p)] = pop64(c); continue; }

        /* Short Jcc */
        if ((op & 0xF0) == 0x70) {
            int8_t rel = (int8_t)fetch8(c);
            if (cond_eval(c, op & 0xF)) c->rip += (int64_t)rel;
            continue;
        }

        /* XCHG rAX, reg / NOP (0x90) */
        if ((op & 0xF8) == 0x90) {
            int reg = (op & 7) | rex_b(&p);
            if (op == 0x90 && reg == 0) continue; /* NOP / PAUSE */
            uint64_t a = r_read(c, X86_RAX, sz, p.has_rex);
            uint64_t b = r_read(c, reg, sz, p.has_rex);
            r_write(c, X86_RAX, sz, p.has_rex, b);
            r_write(c, reg, sz, p.has_rex, a);
            continue;
        }

        /* MOV reg, imm */
        if ((op & 0xF8) == 0xB0) {
            int reg = (op & 7) | rex_b(&p);
            r_write(c, reg, 1, p.has_rex, fetch8(c));
            continue;
        }
        if ((op & 0xF8) == 0xB8) {
            int reg = (op & 7) | rex_b(&p);
            if (rex_w(&p)) c->r[reg] = fetch64(c);
            else if (p.op66) r_write(c, reg, 2, p.has_rex, fetch16(c));
            else c->r[reg] = fetch32(c);
            continue;
        }

        switch (op) {
        case 0x63: { /* MOVSXD r, r/m32 */
            ModRM m = decode_modrm(c, &p, 0);
            int64_t v = (int64_t)(int32_t)rm_read(c, &p, &m, 4);
            r_write(c, m.reg, sz, p.has_rex, (uint64_t)v);
            break;
        }
        case 0x68: { /* PUSH imm32 (sign-extended) */
            int64_t v = p.op66 ? (int64_t)(int16_t)fetch16(c) : (int64_t)(int32_t)fetch32(c);
            push64(c, (uint64_t)v);
            break;
        }
        case 0x6A: { /* PUSH imm8 (sign-extended) */
            push64(c, (uint64_t)(int64_t)(int8_t)fetch8(c));
            break;
        }
        case 0x69: case 0x6B: { /* IMUL r, r/m, imm */
            int isz = (op == 0x6B) ? 1 : (sz == 2 ? 2 : 4);
            ModRM m = decode_modrm(c, &p, isz);
            int64_t a = sext(rm_read(c, &p, &m, sz), sz);
            int64_t imm = (isz == 1) ? (int64_t)(int8_t)fetch8(c)
                        : (isz == 2) ? (int64_t)(int16_t)fetch16(c)
                                     : (int64_t)(int32_t)fetch32(c);
            __int128 prod = (__int128)a * (__int128)imm;
            uint64_t res = mask_sz((uint64_t)prod, sz);
            r_write(c, m.reg, sz, p.has_rex, res);
            int ovf = ((__int128)sext(res, sz) != prod);
            c->rflags &= ~(X86_CF | X86_OF);
            if (ovf) c->rflags |= (X86_CF | X86_OF);
            break;
        }
        case 0x80: case 0x81: case 0x82: case 0x83: { /* Gr1 ALU r/m, imm */
            int osz = (op == 0x80 || op == 0x82) ? 1 : sz;
            int isz = (op == 0x81) ? (sz == 2 ? 2 : 4) : 1;
            ModRM m = decode_modrm(c, &p, isz);
            uint64_t imm = (isz == 1) ? (uint64_t)(int64_t)(int8_t)fetch8(c)
                         : (isz == 2) ? (uint64_t)(int64_t)(int16_t)fetch16(c)
                                      : (uint64_t)(int64_t)(int32_t)fetch32(c);
            int alu = m.reg & 7;
            uint64_t r = do_alu(c, alu, rm_read(c, &p, &m, osz), imm, osz);
            if (alu != 7) rm_write(c, &p, &m, osz, r);
            break;
        }
        case 0x84: case 0x85: { /* TEST r/m, r */
            int osz = (op == 0x84) ? 1 : sz;
            ModRM m = decode_modrm(c, &p, 0);
            uint64_t r = rm_read(c, &p, &m, osz) & r_read(c, m.reg, osz, p.has_rex);
            flags_logic(c, r, osz);
            break;
        }
        case 0x86: case 0x87: { /* XCHG r/m, r */
            int osz = (op == 0x86) ? 1 : sz;
            ModRM m = decode_modrm(c, &p, 0);
            uint64_t a = rm_read(c, &p, &m, osz);
            uint64_t b = r_read(c, m.reg, osz, p.has_rex);
            rm_write(c, &p, &m, osz, b);
            r_write(c, m.reg, osz, p.has_rex, a);
            break;
        }
        case 0x88: case 0x89: { /* MOV r/m, r */
            int osz = (op == 0x88) ? 1 : sz;
            ModRM m = decode_modrm(c, &p, 0);
            rm_write(c, &p, &m, osz, r_read(c, m.reg, osz, p.has_rex));
            break;
        }
        case 0x8A: case 0x8B: { /* MOV r, r/m */
            int osz = (op == 0x8A) ? 1 : sz;
            ModRM m = decode_modrm(c, &p, 0);
            r_write(c, m.reg, osz, p.has_rex, rm_read(c, &p, &m, osz));
            break;
        }
        case 0x8D: { /* LEA */
            ModRM m = decode_modrm(c, &p, 0);
            r_write(c, m.reg, sz, p.has_rex, m.ea);
            break;
        }
        case 0x8F: { /* POP r/m64 */
            ModRM m = decode_modrm(c, &p, 0);
            rm_write(c, &p, &m, 8, pop64(c));
            break;
        }
        case 0x98: { /* CBW / CWDE / CDQE */
            if (rex_w(&p)) c->r[X86_RAX] = (uint64_t)(int64_t)(int32_t)c->r[X86_RAX];
            else if (p.op66) r_write(c, X86_RAX, 2, p.has_rex, (uint16_t)(int16_t)(int8_t)c->r[X86_RAX]);
            else c->r[X86_RAX] = (uint32_t)(int32_t)(int16_t)c->r[X86_RAX];
            break;
        }
        case 0x99: { /* CWD / CDQ / CQO */
            if (rex_w(&p)) c->r[X86_RDX] = ((int64_t)c->r[X86_RAX] < 0) ? ~0ULL : 0ULL;
            else if (p.op66) r_write(c, X86_RDX, 2, p.has_rex, ((int16_t)c->r[X86_RAX] < 0) ? 0xFFFFu : 0u);
            else c->r[X86_RDX] = ((int32_t)c->r[X86_RAX] < 0) ? 0xFFFFFFFFu : 0u;
            break;
        }
        case 0x9C: push64(c, c->rflags); break;
        case 0x9D: c->rflags = (pop64(c) & 0x00000FD5ULL) | 0x202ULL; break;
        case 0x9E: c->rflags = (c->rflags & ~0xFFULL) | ((c->r[X86_RAX] >> 8) & 0xD5u) | 2u; break;
        case 0x9F: c->r[X86_RAX] = (c->r[X86_RAX] & ~0xFF00ULL) | ((c->rflags & 0xFFu) << 8); break;
        case 0xA0: case 0xA1: { /* MOV AL/rAX, moffs64 */
            uint64_t addr = fetch64(c);
            if (p.seg == SEG_GS) addr += c->gs_base;
            else if (p.seg == SEG_FS) addr += c->fs_base;
            int osz = (op == 0xA0) ? 1 : sz;
            r_write(c, X86_RAX, osz, p.has_rex, m_read(addr, osz));
            break;
        }
        case 0xA2: case 0xA3: { /* MOV moffs64, AL/rAX */
            uint64_t addr = fetch64(c);
            if (p.seg == SEG_GS) addr += c->gs_base;
            else if (p.seg == SEG_FS) addr += c->fs_base;
            int osz = (op == 0xA2) ? 1 : sz;
            m_write(addr, osz, r_read(c, X86_RAX, osz, p.has_rex));
            break;
        }
        case 0xA4: case 0xA5: { /* [REP] MOVSB/W/D/Q */
            int osz = (op == 0xA4) ? 1 : sz;
            int64_t step = (c->rflags & X86_DF) ? -osz : osz;
            uint64_t n = (p.rep_f3 || p.rep_f2) ? c->r[X86_RCX] : 1;
            if ((p.rep_f3 || p.rep_f2) && step > 0 && n > 0) {
                memmove((void *)(uintptr_t)c->r[X86_RDI], (const void *)(uintptr_t)c->r[X86_RSI], (size_t)(n * (uint64_t)osz));
                c->r[X86_RSI] += n * (uint64_t)osz;
                c->r[X86_RDI] += n * (uint64_t)osz;
                c->r[X86_RCX] = 0;
            } else {
                while (n--) {
                    m_write(c->r[X86_RDI], osz, m_read(c->r[X86_RSI], osz));
                    c->r[X86_RSI] += (uint64_t)step;
                    c->r[X86_RDI] += (uint64_t)step;
                }
                if (p.rep_f3 || p.rep_f2) c->r[X86_RCX] = 0;
            }
            break;
        }
        case 0xA6: case 0xA7: { /* [REPE/REPNE] CMPSB/W/D/Q */
            int osz = (op == 0xA6) ? 1 : sz;
            int64_t step = (c->rflags & X86_DF) ? -osz : osz;
            uint64_t n = (p.rep_f3 || p.rep_f2) ? c->r[X86_RCX] : 1;
            while (n > 0) {
                uint64_t a = m_read(c->r[X86_RSI], osz), b = m_read(c->r[X86_RDI], osz);
                (void)alu_sub(c, a, b, 0, osz);
                c->r[X86_RSI] += (uint64_t)step;
                c->r[X86_RDI] += (uint64_t)step;
                n--;
                if (p.rep_f3 && !(c->rflags & X86_ZF)) break;
                if (p.rep_f2 && (c->rflags & X86_ZF)) break;
            }
            if (p.rep_f3 || p.rep_f2) c->r[X86_RCX] = n;
            break;
        }
        case 0xA8: { uint8_t imm = fetch8(c); flags_logic(c, c->r[X86_RAX] & imm, 1); break; }
        case 0xA9: {
            uint64_t imm = (sz == 2) ? (uint64_t)fetch16(c) : (uint64_t)(int64_t)(int32_t)fetch32(c);
            flags_logic(c, r_read(c, X86_RAX, sz, p.has_rex) & imm, sz);
            break;
        }
        case 0xAA: case 0xAB: { /* [REP] STOSB/W/D/Q */
            int osz = (op == 0xAA) ? 1 : sz;
            int64_t step = (c->rflags & X86_DF) ? -osz : osz;
            uint64_t n = (p.rep_f3 || p.rep_f2) ? c->r[X86_RCX] : 1;
            uint64_t v = r_read(c, X86_RAX, osz, p.has_rex);
            if ((p.rep_f3 || p.rep_f2) && osz == 1 && step > 0 && n > 0) {
                memset((void *)(uintptr_t)c->r[X86_RDI], (int)(v & 0xFFu), (size_t)n);
                c->r[X86_RDI] += n;
                c->r[X86_RCX] = 0;
            } else {
                while (n--) {
                    m_write(c->r[X86_RDI], osz, v);
                    c->r[X86_RDI] += (uint64_t)step;
                }
                if (p.rep_f3 || p.rep_f2) c->r[X86_RCX] = 0;
            }
            break;
        }
        case 0xAC: case 0xAD: { /* [REP] LODSB/W/D/Q */
            int osz = (op == 0xAC) ? 1 : sz;
            int64_t step = (c->rflags & X86_DF) ? -osz : osz;
            uint64_t n = (p.rep_f3 || p.rep_f2) ? c->r[X86_RCX] : 1;
            while (n--) {
                r_write(c, X86_RAX, osz, p.has_rex, m_read(c->r[X86_RSI], osz));
                c->r[X86_RSI] += (uint64_t)step;
            }
            if (p.rep_f3 || p.rep_f2) c->r[X86_RCX] = 0;
            break;
        }
        case 0xAE: case 0xAF: { /* [REPE/REPNE] SCASB/W/D/Q */
            int osz = (op == 0xAE) ? 1 : sz;
            int64_t step = (c->rflags & X86_DF) ? -osz : osz;
            uint64_t n = (p.rep_f3 || p.rep_f2) ? c->r[X86_RCX] : 1;
            uint64_t acc = r_read(c, X86_RAX, osz, p.has_rex);
            while (n > 0) {
                (void)alu_sub(c, acc, m_read(c->r[X86_RDI], osz), 0, osz);
                c->r[X86_RDI] += (uint64_t)step;
                n--;
                if (p.rep_f3 && !(c->rflags & X86_ZF)) break;
                if (p.rep_f2 && (c->rflags & X86_ZF)) break;
            }
            if (p.rep_f3 || p.rep_f2) c->r[X86_RCX] = n;
            break;
        }
        case 0xC0: case 0xC1: case 0xD0: case 0xD1: case 0xD2: case 0xD3: { /* Gr2 shifts/rotates */
            int osz = (op == 0xC0 || op == 0xD0 || op == 0xD2) ? 1 : sz;
            int has_imm = (op == 0xC0 || op == 0xC1);
            ModRM m = decode_modrm(c, &p, has_imm ? 1 : 0);
            unsigned cnt = has_imm ? fetch8(c) : ((op == 0xD0 || op == 0xD1) ? 1u : (unsigned)(c->r[X86_RCX] & 0xFFu));
            uint64_t r = do_shift(c, m.reg & 7, rm_read(c, &p, &m, osz), cnt, osz);
            rm_write(c, &p, &m, osz, r);
            break;
        }
        case 0xC2: { uint16_t imm = fetch16(c); c->rip = pop64(c); c->r[X86_RSP] += imm; break; }
        case 0xC3: { c->rip = pop64(c); break; }
        case 0xC6: case 0xC7: { /* MOV r/m, imm */
            int osz = (op == 0xC6) ? 1 : sz;
            int isz = (op == 0xC6) ? 1 : (sz == 2 ? 2 : 4);
            ModRM m = decode_modrm(c, &p, isz);
            uint64_t imm = (isz == 1) ? (uint64_t)fetch8(c)
                         : (isz == 2) ? (uint64_t)fetch16(c)
                                      : (uint64_t)(int64_t)(int32_t)fetch32(c);
            rm_write(c, &p, &m, osz, imm);
            break;
        }
        case 0xC8: { /* ENTER */
            uint16_t alloc = fetch16(c);
            (void)fetch8(c);
            push64(c, c->r[X86_RBP]);
            c->r[X86_RBP] = c->r[X86_RSP];
            c->r[X86_RSP] -= alloc;
            break;
        }
        case 0xC9: { /* LEAVE */
            c->r[X86_RSP] = c->r[X86_RBP];
            c->r[X86_RBP] = pop64(c);
            break;
        }
        case 0xCC: /* INT3 */
            fprintf(stderr, "tl_x86: INT3 at rip=%#llx\n", (unsigned long long)(c->rip - 1));
            c->fault = 1; c->halted = 1;
            break;
        case 0xE0: case 0xE1: case 0xE2: { /* LOOPNE / LOOPE / LOOP */
            int8_t rel = (int8_t)fetch8(c);
            c->r[X86_RCX]--;
            int take = (c->r[X86_RCX] != 0);
            if (op == 0xE0) take &= !(c->rflags & X86_ZF);
            else if (op == 0xE1) take &= ((c->rflags & X86_ZF) != 0);
            if (take) c->rip += (int64_t)rel;
            break;
        }
        case 0xE3: { /* JRCXZ / JECXZ */
            int8_t rel = (int8_t)fetch8(c);
            uint64_t v = p.addr67 ? (uint32_t)c->r[X86_RCX] : c->r[X86_RCX];
            if (v == 0) c->rip += (int64_t)rel;
            break;
        }
        case 0xE8: { /* CALL rel32 */
            int32_t rel = (int32_t)fetch32(c);
            uint64_t target = c->rip + (int64_t)rel;
            push64(c, c->rip);
            if (tl_x86_is_guest_code(target)) c->rip = target;
            else tl_x86_call_host(c, target);
            break;
        }
        case 0xE9: { /* JMP rel32 */
            int32_t rel = (int32_t)fetch32(c);
            uint64_t target = c->rip + (int64_t)rel;
            if (tl_x86_is_guest_code(target)) c->rip = target;
            else tl_x86_call_host(c, target);
            break;
        }
        case 0xEB: { /* JMP rel8 */
            int8_t rel = (int8_t)fetch8(c);
            c->rip += (int64_t)rel;
            break;
        }
        case 0xF5: c->rflags ^= X86_CF; break;
        case 0xF8: c->rflags &= ~X86_CF; break;
        case 0xF9: c->rflags |= X86_CF; break;
        case 0xFC: c->rflags &= ~X86_DF; break;
        case 0xFD: c->rflags |= X86_DF; break;
        case 0xF6: case 0xF7: { /* Gr3: TEST/NOT/NEG/MUL/IMUL/DIV/IDIV */
            int osz = (op == 0xF6) ? 1 : sz;
            /* Peek ModRM reg field to know whether an immediate follows (TEST = 0 or 1). */
            uint8_t peek = *(const uint8_t *)(uintptr_t)c->rip;
            int sub = (peek >> 3) & 7;
            int isz = (sub == 0 || sub == 1) ? ((op == 0xF6) ? 1 : (sz == 2 ? 2 : 4)) : 0;
            ModRM m = decode_modrm(c, &p, isz);
            uint64_t v = rm_read(c, &p, &m, osz);
            switch (sub) {
            case 0: case 1: { /* TEST imm */
                uint64_t imm = (isz == 1) ? (uint64_t)fetch8(c)
                             : (isz == 2) ? (uint64_t)fetch16(c)
                                          : (uint64_t)(int64_t)(int32_t)fetch32(c);
                flags_logic(c, v & imm, osz);
                break;
            }
            case 2: /* NOT */
                rm_write(c, &p, &m, osz, mask_sz(~v, osz));
                break;
            case 3: { /* NEG */
                uint64_t r = alu_sub(c, 0, v, 0, osz);
                rm_write(c, &p, &m, osz, r);
                break;
            }
            case 4: { /* MUL */
                if (osz == 1) {
                    uint16_t res = (uint16_t)((c->r[X86_RAX] & 0xFFu) * (v & 0xFFu));
                    r_write(c, X86_RAX, 2, p.has_rex, res);
                    c->rflags &= ~(X86_CF | X86_OF);
                    if (res >> 8) c->rflags |= (X86_CF | X86_OF);
                } else {
                    __uint128_t a = mask_sz(c->r[X86_RAX], osz);
                    __uint128_t res = a * (__uint128_t)mask_sz(v, osz);
                    uint64_t lo = mask_sz((uint64_t)res, osz);
                    uint64_t hi = (uint64_t)(res >> (osz * 8));
                    r_write(c, X86_RAX, osz, p.has_rex, lo);
                    r_write(c, X86_RDX, osz, p.has_rex, hi);
                    c->rflags &= ~(X86_CF | X86_OF);
                    if (hi != 0) c->rflags |= (X86_CF | X86_OF);
                }
                break;
            }
            case 5: { /* IMUL 1-op */
                if (osz == 1) {
                    int16_t res = (int16_t)((int8_t)c->r[X86_RAX] * (int8_t)v);
                    r_write(c, X86_RAX, 2, p.has_rex, (uint16_t)res);
                    c->rflags &= ~(X86_CF | X86_OF);
                    if ((int16_t)(int8_t)res != res) c->rflags |= (X86_CF | X86_OF);
                } else {
                    __int128 a = sext(c->r[X86_RAX], osz);
                    __int128 res = a * (__int128)sext(v, osz);
                    uint64_t lo = mask_sz((uint64_t)res, osz);
                    uint64_t hi = mask_sz((uint64_t)((__uint128_t)res >> (osz * 8)), osz);
                    r_write(c, X86_RAX, osz, p.has_rex, lo);
                    r_write(c, X86_RDX, osz, p.has_rex, hi);
                    c->rflags &= ~(X86_CF | X86_OF);
                    if ((__int128)sext(lo, osz) != res) c->rflags |= (X86_CF | X86_OF);
                }
                break;
            }
            case 6: { /* DIV */
                uint64_t d = mask_sz(v, osz);
                if (d == 0) { c->fault = 1; c->halted = 1; return -1; }
                if (osz == 1) {
                    uint16_t num = (uint16_t)(c->r[X86_RAX] & 0xFFFFu);
                    r_write(c, X86_RAX, 2, p.has_rex, (uint16_t)((num / d) | ((num % d) << 8)));
                } else {
                    __uint128_t num = ((__uint128_t)mask_sz(c->r[X86_RDX], osz) << (osz * 8)) | mask_sz(c->r[X86_RAX], osz);
                    r_write(c, X86_RAX, osz, p.has_rex, (uint64_t)(num / d));
                    r_write(c, X86_RDX, osz, p.has_rex, (uint64_t)(num % d));
                }
                break;
            }
            case 7: { /* IDIV */
                int64_t d = sext(v, osz);
                if (d == 0) { c->fault = 1; c->halted = 1; return -1; }
                if (osz == 1) {
                    int16_t num = (int16_t)(c->r[X86_RAX] & 0xFFFFu);
                    r_write(c, X86_RAX, 2, p.has_rex, (uint16_t)(((uint8_t)(int8_t)(num / d)) | (((uint16_t)(uint8_t)(int8_t)(num % d)) << 8)));
                } else {
                    __int128 num = ((__int128)sext(c->r[X86_RDX], osz) << (osz * 8)) | (__int128)mask_sz(c->r[X86_RAX], osz);
                    r_write(c, X86_RAX, osz, p.has_rex, (uint64_t)(int64_t)(num / d));
                    r_write(c, X86_RDX, osz, p.has_rex, (uint64_t)(int64_t)(num % d));
                }
                break;
            }
            }
            break;
        }
        case 0xFE: case 0xFF: { /* Gr4 / Gr5: INC, DEC, CALL r/m, JMP r/m, PUSH r/m */
            ModRM m = decode_modrm(c, &p, 0);
            int sub = m.reg & 7;
            int osz = (op == 0xFE) ? 1 : sz;
            switch (sub) {
            case 0: { /* INC (preserves CF!) */
                uint64_t saved_cf = c->rflags & X86_CF;
                uint64_t r = alu_add(c, rm_read(c, &p, &m, osz), 1, 0, osz);
                c->rflags = (c->rflags & ~X86_CF) | saved_cf;
                rm_write(c, &p, &m, osz, r);
                break;
            }
            case 1: { /* DEC (preserves CF!) */
                uint64_t saved_cf = c->rflags & X86_CF;
                uint64_t r = alu_sub(c, rm_read(c, &p, &m, osz), 1, 0, osz);
                c->rflags = (c->rflags & ~X86_CF) | saved_cf;
                rm_write(c, &p, &m, osz, r);
                break;
            }
            case 2: { /* CALL r/m64 */
                uint64_t target = rm_read(c, &p, &m, 8);
                push64(c, c->rip);
                if (tl_x86_is_guest_code(target)) c->rip = target;
                else tl_x86_call_host(c, target);
                break;
            }
            case 4: { /* JMP r/m64 (includes Mach-O __stubs `FF 25 [rip+disp32]`) */
                uint64_t target = rm_read(c, &p, &m, 8);
                if (tl_x86_is_guest_code(target)) c->rip = target;
                else tl_x86_call_host(c, target);
                break;
            }
            case 6: { /* PUSH r/m64 */
                push64(c, rm_read(c, &p, &m, 8));
                break;
            }
            default:
                fprintf(stderr, "tl_x86: unimplemented %02X /%d at rip=%#llx\n", op, sub, (unsigned long long)c->rip);
                c->fault = 1; c->halted = 1;
                return -1;
            }
            break;
        }
        default:
            fprintf(stderr, "tl_x86: unimplemented opcode %02X at rip=%#llx\n", op, (unsigned long long)(c->rip - 1));
            c->fault = 1; c->halted = 1;
            return -1;
        }
    }
    return c->fault ? -1 : 0;
}

uint64_t tl_x86_call(TlX86CPU *c, uint64_t target_rip,
                     uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {
    c->r[X86_RDI] = a0;
    c->r[X86_RSI] = a1;
    c->r[X86_RDX] = a2;
    c->r[X86_RCX] = a3;
    c->r[X86_R8]  = a4;
    c->r[X86_R9]  = a5;
    c->r[X86_RSP] = (c->r[X86_RSP] & ~15ULL);
    push64(c, TL_X86_RET_SENTINEL);
    c->rip = target_rip;
    c->halted = 0;
    c->fault = 0;
    TlX86CPU *prev = tls_cpu;
    tls_cpu = c;
    tl_x86_run(c);
    tls_cpu = prev;
    return c->r[X86_RAX];
}

void tl_x86_call_init(uint64_t init_rip, int argc, const char **argv, const char **envp, const char **apple, const void *vars) {
    TlX86CPU cpu;
    if (tl_x86_cpu_init(&cpu, 2u << 20) != 0) return;
    tl_x86_call(&cpu, init_rip, (uint64_t)(int64_t)argc, (uint64_t)(uintptr_t)argv,
                (uint64_t)(uintptr_t)envp, (uint64_t)(uintptr_t)apple, (uint64_t)(uintptr_t)vars, 0);
    tl_x86_cpu_destroy(&cpu);
}

int tl_x86_run_main(uint64_t entry_rip, int argc, const char **argv, const char **envp, const char **apple) {
    TlX86CPU cpu;
    if (tl_x86_cpu_init(&cpu, 4u << 20) != 0) return -1;
    uint64_t ret = tl_x86_call(&cpu, entry_rip, (uint64_t)(int64_t)argc, (uint64_t)(uintptr_t)argv,
                               (uint64_t)(uintptr_t)envp, (uint64_t)(uintptr_t)apple, 0, 0);
    int fault = cpu.fault;
    fprintf(stderr, "tl_x86: main returned %d after %llu instructions%s\n",
            (int)ret, (unsigned long long)cpu.insn_count, fault ? " (fault)" : "");
    tl_x86_cpu_destroy(&cpu);
    return fault ? -1 : (int)ret;
}

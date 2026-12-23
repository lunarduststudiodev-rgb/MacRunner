#ifndef HENGE_TL_X86_H
#define HENGE_TL_X86_H

#include <stddef.h>
#include <stdint.h>

/* Henge's x86_64 (Intel) execution engine for MacRunner:
   Interprets x86_64 user-space Mach-O code directly inside the host's 64-bit address space
   (no shadow memory or page-table translation needed), bridging calls to native arm64 host
   libraries (libSystem, CoreFoundation, Foundation, AppKit shim, Metal, etc.) via System V
   AMD64 <-> AAPCS64 register/stack marshaling and Darwin variadic ABI adapters. */

typedef union TlXmm {
    uint8_t  u8[16];
    int8_t   i8[16];
    uint16_t u16[8];
    int16_t  i16[8];
    uint32_t u32[4];
    int32_t  i32[4];
    uint64_t u64[2];
    int64_t  i64[2];
    float    f32[4];
    double   f64[2];
} TlXmm;

enum {
    X86_RAX = 0, X86_RCX = 1, X86_RDX = 2, X86_RBX = 3,
    X86_RSP = 4, X86_RBP = 5, X86_RSI = 6, X86_RDI = 7,
    X86_R8  = 8, X86_R9  = 9, X86_R10 = 10, X86_R11 = 11,
    X86_R12 = 12, X86_R13 = 13, X86_R14 = 14, X86_R15 = 15,
};

enum {
    X86_CF = 1u << 0,
    X86_PF = 1u << 2,
    X86_AF = 1u << 4,
    X86_ZF = 1u << 6,
    X86_SF = 1u << 7,
    X86_DF = 1u << 10,
    X86_OF = 1u << 11,
};

typedef struct TlX86CPU {
    uint64_t r[16];
    uint64_t rip;
    uint64_t rflags;
    TlXmm    xmm[16];
    uint32_t mxcsr;
    uint64_t fs_base;
    uint64_t gs_base;
    uint8_t *stack_base;
    size_t   stack_size;
    int      halted;
    int      fault;
    uint64_t insn_count;
} TlX86CPU;

/* Register a loaded x86_64 executable code range [start, end). Any call/jmp target outside
   registered guest code ranges is dispatched as a native host (arm64) function call. */
void tl_x86_register_code_range(uint64_t start, uint64_t end);
int  tl_x86_is_guest_code(uint64_t addr);

/* Optional hook provided by tl_loader.c so tl_x86 can emit arm64->x86_64 callback trampolines
   inside the prewarmed RX JIT region when guest code passes function pointers to host APIs. */
typedef void *(*TlX86AllocTrampolineFn)(uint64_t guest_rip, void *dispatch_fn);
void tl_x86_set_trampoline_allocator(TlX86AllocTrampolineFn fn);
void *tl_x86_wrap_callback(uint64_t guest_rip);

/* Run an x86_64 Mach-O LC_MAIN entry point or constructor initializer. */
int  tl_x86_run_main(uint64_t entry_rip, int argc, const char **argv, const char **envp, const char **apple);
void tl_x86_call_init(uint64_t init_rip, int argc, const char **argv, const char **envp, const char **apple, const void *vars);

/* Low-level CPU lifecycle & execution (also used by unit tests and callbacks). */
int      tl_x86_cpu_init(TlX86CPU *cpu, size_t stack_bytes);
void     tl_x86_cpu_destroy(TlX86CPU *cpu);
uint64_t tl_x86_call(TlX86CPU *cpu, uint64_t target_rip,
                     uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5);
int      tl_x86_run(TlX86CPU *cpu);

/* Entry point called from tl_x86_abi.S when native arm64 host code invokes a wrapped x86_64 callback. */
void tl_x86_callback_enter(uint64_t guest_rip, uint64_t gp[8], uint64_t xmm[16]);

#endif

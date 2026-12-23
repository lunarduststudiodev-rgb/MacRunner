// ARM64 AAPCS64 <-> x86_64 System V ABI bridge helpers for Henge's x86_64 engine (tl_x86.c).
// Compiled on arm64 iOS/macOS; empty on non-arm64 hosts (e.g., Linux x86_64 unit tests).

#if defined(__aarch64__)

#if defined(__APPLE__)
#define SYM(name) _##name
#else
#define SYM(name) name
#endif

    .text
    .align 2

// void tl_x86_host_call_arm64(void *fn, uint64_t gp[8], uint64_t xmm[16], const uint64_t *stk, int nstk)
//   x0 = native arm64 host function pointer
//   x1 = gp[0..7] (inputs for x0..x7; outputs x0, x1 written back to gp[0..1])
//   x2 = xmm[0..15] (8 x 128-bit inputs for q0..q7; outputs q0, q1 written back to xmm[0..3])
//   x3 = extra 64-bit stack arguments beyond first 8 integer registers
//   w4 = count of extra stack arguments (0..16)
    .globl SYM(tl_x86_host_call_arm64)
SYM(tl_x86_host_call_arm64):
    stp     fp, lr, [sp, #-16]!
    mov     fp, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    mov     x19, x0
    mov     x20, x1
    mov     x21, x2
    sub     sp, sp, #128
    cmp     w4, #0
    ble     2f
    mov     w5, #16
    cmp     w4, w5
    csel    w4, w4, w5, le
    mov     x5, #0
1:
    ldr     x6, [x3, x5, lsl #3]
    str     x6, [sp, x5, lsl #3]
    add     x5, x5, #1
    cmp     w5, w4
    blt     1b
2:
    ldp     q0, q1, [x21, #0]
    ldp     q2, q3, [x21, #32]
    ldp     q4, q5, [x21, #64]
    ldp     q6, q7, [x21, #96]
    ldp     x0, x1, [x20, #0]
    ldp     x2, x3, [x20, #16]
    ldp     x4, x5, [x20, #32]
    ldp     x6, x7, [x20, #48]
    blr     x19
    stp     x0, x1, [x20, #0]
    stp     q0, q1, [x21, #0]
    add     sp, sp, #128
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     fp, lr, [sp], #16
    ret

// Native arm64 -> x86_64 callback dispatcher.
// Reached from a tiny trampoline in host->rx with x16 = guest x86_64 RIP and normal AAPCS64 args in x0..x7, q0..q7.
    .globl SYM(tl_x86_cb_dispatch_arm64)
SYM(tl_x86_cb_dispatch_arm64):
    stp     fp, lr, [sp, #-16]!
    mov     fp, sp
    // Reserve 192 bytes: [sp+0..63] = gp[8], [sp+64..191] = xmm[16] (8 x q-regs)
    sub     sp, sp, #192
    stp     x0, x1, [sp, #0]
    stp     x2, x3, [sp, #16]
    stp     x4, x5, [sp, #32]
    stp     x6, x7, [sp, #48]
    stp     q0, q1, [sp, #64]
    stp     q2, q3, [sp, #96]
    stp     q4, q5, [sp, #128]
    stp     q6, q7, [sp, #160]
    mov     x0, x16
    mov     x1, sp
    add     x2, sp, #64
    bl      SYM(tl_x86_callback_enter)
    ldp     x0, x1, [sp, #0]
    ldp     q0, q1, [sp, #64]
    add     sp, sp, #192
    ldp     fp, lr, [sp], #16
    ret

#endif

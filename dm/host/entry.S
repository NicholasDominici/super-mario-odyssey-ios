// Two common entries + a static stub table.
// 0) unimpl_stubs: named stubs for unimplemented imports, the k-th = movz x9,#k; b unimpl_entry (static code; iOS does not allow runtime generation)
// 1) unimpl_entry: stub entry for unimplemented imports, x9 = stub number; save x0-x8+lr and call unimpl_c(idx, regs).
// 2) dm_gate: the rewriter replaces svc / cntpct reads with "bl to this entry". On entry lr = the gate block return point (gate_dispatch uses it to look up which gate this is),
//    save x0-x30 to a contiguous area on the stack, call gate_dispatch(ret, regs), write back x0 (gate return value), return.
    .text
    .globl _unimpl_stubs
    .p2align 3
_unimpl_stubs:
    .set k, 0
    .rept 4096                // = hle.c MAX_STUB
    movz x9, #k
    b _unimpl_entry
    .set k, k + 1
    .endr

    .globl _unimpl_entry
    .p2align 2
_unimpl_entry:
    stp x29, x30, [sp, #-96]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    stp x2, x3, [sp, #32]
    stp x4, x5, [sp, #48]
    stp x6, x7, [sp, #64]
    str x8, [sp, #80]
    mov x0, x9
    add x1, sp, #16
    bl _unimpl_c
    ldp x29, x30, [sp], #96
    ret

    .globl _dm_gate
    .p2align 2
_dm_gate:
    // Open a 256-byte frame and save x0..x30 (x0..x29 in pairs, x30 alone); the gate may read and modify x0..x30
    sub sp, sp, #800
    stp x0, x1, [sp, #0]
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x19, [sp, #144]
    stp x20, x21, [sp, #160]
    stp x22, x23, [sp, #176]
    stp x24, x25, [sp, #192]
    stp x26, x27, [sp, #208]
    stp x28, x29, [sp, #224]
    str x30, [sp, #240]
    stp q0, q1, [sp, #256]
    stp q2, q3, [sp, #288]
    stp q4, q5, [sp, #320]
    stp q6, q7, [sp, #352]
    stp q8, q9, [sp, #384]
    stp q10, q11, [sp, #416]
    stp q12, q13, [sp, #448]
    stp q14, q15, [sp, #480]
    stp q16, q17, [sp, #512]
    stp q18, q19, [sp, #544]
    stp q20, q21, [sp, #576]
    stp q22, q23, [sp, #608]
    stp q24, q25, [sp, #640]
    stp q26, q27, [sp, #672]
    stp q28, q29, [sp, #704]
    stp q30, q31, [sp, #736]
    mrs x9, nzcv
    str x9, [sp, #768]
    mrs x9, fpsr
    str x9, [sp, #776]
    mrs x9, fpcr
    str x9, [sp, #784]
    mov x0, x30              // Return point = gate identifier
    mov x1, sp               // regs
    bl _gate_dispatch
    ldr x9, [sp, #784]
    msr fpcr, x9
    ldr x9, [sp, #776]
    msr fpsr, x9
    ldr x9, [sp, #768]
    msr nzcv, x9
    ldp q0, q1, [sp, #256]
    ldp q2, q3, [sp, #288]
    ldp q4, q5, [sp, #320]
    ldp q6, q7, [sp, #352]
    ldp q8, q9, [sp, #384]
    ldp q10, q11, [sp, #416]
    ldp q12, q13, [sp, #448]
    ldp q14, q15, [sp, #480]
    ldp q16, q17, [sp, #512]
    ldp q18, q19, [sp, #544]
    ldp q20, q21, [sp, #576]
    ldp q22, q23, [sp, #608]
    ldp q24, q25, [sp, #640]
    ldp q26, q27, [sp, #672]
    ldp q28, q29, [sp, #704]
    ldp q30, q31, [sp, #736]
    // A gate may modify any general-purpose register: svc out-parameters are in x0..x8, and the target of mrs cntpct can be any xN (14 of the 33 sites in sdk are x19..x23)
    // ⇒ read back all of x0..x29 (x18 is the Apple platform register; the guest's x18 has been rewritten to the thread slot, so skip it and leave it alone)
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldr x19, [sp, #152]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldp x28, x29, [sp, #224]
    ldr x30, [sp, #240]
    add sp, sp, #800
    ret

// 3) dm_thread_enter(entry, arg, sp): guest thread start. Switch to the guest stack given by the SDK and call entry with x0 = argument;
//    Horizon threads must exit via ExitThread; returning from entry is reported as an error.
    .globl _dm_thread_enter
    .p2align 2
_dm_thread_enter:
    mov sp, x2
    mov x29, #0
    mov x16, x0
    mov x0, x1
    adr x30, 1f
    br x16
1:  bl _dm_thread_returned
    brk #0

// 3b) Host gate stacks (guest_gate_stack in hle.c): run SVC handlers on a per-thread host stack
//     so guest stacks stay untouched during SVCs and safe during in-place save-state memory restores.
    .globl _dm_gate_top
    .zerofill __DATA,__bss,_dm_gate_top,8192,12      // 8 × 1024 (= hle.c GATE_SLOTS)

    .globl _dm_gate_stubs
    .p2align 4
_dm_gate_stubs:
    .set k, 0
    .rept 1024
    mov x29, x30
    adrp x30, _dm_gate_top@PAGE
    ldr x30, [x30, #(8 * k)]
    b _dm_gate_on_host
    .set k, k + 1
    .endr

    .globl _dm_gate_on_host
    .p2align 2
_dm_gate_on_host:
    sub x30, x30, #800
    stp x0, x1, [x30, #0]
    stp x2, x3, [x30, #16]
    stp x4, x5, [x30, #32]
    stp x6, x7, [x30, #48]
    stp x8, x9, [x30, #64]
    stp x10, x11, [x30, #80]
    stp x12, x13, [x30, #96]
    stp x14, x15, [x30, #112]
    stp x16, x17, [x30, #128]
    stp x18, x19, [x30, #144]
    stp x20, x21, [x30, #160]
    stp x22, x23, [x30, #176]
    stp x24, x25, [x30, #192]
    stp x26, x27, [x30, #208]
    str x28, [x30, #224]
    stp q0, q1, [x30, #256]
    stp q2, q3, [x30, #288]
    stp q4, q5, [x30, #320]
    stp q6, q7, [x30, #352]
    stp q8, q9, [x30, #384]
    stp q10, q11, [x30, #416]
    stp q12, q13, [x30, #448]
    stp q14, q15, [x30, #480]
    stp q16, q17, [x30, #512]
    stp q18, q19, [x30, #544]
    stp q20, q21, [x30, #576]
    stp q22, q23, [x30, #608]
    stp q24, q25, [x30, #640]
    stp q26, q27, [x30, #672]
    stp q28, q29, [x30, #704]
    stp q30, q31, [x30, #736]
    mrs x9, nzcv
    str x9, [x30, #768]
    mrs x9, fpsr
    str x9, [x30, #776]
    mrs x9, fpcr
    str x9, [x30, #784]
    ldr x9, [sp]              // the guest's x29 pushed by the gate block
    stp x9, x29, [x30, #232]  // x29, then x30 = the gate block return point
    mov x9, sp
    str x9, [x30, #792]       // r[99] = gate block sp
    add x10, x30, #800
    cmp x9, x10
    b.hs 1f
    sub x10, x10, #0x100000   // = hle.c GATE_STACK_SIZE
    cmp x9, x10
    b.lo 1f
    mov sp, x30
    mov x0, x9
    bl _dm_gate_nested
1:  mov sp, x30
    ldr x29, [sp, #232]
    ldr x0, [sp, #240]        // Return point = gate identifier
    mov x1, sp                // regs
    bl _gate_dispatch
    ldr x9, [sp, #784]
    msr fpcr, x9
    ldr x9, [sp, #776]
    msr fpsr, x9
    ldr x9, [sp, #768]
    msr nzcv, x9
    ldp q0, q1, [sp, #256]
    ldp q2, q3, [sp, #288]
    ldp q4, q5, [sp, #320]
    ldp q6, q7, [sp, #352]
    ldp q8, q9, [sp, #384]
    ldp q10, q11, [sp, #416]
    ldp q12, q13, [sp, #448]
    ldp q14, q15, [sp, #480]
    ldp q16, q17, [sp, #512]
    ldp q18, q19, [sp, #544]
    ldp q20, q21, [sp, #576]
    ldp q22, q23, [sp, #608]
    ldp q24, q25, [sp, #640]
    ldp q26, q27, [sp, #672]
    ldp q28, q29, [sp, #704]
    ldp q30, q31, [sp, #736]
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldr x19, [sp, #152]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldr x28, [sp, #224]
    ldr x30, [sp, #240]
    ldr x29, [sp, #792]
    mov sp, x29
    ret

// 4) Save-state ARM64 context primitives (hle_savestate.h):
//    dm_ctx_capture(ctx): saves callee-saved GPRs, SIMD d8-d15, sp, lr, pc, nzcv, fpcr, fpsr and returns 0.
//                         When later restored by dm_ctx_restore(ctx), execution resumes right at the return with x0 = 1.
    .globl _dm_ctx_capture
    .p2align 2
_dm_ctx_capture:
    // Save x0..x30 (x0 becomes 1 on restore so caller knows it resumed from a load state)
    mov x9, #1
    stp x9, x1, [x0, #0x000]
    stp x2, x3, [x0, #0x010]
    stp x4, x5, [x0, #0x020]
    stp x6, x7, [x0, #0x030]
    stp x8, x9, [x0, #0x040]
    stp x10, x11, [x0, #0x050]
    stp x12, x13, [x0, #0x060]
    stp x14, x15, [x0, #0x070]
    stp x16, x17, [x0, #0x080]
    stp x18, x19, [x0, #0x090]
    stp x20, x21, [x0, #0x0A0]
    stp x22, x23, [x0, #0x0B0]
    stp x24, x25, [x0, #0x0C0]
    stp x26, x27, [x0, #0x0D0]
    stp x28, x29, [x0, #0x0E0]
    str x30, [x0, #0x0F0]
    mov x9, sp
    str x9, [x0, #0x0F8]           // sp
    str x30, [x0, #0x100]          // pc = return address of dm_ctx_capture
    mrs x9, nzcv
    str w9, [x0, #0x108]           // cpsr (nzcv)
    mrs x9, fpcr
    str w9, [x0, #0x10C]           // fpcr
    mrs x9, fpsr
    str w9, [x0, #0x110]           // fpsr
    stp q0, q1, [x0, #0x130]
    stp q2, q3, [x0, #0x150]
    stp q4, q5, [x0, #0x170]
    stp q6, q7, [x0, #0x190]
    stp q8, q9, [x0, #0x1B0]
    stp q10, q11, [x0, #0x1D0]
    stp q12, q13, [x0, #0x1F0]
    stp q14, q15, [x0, #0x210]
    stp q16, q17, [x0, #0x230]
    stp q18, q19, [x0, #0x250]
    stp q20, q21, [x0, #0x270]
    stp q22, q23, [x0, #0x290]
    stp q24, q25, [x0, #0x2B0]
    stp q26, q27, [x0, #0x2D0]
    stp q28, q29, [x0, #0x2F0]
    stp q30, q31, [x0, #0x310]
    mov x0, #0
    ret

//    dm_ctx_restore(ctx): restores full ARM64 user-space register state (leaving Apple platform x18 untouched)
//                         and jumps directly to ctx->pc. Uses x16 as the base pointer and x17 as target pc.
    .globl _dm_ctx_restore
    .p2align 2
_dm_ctx_restore:
    mov x16, x0
    ldp q0, q1, [x16, #0x130]
    ldp q2, q3, [x16, #0x150]
    ldp q4, q5, [x16, #0x170]
    ldp q6, q7, [x16, #0x190]
    ldp q8, q9, [x16, #0x1B0]
    ldp q10, q11, [x16, #0x1D0]
    ldp q12, q13, [x16, #0x1F0]
    ldp q14, q15, [x16, #0x210]
    ldp q16, q17, [x16, #0x230]
    ldp q18, q19, [x16, #0x250]
    ldp q20, q21, [x16, #0x270]
    ldp q22, q23, [x16, #0x290]
    ldp q24, q25, [x16, #0x2B0]
    ldp q26, q27, [x16, #0x2D0]
    ldp q28, q29, [x16, #0x2F0]
    ldp q30, q31, [x16, #0x310]
    ldr w9, [x16, #0x10C]
    msr fpcr, x9
    ldr w9, [x16, #0x110]
    msr fpsr, x9
    ldr w9, [x16, #0x108]
    msr nzcv, x9
    ldr x9, [x16, #0x0F8]
    mov sp, x9
    ldp x0, x1, [x16, #0x000]
    ldp x2, x3, [x16, #0x010]
    ldp x4, x5, [x16, #0x020]
    ldp x6, x7, [x16, #0x030]
    ldp x8, x9, [x16, #0x040]
    ldp x10, x11, [x16, #0x050]
    ldp x12, x13, [x16, #0x060]
    ldp x14, x15, [x16, #0x070]
    // Skip x18 (Apple platform register; guest x18 is in g_key18 TSD slot)
    ldr x19, [x16, #0x098]
    ldp x20, x21, [x16, #0x0A0]
    ldp x22, x23, [x16, #0x0B0]
    ldp x24, x25, [x16, #0x0C0]
    ldp x26, x27, [x16, #0x0D0]
    ldp x28, x29, [x16, #0x0E0]
    ldr x30, [x16, #0x0F0]
    ldr x17, [x16, #0x100]         // target pc
    br x17

//    dm_stack_call(stack_top, fn, arg): switch sp to a host scratch stack and call fn(arg) (never returns).
    .globl _dm_stack_call
    .p2align 2
_dm_stack_call:
    and x0, x0, #~15
    mov sp, x0
    mov x29, #0
    mov x16, x1
    mov x0, x2
    br x16

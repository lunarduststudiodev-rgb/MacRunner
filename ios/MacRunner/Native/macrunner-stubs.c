#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/mman.h>
#include <os/proc.h>
#include <mach/mach.h>

/* Standalone MacRunner has no VM engine; these minimal stubs satisfy the
 * shared TL, JIT, and MoreRam helpers inherited from iDream/Henge. */

_Atomic int henge_tl_ran = 0;

int henge_vm_state(void) {
    return 0;
}

int henge_vm_snapshot(uint32_t *out, int width, int height) {
    (void)out;
    (void)width;
    (void)height;
    return -1;
}

uint64_t henge_available_memory(void) {
    return (uint64_t)os_proc_available_memory();
}

int henge_vm_can_no_footprint(void) {
    vm_address_t addr = 0;
    vm_size_t sz = 4096;
    kern_return_t kr = vm_allocate(mach_task_self(), &addr, sz, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) return 0;
    vm_deallocate(mach_task_self(), addr, sz);
    return 1;
}

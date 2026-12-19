#ifndef HENGE_VM_H
#define HENGE_VM_H

#include <stdint.h>

/* Minimal stub header for standalone MacRunner (no VM engine). */
#define HENGE_VM_STOPPED 0

int henge_vm_state(void);
int henge_vm_snapshot(uint32_t *out, int width, int height);
uint64_t henge_available_memory(void);
int henge_vm_can_no_footprint(void);

#endif

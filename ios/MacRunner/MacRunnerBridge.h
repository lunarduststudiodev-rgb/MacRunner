#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <stdint.h>
#import "Native/henge-ios-jit.h"
#import "Native/HuskRPPairing.h"
#import "Native/henge-tl.h"

int henge_vm_state(void);
int henge_vm_snapshot(uint32_t *out, int width, int height);
uint64_t henge_available_memory(void);
uint64_t henge_tl_frame_count(void);
int henge_vm_can_no_footprint(void);
void tl_gap_dump_fd(int fd);
void tl_dump_guest_frames_fd(void *const *frames, int nframes, uint64_t pc, uint64_t lr, int fd);

CGColorRef hk_object_cgcolor(id obj) CF_RETURNS_NOT_RETAINED;
CGImageRef hk_object_cgimage(id obj) CF_RETURNS_NOT_RETAINED;
void hk_swiftui_mount_hosted_view(void *ui_view_ptr);
void hk_swiftui_run_app(void);
void hk_linked_folders_clear(void);
void hk_linked_folders_add(const char *name, const char *path, int removable);

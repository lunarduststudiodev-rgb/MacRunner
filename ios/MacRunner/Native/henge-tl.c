/* Mac apps without macOS (experimental): importing, describing and running them through the translation layer. */
#include "henge-tl.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <limits.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "henge-ios-jit.h"
#include "henge-vm.h"
#include "../../../tl/dmg/tl_dmg.h"
#include "../../../tl/loader/tl_loader.h"

HengeDualMapping *henge_ios_jit_get_mapping(void);
extern _Atomic int henge_tl_ran; /* henge-vm.c: no Mac starts once this is set */
extern char **environ;

#define TL_REGION (64u << 20) /* the far end of the JIT region, for a program's code */

int henge_tl_used(void) { return atomic_load(&henge_tl_ran); }

static int is_macho(uint32_t magic) {
    return magic == MH_MAGIC_64 || magic == FAT_MAGIC || magic == FAT_CIGAM || magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64;
}

static int dmg_has_suffix(const char *name, const char *suffix) {
    size_t n = strlen(name), s = strlen(suffix);
    return n >= s && !strcasecmp(name + n - s, suffix);
}

static void dmg_join_path(char *out, size_t outlen, const char *dir, const char *name) {
    if (!dir || !*dir || !strcmp(dir, "/")) snprintf(out, outlen, "/%s", name);
    else snprintf(out, outlen, "%s/%s", dir, name);
}

typedef struct {
    char **items;
    int count, cap;
} DmgNames;

static void dmg_names_add(DmgNames *l, const char *s) {
    if (l->count == l->cap) {
        int cap = l->cap ? l->cap * 2 : 8;
        char **more = realloc(l->items, sizeof *more * (size_t)cap);
        if (!more) return;
        l->items = more, l->cap = cap;
    }
    char *copy = strdup(s);
    if (copy) l->items[l->count++] = copy;
}

static void dmg_names_free(DmgNames *l) {
    for (int i = 0; i < l->count; i++) free(l->items[i]);
    free(l->items);
    l->items = NULL, l->count = l->cap = 0;
}

/* Folds "." and ".." out of a path, keeping it absolute. */
static int dmg_norm_path(const char *in, char *out, size_t outlen) {
    char tmp[PATH_MAX];
    size_t o = 0;
    if (outlen < 2) return -1;
    for (const char *p = in; *p;) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *q = p;
        while (*q && *q != '/') q++;
        size_t len = (size_t)(q - p);
        if (len == 1 && p[0] == '.') {
        } else if (len == 2 && p[0] == '.' && p[1] == '.') {
            while (o > 0 && tmp[o - 1] != '/') o--;
            if (o > 0) o--;
        } else {
            if (o + 1 + len >= sizeof tmp) return -1;
            tmp[o++] = '/';
            memcpy(tmp + o, p, len), o += len;
        }
        p = q;
    }
    if (!o) tmp[o++] = '/';
    if (o + 1 > outlen) return -1;
    memcpy(out, tmp, o), out[o] = 0;
    return 0;
}

/* Follows a link (and links on the way) to a path on the volume. 0 and the path in out, or -1. */
static int dmg_resolve(TlVolume *vol, const char *path, char *out, size_t outlen, int depth) {
    if (depth > 8) return -1;
    TlNode n;
    if (tl_volume_lookup(vol, path, &n) != 0) return -1;
    if (!S_ISLNK(n.mode)) {
        if (strlen(path) >= outlen) return -1;
        strcpy(out, path);
        return 0;
    }
    char target[PATH_MAX];
    ssize_t len = tl_volume_readlink(vol, &n, target, sizeof target - 1);
    if (len <= 0) return -1;
    target[len] = 0;
    char joined[PATH_MAX * 2], norm[PATH_MAX];
    if (target[0] == '/') {
        snprintf(joined, sizeof joined, "%s", target);
    } else {
        char parent[PATH_MAX];
        snprintf(parent, sizeof parent, "%s", path);
        char *slash = strrchr(parent, '/');
        if (!slash) snprintf(parent, sizeof parent, "/");
        else if (slash == parent) parent[1] = 0;
        else *slash = 0;
        snprintf(joined, sizeof joined, "%s/%s", parent, target);
    }
    if (dmg_norm_path(joined, norm, sizeof norm) != 0) return -1;
    return dmg_resolve(vol, norm, out, outlen, depth + 1);
}

/* Looks for .app folders (or links to them) a few folders down, for images that wrap the app in one. */
static void dmg_scan_apps(TlVolume *vol, const char *dirpath, const TlNode *dir, int depth, DmgNames *apps, int *budget) {
    if (depth > 4 || *budget <= 0) return;
    tl_volume_list(vol, dir, ^int(const char *name, const TlNode *node) {
        if (*budget <= 0) return 1;
        (*budget)--;
        if (!*name || strchr(name, '/') || !strcmp(name, ".") || !strcmp(name, "..")) return 0;
        char path[PATH_MAX];
        if (strlen(dirpath) + strlen(name) + 2 >= sizeof path) return 0;
        dmg_join_path(path, sizeof path, dirpath, name);
        TlNode child = *node;
        if (S_ISLNK(child.mode)) {
            if (!dmg_has_suffix(name, ".app")) return 0;
            char resolved[PATH_MAX];
            if (dmg_resolve(vol, path, resolved, sizeof resolved, 0) == 0) {
                TlNode real;
                if (tl_volume_lookup(vol, resolved, &real) == 0 && S_ISDIR(real.mode)) dmg_names_add(apps, resolved);
            }
            return 0;
        }
        if (!S_ISDIR(child.mode)) return 0;
        if (dmg_has_suffix(name, ".app")) {
            dmg_names_add(apps, path);
            return 0;
        }
        if (name[0] == '.') return 0;
        dmg_scan_apps(vol, path, &child, depth + 1, apps, budget);
        return 0;
    });
}

typedef struct DmgScan {
    DmgNames from, names, pkgs;
    char summary[360];
    size_t slen;
    int nroot;
} DmgScan;

static int henge_tl_import_pkg_node(TlVolume *vol, const TlNode *node, const char *dest_dir, char *err, size_t errlen);

int henge_tl_import_dmg(const char *dmg, const char *dir, char *err, size_t errlen) {
    TlDisk *disk = tl_disk_open(dmg, err, errlen);
    if (!disk) return -1;
    int nparts = tl_disk_partition_count(disk);
    for (int i = 0; i < nparts && i < 16; i++) {
        const char *pn = tl_disk_partition_name(disk, i);
        fprintf(stderr, "[macapps] dmg partition %d: %s at %llu + %llu\n", i, pn ? pn : "",
                (unsigned long long)tl_disk_partition_offset(disk, i), (unsigned long long)tl_disk_partition_size(disk, i));
    }
    TlVolume *vol = tl_volume_open(disk, err, errlen);
    if (!vol) {
        fprintf(stderr, "[macapps] dmg open failed: %s\n", err ? err : "");
        tl_disk_close(disk);
        return -1;
    }
    fprintf(stderr, "[macapps] dmg volume: %s \"%s\"\n", tl_volume_kind(vol), tl_volume_name(vol));
    TlNode root;
    if (tl_volume_lookup(vol, "/", &root) != 0) {
        snprintf(err, errlen, "The disk image's volume has no top folder.");
        tl_volume_close(vol), tl_disk_close(disk);
        return -1;
    }
    /* What to copy: names first, as copying while listing would walk the catalog twice at once. */
    DmgScan *st = calloc(1, sizeof *st);
    if (!st) {
        snprintf(err, errlen, "Out of memory reading the disk image.");
        tl_volume_close(vol), tl_disk_close(disk);
        return -1;
    }
    tl_volume_list(vol, &root, ^int(const char *name, const TlNode *node) {
        if (!strcmp(name, ".") || !strcmp(name, "..")) return 0;
        st->nroot++;
        if (S_ISLNK(node->mode)) {
            char target[256];
            ssize_t tl = tl_volume_readlink(vol, node, target, sizeof target - 1);
            if (tl > 0) {
                target[tl] = 0;
                fprintf(stderr, "[macapps] dmg root: %s (link -> %s)\n", name, target);
            } else {
                fprintf(stderr, "[macapps] dmg root: %s (link)\n", name);
            }
        } else {
            fprintf(stderr, "[macapps] dmg root: %s (%s, %llu bytes)\n", name,
                    S_ISDIR(node->mode) ? "dir" : S_ISREG(node->mode) ? "file" : "other",
                    (unsigned long long)node->size);
        }
        if (st->slen + 1 < sizeof st->summary) {
            int w = snprintf(st->summary + st->slen, sizeof st->summary - st->slen, "%s%s%s", st->slen ? ", " : "",
                             name, S_ISDIR(node->mode) ? "/" : "");
            if (w > 0 && st->slen + (size_t)w < sizeof st->summary) st->slen += (size_t)w;
        }
        if (name[0] == '.') return 0;
        char path[PATH_MAX];
        if (strlen(name) + 2 >= sizeof path) return 0;
        dmg_join_path(path, sizeof path, "/", name);
        if (dmg_has_suffix(name, ".app")) {
            if (S_ISDIR(node->mode)) {
                dmg_names_add(&st->from, path);
                dmg_names_add(&st->names, name);
            } else if (S_ISLNK(node->mode)) {
                char resolved[PATH_MAX];
                TlNode real;
                if (dmg_resolve(vol, path, resolved, sizeof resolved, 0) == 0 &&
                    tl_volume_lookup(vol, resolved, &real) == 0 && S_ISDIR(real.mode)) {
                    dmg_names_add(&st->from, resolved);
                    dmg_names_add(&st->names, name);
                }
            }
            return 0;
        }
        if (dmg_has_suffix(name, ".pkg") && (S_ISREG(node->mode) || S_ISDIR(node->mode))) {
            dmg_names_add(&st->pkgs, name);
            return 0;
        }
        if (S_ISREG(node->mode) && node->size >= 4) {
            uint32_t magic = 0;
            if (tl_volume_read(vol, node, 0, &magic, 4) == 4 && is_macho(magic)) {
                dmg_names_add(&st->from, path);
                dmg_names_add(&st->names, name);
            }
        }
        return 0;
    });
    int copied = 0;
    for (int i = 0; i < st->from.count && i < st->names.count; i++) {
        char to[2048];
        snprintf(to, sizeof to, "%s/%s", dir, st->names.items[i]);
        char why[512] = "";
        if (tl_volume_extract(vol, st->from.items[i], to, why, sizeof why) == 0) copied++;
        else snprintf(err, errlen, "Could not copy %s: %s", st->names.items[i], why);
    }
    if (!copied && st->from.count) {
        dmg_names_free(&st->from), dmg_names_free(&st->names), dmg_names_free(&st->pkgs);
        free(st);
        tl_volume_close(vol);
        tl_disk_close(disk);
        return -1;
    }
    /* Some images hold a .pkg installer at the top level (a package wrapped in a disk image).
       Stream regular .pkg files directly from the DMG volume so we don't need 2x disk space for a temp copy. */
    for (int i = 0; !copied && i < st->pkgs.count; i++) {
        char from[PATH_MAX], pkg_err[256] = "";
        dmg_join_path(from, sizeof from, "/", st->pkgs.items[i]);
        TlNode pnode;
        int n = -1;
        if (tl_volume_lookup(vol, from, &pnode) == 0 && S_ISREG(pnode.mode)) {
            fprintf(stderr, "[macapps] dmg: streaming %s (%llu bytes) directly from DMG\n",
                    st->pkgs.items[i], (unsigned long long)pnode.size);
            n = henge_tl_import_pkg_node(vol, &pnode, dir, pkg_err, sizeof pkg_err);
        } else {
            char tmp[2048], why[512] = "";
            snprintf(tmp, sizeof tmp, "%s/.macrunner_dmg_pkg_%d_%d.pkg", dir, (int)getpid(), i);
            unlink(tmp);
            fprintf(stderr, "[macapps] dmg: extracting %s to import its package\n", st->pkgs.items[i]);
            if (tl_volume_extract(vol, from, tmp, why, sizeof why) != 0) {
                fprintf(stderr, "[macapps] dmg: could not extract %s: %s\n", st->pkgs.items[i], why);
                snprintf(err, errlen, "Could not copy %s: %s", st->pkgs.items[i], why);
                unlink(tmp);
                continue;
            }
            n = henge_tl_import_pkg(tmp, dir, pkg_err, sizeof pkg_err);
            unlink(tmp);
        }
        fprintf(stderr, "[macapps] dmg: package %s -> %d (%s)\n", st->pkgs.items[i], n, pkg_err);
        if (n > 0) copied = n;
        else snprintf(err, errlen, "%s", pkg_err[0] ? pkg_err : "could not install the package in the disk image");
    }
    /* Or the app may sit inside a folder in the image. */
    DmgNames apps = {0};
    if (!copied && !st->from.count && !st->pkgs.count) {
        int budget = 4000;
        dmg_scan_apps(vol, "/", &root, 0, &apps, &budget);
        for (int i = 0; i < apps.count; i++) {
            const char *base = strrchr(apps.items[i], '/');
            base = base ? base + 1 : apps.items[i];
            char to[2048], why[512] = "";
            snprintf(to, sizeof to, "%s/%s", dir, base);
            fprintf(stderr, "[macapps] dmg: copying %s -> %s\n", apps.items[i], to);
            if (tl_volume_extract(vol, apps.items[i], to, why, sizeof why) == 0) copied++;
            else snprintf(err, errlen, "Could not copy %s: %s", apps.items[i], why);
        }
    }
    int had_candidates = st->from.count > 0 || st->pkgs.count > 0;
    int nroot = st->nroot;
    char summary[sizeof st->summary];
    memcpy(summary, st->summary, sizeof summary);
    dmg_names_free(&st->from), dmg_names_free(&st->names), dmg_names_free(&st->pkgs);
    dmg_names_free(&apps);
    if (!copied) {
        const char *kind = tl_volume_kind(vol);
        const char *vn = tl_volume_name(vol);
        if (had_candidates) {
            /* errors from the copy/package attempts are already in err */
            if (!err || !*err) snprintf(err, errlen, "The disk image holds no usable app or program.");
        } else if (nroot) {
            snprintf(err, errlen, "No app or program at the top level of this %s image (%s): %s", kind ?: "disk",
                     vn && *vn ? vn : "untitled", summary);
        } else {
            snprintf(err, errlen, "The %s volume \"%s\" has no files at its top level.", kind ?: "disk image",
                     vn && *vn ? vn : "untitled");
        }
        fprintf(stderr, "[macapps] dmg: %s\n", err ? err : "no app found");
    }
    free(st);
    tl_volume_close(vol);
    tl_disk_close(disk);
    return copied;
}

/* The arm64 slice's load commands: which libraries it links and what platform it was built for. */
static void scan_slice(int fd, uint64_t off, HengeTlInfo *info, int *appkit, int *swiftui, int *catalyst) {
    struct mach_header_64 mh;
    if (pread(fd, &mh, sizeof mh, (off_t)off) != sizeof mh || mh.magic != MH_MAGIC_64 || mh.sizeofcmds > (1u << 24)) return;
    uint8_t *cmds = malloc(mh.sizeofcmds);
    if (!cmds || pread(fd, cmds, mh.sizeofcmds, (off_t)(off + sizeof mh)) != (ssize_t)mh.sizeofcmds) {
        free(cmds);
        return;
    }
    for (uint32_t i = 0, at = 0; i < mh.ncmds && at + sizeof(struct load_command) <= mh.sizeofcmds; i++) {
        const struct load_command *lc = (const void *)(cmds + at);
        if (!lc->cmdsize || at + lc->cmdsize > mh.sizeofcmds) break;
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB ||
            lc->cmd == LC_LAZY_LOAD_DYLIB || lc->cmd == LC_LOAD_UPWARD_DYLIB) {
            const struct dylib_command *d = (const void *)lc;
            if (d->dylib.name.offset < lc->cmdsize) {
                const char *name = (const char *)lc + d->dylib.name.offset;
                size_t room = lc->cmdsize - d->dylib.name.offset;
                if (memchr(name, 0, room)) {
                    info->libraries++;
                    if (strstr(name, "/AppKit.framework/") || strstr(name, "/Cocoa.framework/")) *appkit = 1;
                    if (strstr(name, "/SwiftUI.framework/")) *swiftui = 1;
                    if (strstr(name, "/System/iOSSupport/") || strstr(name, "/UIKit.framework/")) *catalyst = 1;
                }
            }
        } else if (lc->cmd == LC_BUILD_VERSION && ((const struct build_version_command *)lc)->platform == PLATFORM_MACCATALYST) {
            *catalyst = 1;
        }
        at += lc->cmdsize;
    }
    free(cmds);
}

/* One Mach-O file's arm64 code (the whole file, or its slice of a universal one): see scan_slice. */
static void scan_file(const char *path, HengeTlInfo *info, int *appkit, int *swiftui, int *catalyst) {
    int fd = open(path, O_RDONLY);
    if (fd >= 0) {
        uint32_t magic = 0;
        if (pread(fd, &magic, 4, 0) == 4) {
            if (magic == MH_MAGIC_64) scan_slice(fd, 0, info, appkit, swiftui, catalyst);
            else if (magic == FAT_CIGAM || magic == FAT_CIGAM_64) { /* universal: big-endian table */
                struct fat_header fh;
                if (pread(fd, &fh, sizeof fh, 0) == sizeof fh) {
                    uint32_t n = OSSwapBigToHostInt32(fh.nfat_arch);
                    int wide = magic == FAT_CIGAM_64;
                    for (uint32_t i = 0; i < n && i < 16; i++) {
                        uint64_t off = 0;
                        int32_t cpu = 0;
                        if (wide) {
                            struct fat_arch_64 a;
                            if (pread(fd, &a, sizeof a, (off_t)(sizeof fh + i * sizeof a)) != sizeof a) break;
                            cpu = (int32_t)OSSwapBigToHostInt32((uint32_t)a.cputype), off = OSSwapBigToHostInt64(a.offset);
                        } else {
                            struct fat_arch a;
                            if (pread(fd, &a, sizeof a, (off_t)(sizeof fh + i * sizeof a)) != sizeof a) break;
                            cpu = (int32_t)OSSwapBigToHostInt32((uint32_t)a.cputype), off = OSSwapBigToHostInt32(a.offset);
                        }
                        if (cpu == CPU_TYPE_ARM64) {
                            scan_slice(fd, off, info, appkit, swiftui, catalyst);
                            break;
                        }
                    }
                }
            }
        }
        close(fd);
    }
}

/* An app's own frameworks and libraries (Contents/Frameworks): a Chromium or Electron app's program links only
   libSystem and loads its framework, which is where AppKit shows. */
static void scan_frameworks(const char *app, int *appkit, int *swiftui, int *catalyst) {
    char dir[1100];
    snprintf(dir, sizeof dir, "%s/Contents/Frameworks", app);
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        size_t n = strlen(e->d_name);
        char bin[2400];
        HengeTlInfo scratch;
        memset(&scratch, 0, sizeof scratch);
        if (n > 10 && !strcmp(e->d_name + n - 10, ".framework")) {
            snprintf(bin, sizeof bin, "%s/%s/%.*s", dir, e->d_name, (int)(n - 10), e->d_name);
            struct stat st;
            if (stat(bin, &st) != 0) snprintf(bin, sizeof bin, "%s/%s/Versions/Current/%.*s", dir, e->d_name, (int)(n - 10), e->d_name);
        } else if (n > 6 && !strcmp(e->d_name + n - 6, ".dylib")) {
            snprintf(bin, sizeof bin, "%s/%s", dir, e->d_name);
        } else continue;
        scan_file(bin, &scratch, appkit, swiftui, catalyst);
    }
    closedir(d);
}

int henge_tl_info(const char *path, HengeTlInfo *info, char *err, size_t errlen) {
    memset(info, 0, sizeof *info);
    TlAppInfo ai;
    if (tl_app_info(path, &ai, err, errlen) != 0) return -1;
    struct stat st;
    if (stat(path, &st) != 0) return snprintf(err, errlen, "%s", strerror(errno)), -1;
    if (S_ISDIR(st.st_mode)) snprintf(info->executable, sizeof info->executable, "%s/Contents/MacOS/%s", path, ai.executable);
    else snprintf(info->executable, sizeof info->executable, "%s", path);
    const char *base = strrchr(path, '/');
    snprintf(info->name, sizeof info->name, "%s", ai.name[0] ? ai.name : base ? base + 1 : path);
    snprintf(info->identifier, sizeof info->identifier, "%s", ai.identifier);
    snprintf(info->min_macos, sizeof info->min_macos, "%s", ai.min_macos[0] ? ai.min_macos : ai.build_min_macos);
    info->arm64 = ai.has_arm64 || ai.has_arm64e;
    info->x86_64 = ai.has_x86_64;
    int appkit = 0, swiftui = 0, catalyst = 0;
    scan_file(info->executable, info, &appkit, &swiftui, &catalyst);
    if (S_ISDIR(st.st_mode)) scan_frameworks(path, &appkit, &swiftui, &catalyst);
    int is_gui = catalyst || appkit || swiftui;
    info->kind = !info->arm64 ? (info->x86_64 ? (is_gui ? HENGE_TL_INTEL : HENGE_TL_PROGRAM) : HENGE_TL_INTEL)
               : catalyst ? HENGE_TL_CATALYST : appkit ? HENGE_TL_APPKIT
               : swiftui ? HENGE_TL_SWIFTUI : HENGE_TL_PROGRAM;
    return 0;
}

/* ---- running ---- */

static _Atomic int exit_code;

/* The program's exit() ends its own thread, not Henge. */
static void guest_exit(int code) {
    fflush(NULL);
    atomic_store(&exit_code, code);
    pthread_exit(NULL);
}

static void *shim_lookup(const char *install_name, const char *symbol) {
    if (!strstr(install_name, "libSystem")) return NULL;
    if (!strcmp(symbol, "_exit") || !strcmp(symbol, "__exit") || !strcmp(symbol, "__Exit")) return (void *)guest_exit;
    return NULL;
}

static void log_line(const char *line) { fprintf(stderr, "%s\n", line); }

extern char **environ;

typedef struct RunArgs {
    TlImage *exe;
    const char *path;
    int argc;
    const char **argv;
    int rc;
} RunArgs;

static int parse_cli_args(const char *path, const char *extra, char **buf_out, const char ***argv_out) {
    *buf_out = NULL;
    size_t cap = 16;
    const char **argv = calloc(cap, sizeof(char *));
    int argc = 0;
    argv[argc++] = path;
    if (extra && *extra) {
        char *buf = strdup(extra);
        *buf_out = buf;
        char *p = buf;
        while (*p) {
            while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
            if (!*p) break;
            if ((size_t)(argc + 2) >= cap) {
                cap *= 2;
                argv = realloc(argv, cap * sizeof(char *));
            }
            char *dst = p;
            argv[argc++] = dst;
            char quote = 0;
            while (*p) {
                if (quote) {
                    if (*p == quote) { quote = 0; p++; }
                    else if (*p == '\\' && quote == '"' && p[1]) { p++; *dst++ = *p++; }
                    else *dst++ = *p++;
                } else if (*p == '"' || *p == '\'') {
                    quote = *p++;
                } else if (*p == '\\' && p[1]) {
                    p++; *dst++ = *p++;
                } else if (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') {
                    p++; break;
                } else {
                    *dst++ = *p++;
                }
            }
            *dst = '\0';
        }
    }
    argv[argc] = NULL;
    *argv_out = argv;
    return argc;
}

static void *run_thread(void *opaque) {
    RunArgs *a = opaque;
    size_t n = 0;
    if (environ) {
        while (environ[n]) n++;
    }
    const char **envp = calloc(n + 3, sizeof(char *));
    size_t k = 0;
    int has_home = 0;
    const char *custom_home = getenv("HENGE_TL_HOME");
    char home_buf[1100];
    if (custom_home && *custom_home) {
        snprintf(home_buf, sizeof home_buf, "HOME=%s", custom_home);
        envp[k++] = home_buf;
        has_home = 1;
    }
    if (environ) {
        for (size_t i = 0; i < n; i++) {
            if (strncmp(environ[i], "HOME=", 5) == 0) {
                if (has_home) continue;
                has_home = 1;
            }
            envp[k++] = environ[i];
        }
    }
    if (!has_home) {
        const char *tmp = getenv("TMPDIR");
        snprintf(home_buf, sizeof home_buf, "HOME=%s", tmp && *tmp ? tmp : "/tmp");
        envp[k++] = home_buf;
    }
    envp[k] = NULL;
    a->rc = tl_run_main(a->exe, a->argc, a->argv, envp);
    free(envp);
    fflush(NULL);
    return NULL;
}

/* GUI apps set runs=1 via henge_tl_mark_ran(); CLI tools can run multiple times
   and concurrently alongside a GUI app (e.g. `tsh proxy db` + `DBX`). */
static _Atomic int runs;
int henge_tl_ran_program(void) { return atomic_load(&runs); }
void henge_tl_mark_ran(void) { atomic_store(&runs, 1); }

#define TL_CLI_SLOTS 8
static pthread_mutex_t g_cli_lock = PTHREAD_MUTEX_INITIALIZER;
static struct {
    char path[1024];
    TlImage *exe;
    int active_runs;
    uint64_t last_used;
} g_cli_cache[TL_CLI_SLOTS];
static int g_cli_used = 0;
static uint64_t g_cli_seq = 0;

void henge_tl_reset_cli_slots(void) {
    pthread_mutex_lock(&g_cli_lock);
    for (int i = 0; i < TL_CLI_SLOTS; i++) {
        if (g_cli_cache[i].active_runs == 0) {
            g_cli_cache[i].path[0] = '\0';
            g_cli_cache[i].exe = NULL;
            g_cli_cache[i].last_used = 0;
        }
    }
    int max_used = 0;
    for (int i = 0; i < TL_CLI_SLOTS; i++) {
        if (g_cli_cache[i].exe) max_used = i + 1;
    }
    g_cli_used = max_used;
    pthread_mutex_unlock(&g_cli_lock);
}

int henge_tl_run(const char *path, const char *out_path, char *err, size_t errlen) {
    int vm = henge_vm_state();
    if (vm == 1 || vm == 3 || vm == 4) return snprintf(err, errlen, "Stop the Mac first: a Mac app and a Mac cannot run at once."), -1;
    HengeDualMapping *jit = henge_ios_jit_get_mapping();
    if (!jit || !jit->rw_addr || !jit->rx_addr) return snprintf(err, errlen, "Turn on JIT first."), -1;
    if (jit->size < 2 * (size_t)TL_REGION) return snprintf(err, errlen, "The JIT region is too small."), -1;
    int max_slots = (int)(jit->size / (size_t)TL_REGION) - 1;
    if (max_slots > TL_CLI_SLOTS) max_slots = TL_CLI_SLOTS;
    if (max_slots < 1) max_slots = 1;

    TlImage *exe = NULL;
    int slot = -1;
    pthread_mutex_lock(&g_cli_lock);
    for (int i = 0; i < g_cli_used && i < max_slots; i++) {
        if (g_cli_cache[i].exe && strcmp(g_cli_cache[i].path, path) == 0) {
            exe = g_cli_cache[i].exe;
            slot = i;
            break;
        }
    }
    if (!exe) {
        /* Prefer an empty slot first; if all slots are populated, recycle the least-recently-used idle slot. */
        for (int i = 0; i < max_slots; i++) {
            if (!g_cli_cache[i].exe) { slot = i; break; }
        }
        if (slot < 0) {
            uint64_t oldest = UINT64_MAX;
            for (int i = 0; i < max_slots; i++) {
                if (g_cli_cache[i].active_runs == 0 && g_cli_cache[i].last_used < oldest) {
                    oldest = g_cli_cache[i].last_used;
                    slot = i;
                }
            }
        }
        if (slot < 0) {
            pthread_mutex_unlock(&g_cli_lock);
            return snprintf(err, errlen, "All %d concurrent CLI slots are currently busy.", max_slots), -1;
        }
        size_t at = jit->size - (size_t)(slot + 1) * TL_REGION;
        TlHost host;
        memset(&host, 0, sizeof host);
        tl_host_init_region(&host, jit->rx_addr + at, jit->rw_addr + at, TL_REGION);
        host.map_install_name = tl_ios_map_install_name;
        host.shim_lookup = shim_lookup;
        host.log = log_line;
        fprintf(stderr, "henge: tl: loading CLI slot %d: %s\n", slot, path);
        exe = tl_load(&host, path, err, errlen);
        if (!exe) {
            pthread_mutex_unlock(&g_cli_lock);
            fprintf(stderr, "henge: tl: %s\n", err);
            return -1;
        }
        strlcpy(g_cli_cache[slot].path, path, sizeof(g_cli_cache[slot].path));
        g_cli_cache[slot].exe = exe;
        if (slot + 1 > g_cli_used) g_cli_used = slot + 1;
        fprintf(stderr, "henge: tl: loaded CLI at %p, %zu bytes, %d missing symbols\n", tl_image_base(exe), tl_image_size(exe), tl_missing_count());
    }
    g_cli_cache[slot].active_runs++;
    g_cli_cache[slot].last_used = ++g_cli_seq;
    pthread_mutex_unlock(&g_cli_lock);

    char *arg_buf = NULL;
    const char **argv = NULL;
    int argc = parse_cli_args(path, getenv("HENGE_TL_EXTRA_ARGS"), &arg_buf, &argv);

    int out = -1, saved1 = -1, saved2 = -1;
    if (out_path && *out_path) {
        out = open(out_path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
        fflush(NULL);
        saved1 = dup(1);
        saved2 = dup(2);
        if (out >= 0) dup2(out, 1), dup2(out, 2);
    }

    RunArgs a = {exe, path, argc, argv, -1};
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8u << 20);
    pthread_t t;
    int started = pthread_create(&t, &attr, run_thread, &a) == 0;
    pthread_attr_destroy(&attr);
    if (started) pthread_join(t, NULL);

    pthread_mutex_lock(&g_cli_lock);
    if (slot >= 0 && slot < TL_CLI_SLOTS && g_cli_cache[slot].active_runs > 0) g_cli_cache[slot].active_runs--;
    pthread_mutex_unlock(&g_cli_lock);

    fflush(NULL);
    if (saved1 >= 0) dup2(saved1, 1), close(saved1);
    if (saved2 >= 0) dup2(saved2, 2), close(saved2);
    if (out >= 0) close(out);
    free(argv);
    free(arg_buf);

    if (!started) return snprintf(err, errlen, "No thread for the program."), -1;
    fprintf(stderr, "henge: tl: %s returned %d\n", path, a.rc);
    return a.rc;
}


/* ---- built-in streaming tar extractor (USTAR + PAX + GNU LongLink + base-256 + gzip/bzip2/xz) ---- */
#include <bzlib.h>
#include <compression.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <zlib.h>

static unsigned long long g_tl_tar_done = 0;
static unsigned long long g_tl_tar_total = 0;

void henge_tl_tar_progress(unsigned long long *done, unsigned long long *total) {
    if (done) *done = __atomic_load_n(&g_tl_tar_done, __ATOMIC_RELAXED);
    if (total) *total = __atomic_load_n(&g_tl_tar_total, __ATOMIC_RELAXED);
}

typedef enum {
    TL_TAR_PLAIN = 0,
    TL_TAR_GZIP = 1,
    TL_TAR_BZIP2 = 2,
    TL_TAR_XZ = 3
} TlTarKind;

typedef struct {
    TlTarKind kind;
    FILE *fp;
    gzFile gz;
    BZFILE *bz;
    int bz_eof;
    compression_stream xz;
    int xz_init;
    int xz_eof;
    unsigned char *xz_in;
    size_t xz_in_cap;
} TlTarStream;

static int tl_tar_stream_open(TlTarStream *s, const char *path, char *err, size_t errlen) {
    memset(s, 0, sizeof(*s));
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        if (err && errlen) snprintf(err, errlen, "cannot open %s: %s", path, strerror(errno));
        return -1;
    }
    unsigned char magic[6] = {0};
    size_t got = fread(magic, 1, sizeof(magic), fp);
    if (got >= 6 && magic[0] == 0xfd && magic[1] == '7' && magic[2] == 'z' &&
        magic[3] == 'X' && magic[4] == 'Z' && magic[5] == 0x00) {
        rewind(fp);
        if (compression_stream_init(&s->xz, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) != COMPRESSION_STATUS_OK) {
            fclose(fp);
            if (err && errlen) snprintf(err, errlen, "cannot initialize xz decoder for %s", path);
            return -1;
        }
        s->xz_in_cap = 65536;
        s->xz_in = malloc(s->xz_in_cap);
        if (!s->xz_in) {
            compression_stream_destroy(&s->xz);
            fclose(fp);
            if (err && errlen) snprintf(err, errlen, "out of memory opening xz archive %s", path);
            return -1;
        }
        s->xz.src_ptr = s->xz_in;
        s->xz.src_size = 0;
        s->xz_init = 1;
        s->fp = fp;
        s->kind = TL_TAR_XZ;
        return 0;
    }
    if (got >= 2 && magic[0] == 0x1f && magic[1] == 0x8b) {
        fclose(fp);
        s->gz = gzopen(path, "rb");
        if (!s->gz) {
            if (err && errlen) snprintf(err, errlen, "cannot open gzip archive %s", path);
            return -1;
        }
        gzbuffer(s->gz, 256 * 1024);
        s->kind = TL_TAR_GZIP;
        return 0;
    }
    if (got >= 3 && magic[0] == 'B' && magic[1] == 'Z' && magic[2] == 'h') {
        rewind(fp);
        int bzerr = BZ_OK;
        s->bz = BZ2_bzReadOpen(&bzerr, fp, 0, 0, NULL, 0);
        if (!s->bz || bzerr != BZ_OK) {
            if (s->bz) BZ2_bzReadClose(&bzerr, s->bz);
            fclose(fp);
            if (err && errlen) snprintf(err, errlen, "cannot open bzip2 archive %s (bzerr %d)", path, bzerr);
            return -1;
        }
        s->fp = fp;
        s->kind = TL_TAR_BZIP2;
        return 0;
    }
    rewind(fp);
    s->fp = fp;
    s->kind = TL_TAR_PLAIN;
    return 0;
}

static void tl_tar_stream_close(TlTarStream *s) {
    if (s->kind == TL_TAR_GZIP && s->gz) {
        gzclose(s->gz);
        s->gz = NULL;
    } else if (s->kind == TL_TAR_BZIP2) {
        int bzerr = BZ_OK;
        if (s->bz) { BZ2_bzReadClose(&bzerr, s->bz); s->bz = NULL; }
        if (s->fp) { fclose(s->fp); s->fp = NULL; }
    } else if (s->kind == TL_TAR_XZ) {
        if (s->xz_init) { compression_stream_destroy(&s->xz); s->xz_init = 0; }
        free(s->xz_in);
        s->xz_in = NULL;
        if (s->fp) { fclose(s->fp); s->fp = NULL; }
    } else if (s->fp) {
        fclose(s->fp);
        s->fp = NULL;
    }
}

static void tl_tar_stream_update_progress(TlTarStream *s, uint64_t pos) {
    uint64_t reported = pos;
    if (s->kind == TL_TAR_GZIP && s->gz) {
        z_off_t off = gzoffset(s->gz);
        if (off >= 0) reported = (uint64_t)off;
    } else if ((s->kind == TL_TAR_BZIP2 || s->kind == TL_TAR_XZ) && s->fp) {
        off_t off = ftello(s->fp);
        if (off >= 0) reported = (uint64_t)off;
    }
    __atomic_store_n(&g_tl_tar_done, (unsigned long long)reported, __ATOMIC_RELAXED);
}

static ssize_t tl_tar_stream_read(TlTarStream *s, void *dst, size_t n) {
    if (n == 0) return 0;
    if (s->kind == TL_TAR_PLAIN) {
        size_t r = fread(dst, 1, n, s->fp);
        if (r == 0 && ferror(s->fp)) return -1;
        return (ssize_t)r;
    }
    if (s->kind == TL_TAR_GZIP) {
        size_t total = 0;
        unsigned char *out = dst;
        while (total < n) {
            unsigned int chunk = (n - total) > (size_t)INT_MAX ? (unsigned int)INT_MAX : (unsigned int)(n - total);
            int r = gzread(s->gz, out + total, chunk);
            if (r < 0) return -1;
            if (r == 0) break;
            total += (size_t)r;
        }
        return (ssize_t)total;
    }
    if (s->kind == TL_TAR_XZ) {
        if (s->xz_eof) return 0;
        s->xz.dst_ptr = (uint8_t *)dst;
        s->xz.dst_size = n;
        while (s->xz.dst_size > 0) {
            int flags = 0;
            if (s->xz.src_size == 0) {
                size_t got = fread(s->xz_in, 1, s->xz_in_cap, s->fp);
                if (got == 0) {
                    if (ferror(s->fp)) return -1;
                    flags = COMPRESSION_STREAM_FINALIZE;
                }
                s->xz.src_ptr = s->xz_in;
                s->xz.src_size = got;
            }
            compression_status st = compression_stream_process(&s->xz, flags);
            if (st == COMPRESSION_STATUS_END) {
                s->xz_eof = 1;
                break;
            }
            if (st == COMPRESSION_STATUS_ERROR) return -1;
            if (flags == COMPRESSION_STREAM_FINALIZE && s->xz.dst_size == n) break;
        }
        return (ssize_t)(n - s->xz.dst_size);
    }
    if (s->bz_eof) return 0;
    size_t total = 0;
    unsigned char *out = dst;
    while (total < n) {
        int bzerr = BZ_OK;
        int chunk = (n - total) > (size_t)INT_MAX ? INT_MAX : (int)(n - total);
        int r = BZ2_bzRead(&bzerr, s->bz, out + total, chunk);
        if (r > 0) total += (size_t)r;
        if (bzerr == BZ_STREAM_END) {
            s->bz_eof = 1;
            break;
        }
        if (bzerr != BZ_OK) return -1;
        if (r == 0) break;
    }
    return (ssize_t)total;
}

static void tl_tar_set_err(char *err, size_t errlen, const char *fmt, ...) {
    if (!err || errlen == 0) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
}

static int tl_tar_is_zero(const unsigned char *h) {
    for (int i = 0; i < 512; i++) if (h[i]) return 0;
    return 1;
}

static int tl_tar_parse_num(const unsigned char *p, size_t n, uint64_t *out, int allow_b256) {
    if (allow_b256 && n > 0 && (p[0] & 0x80u)) {
        if (p[0] & 0x40u) return 0;
        uint64_t v = p[0] & 0x7fu;
        for (size_t i = 1; i < n; i++) {
            if (v > (UINT64_MAX >> 8)) return 0;
            v = (v << 8) | p[i];
        }
        *out = v;
        return 1;
    }
    size_t i = 0;
    while (i < n && (p[i] == ' ' || p[i] == '\0')) i++;
    if (i == n) { *out = 0; return 1; }
    uint64_t v = 0;
    int any = 0;
    for (; i < n && p[i] >= '0' && p[i] <= '7'; i++) {
        if (v > (UINT64_MAX >> 3)) return 0;
        v = (v << 3) | (uint64_t)(p[i] - '0');
        any = 1;
    }
    if (!any) return 0;
    if (i < n && p[i] != ' ' && p[i] != '\0') return 0;
    *out = v;
    return 1;
}

static int tl_tar_checksum_ok(const unsigned char *h) {
    uint64_t stored = 0;
    if (!tl_tar_parse_num(h + 148, 8, &stored, 0)) return 0;
    unsigned long usum = 0;
    long ssum = 0;
    for (int i = 0; i < 512; i++) {
        unsigned char c = (i >= 148 && i < 156) ? (unsigned char)' ' : h[i];
        usum += c;
        ssum += (signed char)c;
    }
    return ((uint64_t)usum == stored) || ((int64_t)stored == (int64_t)ssum);
}

static int tl_tar_sanitize_rel(const char *in, char *out, size_t outsz) {
    if (!in || outsz < 2) return 0;
    out[0] = '\0';
    size_t len = 0;
    const char *p = in;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *end = strchr(p, '/');
        size_t clen = end ? (size_t)(end - p) : strlen(p);
        if (clen == 1 && p[0] == '.') {
            p = end ? end : p + clen;
            continue;
        }
        if (clen == 2 && p[0] == '.' && p[1] == '.') {
            return 0;
        }
        if (len + (len ? 1 : 0) + clen >= outsz) return 0;
        if (len) out[len++] = '/';
        memcpy(out + len, p, clen);
        len += clen;
        out[len] = '\0';
        p = end ? end : p + clen;
    }
    return 1;
}

static int tl_tar_is_junk(const char *rel) {
    if (!rel || !rel[0]) return 1;
    if (strcmp(rel, "__MACOSX") == 0 || strncmp(rel, "__MACOSX/", 9) == 0) return 1;
    const char *base = strrchr(rel, '/');
    base = base ? base + 1 : rel;
    if (base[0] == '.' && base[1] == '_') return 1;
    if (strcmp(base, ".DS_Store") == 0) return 1;
    const char *p = rel;
    while (*p) {
        const char *sl = strchr(p, '/');
        size_t len = sl ? (size_t)(sl - p) : strlen(p);
        if ((len == 9 && memcmp(p, "PaxHeader", 9) == 0) ||
            (len > 11 && memcmp(p, "PaxHeaders.", 11) == 0)) return 1;
        if (!sl) break;
        p = sl + 1;
    }
    return 0;
}

static int tl_tar_mkdirs_under(const char *base, const char *rel, mode_t leaf_mode) {
    char tmp[PATH_MAX];
    int bn = snprintf(tmp, sizeof(tmp), "%s", base);
    if (bn <= 0 || (size_t)bn >= sizeof(tmp)) { errno = ENAMETOOLONG; return -1; }
    while (bn > 1 && tmp[bn - 1] == '/') tmp[--bn] = '\0';
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
        struct stat st;
        if (stat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) return -1;
    }
    if (!rel || !rel[0]) return 0;
    const char *p = rel;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *end = strchr(p, '/');
        size_t clen = end ? (size_t)(end - p) : strlen(p);
        if ((size_t)bn + 1 + clen >= sizeof(tmp)) { errno = ENAMETOOLONG; return -1; }
        tmp[bn++] = '/';
        memcpy(tmp + bn, p, clen);
        bn += (int)clen;
        tmp[bn] = '\0';
        mode_t m = end ? 0755 : leaf_mode;
        if (mkdir(tmp, m) != 0 && errno != EEXIST) {
            struct stat st;
            if (stat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) return -1;
        }
        p = end ? end : p + clen;
    }
    return 0;
}

static void tl_tar_parent(const char *rel, char *parent, size_t psz) {
    const char *sl = strrchr(rel, '/');
    if (!sl) { parent[0] = '\0'; return; }
    size_t n = (size_t)(sl - rel);
    if (n >= psz) n = psz - 1;
    memcpy(parent, rel, n);
    parent[n] = '\0';
}

static int tl_tar_write_all(int fd, const unsigned char *buf, size_t n) {
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, buf + off, n - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)w;
    }
    return 0;
}

static int tl_tar_skip(TlTarStream *s, uint64_t n, uint64_t *pos) {
    if (n == 0) return 0;
    if (s->kind == TL_TAR_PLAIN && n <= (uint64_t)INT64_MAX && fseeko(s->fp, (off_t)n, SEEK_CUR) == 0) {
        *pos += n;
        tl_tar_stream_update_progress(s, *pos);
        return 0;
    }
    unsigned char sink[16384];
    uint64_t rem = n;
    while (rem > 0) {
        size_t chunk = rem > sizeof(sink) ? sizeof(sink) : (size_t)rem;
        ssize_t r = tl_tar_stream_read(s, sink, chunk);
        if (r <= 0) return -1;
        rem -= (uint64_t)r;
        *pos += (uint64_t)r;
    }
    tl_tar_stream_update_progress(s, *pos);
    return 0;
}

static char *tl_tar_read_meta(TlTarStream *s, uint64_t size, uint64_t *pos, char *err, size_t errlen) {
    if (size > 16ULL * 1024ULL * 1024ULL) {
        tl_tar_set_err(err, errlen, "tar metadata block too large (%llu bytes)", (unsigned long long)size);
        return NULL;
    }
    char *m = malloc((size_t)size + 1);
    if (!m) {
        tl_tar_set_err(err, errlen, "out of memory reading tar metadata");
        return NULL;
    }
    ssize_t got = size ? tl_tar_stream_read(s, m, (size_t)size) : 0;
    if (got != (ssize_t)size) {
        free(m);
        tl_tar_set_err(err, errlen, "truncated tar metadata block");
        return NULL;
    }
    m[size] = '\0';
    *pos += (uint64_t)got;
    uint64_t pad = (512ULL - (size & 511ULL)) & 511ULL;
    if (tl_tar_skip(s, pad, pos) != 0) {
        free(m);
        tl_tar_set_err(err, errlen, "failed to skip tar metadata padding");
        return NULL;
    }
    return m;
}

static void tl_tar_parse_pax(const char *buf, size_t len,
                             char **out_path, char **out_link,
                             int *out_has_size, uint64_t *out_size) {
    size_t pos = 0;
    while (pos < len) {
        size_t start = pos;
        size_t rlen = 0;
        while (pos < len && buf[pos] >= '0' && buf[pos] <= '9') {
            if (rlen > (len - start)) break;
            rlen = rlen * 10 + (size_t)(buf[pos] - '0');
            pos++;
        }
        if (rlen < 5 || pos >= len || buf[pos] != ' ' || start + rlen > len) break;
        size_t kv_start = pos + 1;
        size_t kv_end = start + rlen;
        if (buf[kv_end - 1] == '\n') kv_end--;
        const char *eq = memchr(buf + kv_start, '=', kv_end - kv_start);
        if (eq) {
            size_t klen = (size_t)(eq - (buf + kv_start));
            const char *val = eq + 1;
            size_t vlen = (size_t)((buf + kv_end) - val);
            if (klen == 4 && memcmp(buf + kv_start, "path", 4) == 0) {
                free(*out_path);
                *out_path = malloc(vlen + 1);
                if (*out_path) { memcpy(*out_path, val, vlen); (*out_path)[vlen] = '\0'; }
            } else if (klen == 8 && memcmp(buf + kv_start, "linkpath", 8) == 0) {
                free(*out_link);
                *out_link = malloc(vlen + 1);
                if (*out_link) { memcpy(*out_link, val, vlen); (*out_link)[vlen] = '\0'; }
            } else if (klen == 4 && memcmp(buf + kv_start, "size", 4) == 0) {
                uint64_t sv = 0;
                int ok = (vlen > 0);
                for (size_t j = 0; j < vlen; j++) {
                    if (val[j] < '0' || val[j] > '9' || sv > (UINT64_MAX / 10)) { ok = 0; break; }
                    uint64_t d = (uint64_t)(val[j] - '0');
                    if (sv == UINT64_MAX / 10 && d > UINT64_MAX % 10) { ok = 0; break; }
                    sv = sv * 10 + d;
                }
                if (ok) { *out_has_size = 1; *out_size = sv; }
            }
        }
        pos = start + rlen;
    }
}

static int tl_tar_copy_fd_fallback(const char *src, const char *dst, unsigned char *buf, size_t bufsz, char *err, size_t errlen) {
    int in_fd = open(src, O_RDONLY);
    if (in_fd < 0) {
        tl_tar_set_err(err, errlen, "hardlink target open failed: %s (%s)", src, strerror(errno));
        return -1;
    }
    struct stat st;
    if (fstat(in_fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(in_fd);
        tl_tar_set_err(err, errlen, "hardlink target is not a regular file: %s", src);
        return -1;
    }
    int out_fd = open(dst, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (out_fd < 0) {
        close(in_fd);
        tl_tar_set_err(err, errlen, "hardlink copy create failed: %s (%s)", dst, strerror(errno));
        return -1;
    }
    for (;;) {
        ssize_t r = read(in_fd, buf, bufsz);
        if (r < 0) {
            if (errno == EINTR) continue;
            close(in_fd); close(out_fd);
            tl_tar_set_err(err, errlen, "hardlink copy read failed: %s", strerror(errno));
            return -1;
        }
        if (r == 0) break;
        if (tl_tar_write_all(out_fd, buf, (size_t)r) != 0) {
            close(in_fd); close(out_fd);
            tl_tar_set_err(err, errlen, "hardlink copy write failed: %s", strerror(errno));
            return -1;
        }
    }
    fchmod(out_fd, (st.st_mode & 0777) | 0600);
    close(in_fd);
    if (close(out_fd) != 0) {
        tl_tar_set_err(err, errlen, "hardlink copy close failed: %s", strerror(errno));
        return -1;
    }
    return 0;
}

int henge_tl_import_tar(const char *tar_path, const char *dest_dir, char *err, size_t errlen) {
    if (err && errlen) err[0] = '\0';
    __atomic_store_n(&g_tl_tar_done, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_tl_tar_total, 0, __ATOMIC_RELAXED);

    if (!tar_path || !dest_dir) {
        tl_tar_set_err(err, errlen, "invalid tar arguments");
        return -1;
    }
    struct stat arch_st;
    if (stat(tar_path, &arch_st) != 0) {
        tl_tar_set_err(err, errlen, "cannot stat %s: %s", tar_path, strerror(errno));
        return -1;
    }
    TlTarStream stream;
    if (tl_tar_stream_open(&stream, tar_path, err, errlen) != 0) {
        return -1;
    }
    const size_t bufsz = 1024 * 1024;
    unsigned char *buf = malloc(bufsz);
    if (!buf) {
        tl_tar_stream_close(&stream);
        tl_tar_set_err(err, errlen, "out of memory allocating tar buffer");
        return -1;
    }
    if (tl_tar_mkdirs_under(dest_dir, NULL, 0755) != 0) {
        free(buf); tl_tar_stream_close(&stream);
        tl_tar_set_err(err, errlen, "cannot create destination %s: %s", dest_dir, strerror(errno));
        return -1;
    }

    __atomic_store_n(&g_tl_tar_total, (unsigned long long)arch_st.st_size, __ATOMIC_RELAXED);

    char base[PATH_MAX];
    int blen = snprintf(base, sizeof(base), "%s", dest_dir);
    if (blen <= 0 || (size_t)blen >= sizeof(base)) {
        free(buf); tl_tar_stream_close(&stream);
        tl_tar_set_err(err, errlen, "destination path too long");
        return -1;
    }
    while (blen > 1 && base[blen - 1] == '/') base[--blen] = '\0';

    unsigned char hdr[512];
    char *pax_path = NULL, *pax_link = NULL;
    char *gnu_long_name = NULL, *gnu_long_link = NULL;
    int pax_has_size = 0;
    uint64_t pax_size = 0;
    uint64_t pos = 0;
    int entries = 0;
    int meta_seen = 0;
    int rc = 0;

    for (;;) {
        ssize_t got = tl_tar_stream_read(&stream, hdr, 512);
        if (got < 0) {
            tl_tar_set_err(err, errlen, "failed reading tar archive");
            rc = -1;
            break;
        }
        if (got == 0) {
            if (entries == 0 && !meta_seen) {
                tl_tar_set_err(err, errlen, "empty tar archive");
                rc = -1;
            }
            break;
        }
        if (got != 512) {
            tl_tar_set_err(err, errlen, "truncated tar header");
            rc = -1;
            break;
        }
        pos += 512;
        tl_tar_stream_update_progress(&stream, pos);

        if (tl_tar_is_zero(hdr)) break;

        if (!tl_tar_checksum_ok(hdr)) {
            tl_tar_set_err(err, errlen, "corrupt tar header checksum");
            rc = -1; break;
        }

        uint64_t hdr_mode = 0644, hdr_size = 0;
        if (!tl_tar_parse_num(hdr + 100, 8, &hdr_mode, 1) ||
            !tl_tar_parse_num(hdr + 124, 12, &hdr_size, 1)) {
            tl_tar_set_err(err, errlen, "invalid tar header mode/size");
            rc = -1; break;
        }
        unsigned char type = hdr[156];

        if (type == 'x') {
            meta_seen = 1;
            char *m = tl_tar_read_meta(&stream, hdr_size, &pos, err, errlen);
            if (!m) { rc = -1; break; }
            tl_tar_parse_pax(m, (size_t)hdr_size, &pax_path, &pax_link, &pax_has_size, &pax_size);
            free(m);
            continue;
        }
        if (type == 'g' || type == 'X') {
            meta_seen = 1;
            uint64_t pad = (512ULL - (hdr_size & 511ULL)) & 511ULL;
            if (tl_tar_skip(&stream, hdr_size + pad, &pos) != 0) {
                tl_tar_set_err(err, errlen, "failed to skip global pax header");
                rc = -1; break;
            }
            continue;
        }
        if (type == 'L') {
            meta_seen = 1;
            free(gnu_long_name);
            gnu_long_name = tl_tar_read_meta(&stream, hdr_size, &pos, err, errlen);
            if (!gnu_long_name) { rc = -1; break; }
            continue;
        }
        if (type == 'K') {
            meta_seen = 1;
            free(gnu_long_link);
            gnu_long_link = tl_tar_read_meta(&stream, hdr_size, &pos, err, errlen);
            if (!gnu_long_link) { rc = -1; break; }
            continue;
        }

        char raw_name[512];
        char raw_link[256];
        const char *chosen_name = NULL;
        const char *chosen_link = NULL;

        if (pax_path) chosen_name = pax_path;
        else if (gnu_long_name) chosen_name = gnu_long_name;
        else {
            char name_part[101], prefix_part[156];
            memcpy(name_part, hdr, 100); name_part[100] = '\0';
            prefix_part[0] = '\0';
            if (memcmp(hdr + 257, "ustar\0", 6) == 0 && hdr[345] != '\0') {
                memcpy(prefix_part, hdr + 345, 155); prefix_part[155] = '\0';
            }
            if (prefix_part[0]) snprintf(raw_name, sizeof(raw_name), "%s/%s", prefix_part, name_part);
            else snprintf(raw_name, sizeof(raw_name), "%s", name_part);
            chosen_name = raw_name;
        }

        if (pax_link) chosen_link = pax_link;
        else if (gnu_long_link) chosen_link = gnu_long_link;
        else {
            memcpy(raw_link, hdr + 157, 100); raw_link[100] = '\0';
            chosen_link = raw_link;
        }

        uint64_t fsize = pax_has_size ? pax_size : hdr_size;
        uint64_t pad = (512ULL - (fsize & 511ULL)) & 511ULL;

        char rel[PATH_MAX];
        char link_target[PATH_MAX];
        int name_ok = tl_tar_sanitize_rel(chosen_name, rel, sizeof(rel));
        int link_len = snprintf(link_target, sizeof(link_target), "%s", chosen_link ? chosen_link : "");

        free(pax_path); pax_path = NULL;
        free(pax_link); pax_link = NULL;
        free(gnu_long_name); gnu_long_name = NULL;
        free(gnu_long_link); gnu_long_link = NULL;
        pax_has_size = 0; pax_size = 0;

        if (!name_ok || link_len < 0 || (size_t)link_len >= sizeof(link_target)) {
            tl_tar_set_err(err, errlen, "unsafe or too-long path in tar archive");
            rc = -1; break;
        }

        if (tl_tar_is_junk(rel)) {
            if (tl_tar_skip(&stream, fsize + pad, &pos) != 0) {
                tl_tar_set_err(err, errlen, "failed to skip ignored tar entry");
                rc = -1; break;
            }
            continue;
        }

        char full[PATH_MAX];
        char parent[PATH_MAX];
        if (snprintf(full, sizeof(full), "%s/%s", base, rel) >= (int)sizeof(full)) {
            tl_tar_set_err(err, errlen, "extracted path too long: %s", rel);
            rc = -1; break;
        }
        tl_tar_parent(rel, parent, sizeof(parent));

        if (type == '5') {
            mode_t dmode = ((mode_t)hdr_mode & 0777) | 0700;
            if (tl_tar_mkdirs_under(base, rel, dmode) != 0) {
                tl_tar_set_err(err, errlen, "mkdir %s failed: %s", rel, strerror(errno));
                rc = -1; break;
            }
            if (tl_tar_skip(&stream, fsize + pad, &pos) != 0) {
                tl_tar_set_err(err, errlen, "skip dir payload failed");
                rc = -1; break;
            }
            entries++;
        } else if (type == '2') {
            if (tl_tar_mkdirs_under(base, parent, 0755) != 0) {
                tl_tar_set_err(err, errlen, "mkdir parent %s failed: %s", parent, strerror(errno));
                rc = -1; break;
            }
            unlink(full);
            if (symlink(link_target, full) != 0) {
                tl_tar_set_err(err, errlen, "symlink %s -> %s failed: %s", rel, link_target, strerror(errno));
                rc = -1; break;
            }
            if (tl_tar_skip(&stream, fsize + pad, &pos) != 0) {
                tl_tar_set_err(err, errlen, "skip symlink payload failed");
                rc = -1; break;
            }
            entries++;
        } else if (type == '1') {
            char target_rel[PATH_MAX], target_full[PATH_MAX];
            if (!tl_tar_sanitize_rel(link_target, target_rel, sizeof(target_rel)) ||
                !target_rel[0] ||
                snprintf(target_full, sizeof(target_full), "%s/%s", base, target_rel) >= (int)sizeof(target_full)) {
                tl_tar_set_err(err, errlen, "unsafe hardlink target: %s", link_target);
                rc = -1; break;
            }
            if (tl_tar_mkdirs_under(base, parent, 0755) != 0) {
                tl_tar_set_err(err, errlen, "mkdir parent %s failed: %s", parent, strerror(errno));
                rc = -1; break;
            }
            if (strcmp(target_full, full) != 0) {
                unlink(full);
                if (link(target_full, full) != 0) {
                    if (tl_tar_copy_fd_fallback(target_full, full, buf, bufsz, err, errlen) != 0) {
                        rc = -1; break;
                    }
                }
            }
            if (tl_tar_skip(&stream, fsize + pad, &pos) != 0) {
                tl_tar_set_err(err, errlen, "skip hardlink payload failed");
                rc = -1; break;
            }
            entries++;
        } else if (type == '0' || type == '\0' || type == '7') {
            if (tl_tar_mkdirs_under(base, parent, 0755) != 0) {
                tl_tar_set_err(err, errlen, "mkdir parent %s failed: %s", parent, strerror(errno));
                rc = -1; break;
            }
            unlink(full);
            int fd = open(full, O_WRONLY | O_CREAT | O_EXCL, 0644);
            if (fd < 0) {
                tl_tar_set_err(err, errlen, "create %s failed: %s", rel, strerror(errno));
                rc = -1; break;
            }
            uint64_t rem = fsize;
            while (rem > 0) {
                size_t chunk = rem > (uint64_t)bufsz ? bufsz : (size_t)rem;
                ssize_t r = tl_tar_stream_read(&stream, buf, chunk);
                if (r <= 0) {
                    tl_tar_set_err(err, errlen, "truncated file in tar: %s", rel);
                    rc = -1; break;
                }
                pos += (uint64_t)r;
                tl_tar_stream_update_progress(&stream, pos);
                if (tl_tar_write_all(fd, buf, (size_t)r) != 0) {
                    tl_tar_set_err(err, errlen, "write %s failed: %s", rel, strerror(errno));
                    rc = -1; break;
                }
                rem -= (uint64_t)r;
            }
            fchmod(fd, ((mode_t)hdr_mode & 0777) | 0600);
            if (close(fd) != 0 && rc == 0) {
                tl_tar_set_err(err, errlen, "close %s failed: %s", rel, strerror(errno));
                rc = -1;
            }
            if (rc != 0) break;
            if (tl_tar_skip(&stream, pad, &pos) != 0) {
                tl_tar_set_err(err, errlen, "skip file padding failed: %s", rel);
                rc = -1; break;
            }
            entries++;
        } else {
            if (tl_tar_skip(&stream, fsize + pad, &pos) != 0) {
                tl_tar_set_err(err, errlen, "skip special entry failed");
                rc = -1; break;
            }
        }
    }

    free(pax_path);
    free(pax_link);
    free(gnu_long_name);
    free(gnu_long_link);
    free(buf);
    tl_tar_stream_close(&stream);
    if (rc == 0) {
        __atomic_store_n(&g_tl_tar_done, (unsigned long long)arch_st.st_size, __ATOMIC_RELAXED);
        return entries > 0 ? entries : 1;
    }
    return -1;
}

/* ---- built-in macOS .pkg (XAR + pbzx/gzip + cpio) extractor ---- */

static uint64_t g_pkg_done, g_pkg_total, g_pkg_entries;
static int g_pkg_stage; /* 1: decompressing payload, 2: installing files */

void henge_tl_pkg_progress(uint64_t *done, uint64_t *total, int *stage, uint64_t *entries) {
    if (done) *done = __atomic_load_n(&g_pkg_done, __ATOMIC_RELAXED);
    if (total) *total = __atomic_load_n(&g_pkg_total, __ATOMIC_RELAXED);
    if (stage) *stage = __atomic_load_n(&g_pkg_stage, __ATOMIC_RELAXED);
    if (entries) *entries = __atomic_load_n(&g_pkg_entries, __ATOMIC_RELAXED);
}
static void pkg_progress_add(uint64_t n) { __atomic_fetch_add(&g_pkg_done, n, __ATOMIC_RELAXED); }
static void pkg_progress_entry(void) { __atomic_fetch_add(&g_pkg_entries, 1, __ATOMIC_RELAXED); }

static uint16_t pkg_be16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static uint32_t pkg_be32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }
static uint64_t pkg_be64(const uint8_t *p) { return ((uint64_t)pkg_be32(p) << 32) | pkg_be32(p + 4); }

static uint64_t pkg_parse_octal(const char *s, size_t n) {
    uint64_t v = 0;
    for (size_t i = 0; i < n; i++) {
        if (s[i] >= '0' && s[i] <= '7') v = (v << 3) | (uint64_t)(s[i] - '0');
    }
    return v;
}

static uint64_t pkg_parse_hex(const char *s, size_t n) {
    uint64_t v = 0;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= (uint64_t)(c - '0');
        else if (c >= 'a' && c <= 'f') v |= (uint64_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= (uint64_t)(c - 'A' + 10);
    }
    return v;
}

static int pkg_extract_cpio_file(FILE *cpio, const char *dest_dir, int *out_entries, char *err, size_t errlen) {
    unsigned char hdr[110];
    unsigned char *buf = malloc(256 * 1024);
    if (!buf) { tl_tar_set_err(err, errlen, "out of memory extracting pkg payload"); return -1; }
    int rc = 0;
    for (;;) {
        if (fread(hdr, 1, 6, cpio) < 6) break;
        int is_odc = (memcmp(hdr, "070707", 6) == 0);
        int is_newc = (memcmp(hdr, "070701", 6) == 0 || memcmp(hdr, "070702", 6) == 0);
        if (!is_odc && !is_newc) {
            tl_tar_set_err(err, errlen, "unsupported cpio format inside pkg payload");
            rc = -1; break;
        }
        uint64_t mode = 0, namesize = 0, filesize = 0;
        size_t hdr_len = is_odc ? 76 : 110;
        if (fread(hdr + 6, 1, hdr_len - 6, cpio) < hdr_len - 6) {
            tl_tar_set_err(err, errlen, "truncated cpio header in pkg");
            rc = -1; break;
        }
        if (is_odc) {
            mode = pkg_parse_octal((const char *)hdr + 18, 6);
            namesize = pkg_parse_octal((const char *)hdr + 59, 6);
            filesize = pkg_parse_octal((const char *)hdr + 65, 11);
        } else {
            mode = pkg_parse_hex((const char *)hdr + 14, 8);
            filesize = pkg_parse_hex((const char *)hdr + 54, 8);
            namesize = pkg_parse_hex((const char *)hdr + 94, 8);
        }
        if (namesize == 0 || namesize > 4096) {
            tl_tar_set_err(err, errlen, "invalid cpio path length in pkg");
            rc = -1; break;
        }
        char rawname[4097];
        if (fread(rawname, 1, (size_t)namesize, cpio) < (size_t)namesize) {
            tl_tar_set_err(err, errlen, "truncated cpio filename in pkg");
            rc = -1; break;
        }
        rawname[namesize] = '\0';
        size_t name_pad = is_newc ? ((4 - ((hdr_len + (size_t)namesize) & 3)) & 3) : 0;
        if (name_pad && fseeko(cpio, (off_t)name_pad, SEEK_CUR) != 0) { rc = -1; break; }

        if (strcmp(rawname, "TRAILER!!!") == 0) break;

        size_t data_pad = is_newc ? ((4 - ((size_t)filesize & 3)) & 3) : 0;
        char rel[PATH_MAX];
        if (!tl_tar_sanitize_rel(rawname, rel, sizeof rel) || rel[0] == '\0' || tl_tar_is_junk(rel)) {
            if (fseeko(cpio, (off_t)(filesize + data_pad), SEEK_CUR) != 0) { rc = -1; break; }
            continue;
        }
        /* Strip leading "Applications/" so .app bundles land directly in Mac Apps. */
        const char *use_rel = rel;
        if (strncmp(use_rel, "Applications/", 13) == 0) use_rel += 13;
        if (use_rel[0] == '\0') {
            if (fseeko(cpio, (off_t)(filesize + data_pad), SEEK_CUR) != 0) { rc = -1; break; }
            continue;
        }

        char full[PATH_MAX];
        if (snprintf(full, sizeof full, "%s/%s", dest_dir, use_rel) >= (int)sizeof full) {
            if (fseeko(cpio, (off_t)(filesize + data_pad), SEEK_CUR) != 0) { rc = -1; break; }
            continue;
        }
        mode_t ftype = (mode_t)(mode & S_IFMT);
        if (ftype == S_IFDIR) {
            tl_tar_mkdirs_under(dest_dir, use_rel, 0755);
            if (filesize + data_pad > 0) fseeko(cpio, (off_t)(filesize + data_pad), SEEK_CUR);
            (*out_entries)++;
            pkg_progress_entry();
        } else if (ftype == S_IFLNK && filesize < PATH_MAX) {
            char target[PATH_MAX];
            if (fread(target, 1, (size_t)filesize, cpio) < (size_t)filesize) { rc = -1; break; }
            target[filesize] = '\0';
            if (data_pad) fseeko(cpio, (off_t)data_pad, SEEK_CUR);
            char parent[PATH_MAX];
            tl_tar_parent(use_rel, parent, sizeof parent);
            if (parent[0]) tl_tar_mkdirs_under(dest_dir, parent, 0755);
            unlink(full);
            symlink(target, full);
            (*out_entries)++;
            pkg_progress_entry();
        } else if (ftype == S_IFREG) {
            char parent[PATH_MAX];
            tl_tar_parent(use_rel, parent, sizeof parent);
            if (parent[0]) tl_tar_mkdirs_under(dest_dir, parent, 0755);
            unlink(full);
            int fd = open(full, O_WRONLY | O_CREAT | O_TRUNC, ((mode_t)mode & 0777) | 0600);
            if (fd < 0) {
                if (fseeko(cpio, (off_t)(filesize + data_pad), SEEK_CUR) != 0) { rc = -1; break; }
                continue;
            }
            uint64_t rem = filesize;
            while (rem > 0) {
                size_t chunk = rem > 256 * 1024 ? 256 * 1024 : (size_t)rem;
                size_t got = fread(buf, 1, chunk, cpio);
                if (got == 0) { rc = -1; break; }
                if (tl_tar_write_all(fd, buf, got) != 0) { rc = -1; break; }
                rem -= got;
            }
            fchmod(fd, ((mode_t)mode & 0777) | 0600);
            close(fd);
            if (rc != 0) break;
            if (data_pad) fseeko(cpio, (off_t)data_pad, SEEK_CUR);
            (*out_entries)++;
            pkg_progress_entry();
        } else {
            if (filesize + data_pad > 0) fseeko(cpio, (off_t)(filesize + data_pad), SEEK_CUR);
        }
    }
    free(buf);
    return rc;
}

static int pkg_copy_range(FILE *src, uint64_t offset, uint64_t length, FILE *dst) {
    if (fseeko(src, (off_t)offset, SEEK_SET) != 0) return -1;
    unsigned char *buf = malloc(256 * 1024);
    if (!buf) return -1;
    int rc = 0;
    uint64_t rem = length;
    while (rem > 0) {
        size_t chunk = rem > 256 * 1024 ? 256 * 1024 : (size_t)rem;
        size_t got = fread(buf, 1, chunk, src);
        if (got == 0 || fwrite(buf, 1, got, dst) < got) { rc = -1; break; }
        pkg_progress_add(got);
        rem -= got;
    }
    free(buf);
    return rc;
}

/* Inflates a gzip or zlib stream (window_bits 15+16 for gzip, 15+32 to auto-detect). */
static int pkg_decompress_stream(FILE *src, uint64_t offset, uint64_t length, int window_bits, FILE *dst,
                                 char *err, size_t errlen) {
    if (fseeko(src, (off_t)offset, SEEK_SET) != 0) return -1;
    z_stream zs;
    memset(&zs, 0, sizeof zs);
    if (inflateInit2(&zs, window_bits) != Z_OK) return -1;
    uint8_t *inbuf = malloc(65536), *outbuf = malloc(256 * 1024);
    if (!inbuf || !outbuf) { free(inbuf); free(outbuf); inflateEnd(&zs); return -1; }
    uint64_t rem = length;
    int rc = 0;
    while (rem > 0) {
        size_t chunk = rem > 65536 ? 65536 : (size_t)rem;
        size_t got = fread(inbuf, 1, chunk, src);
        if (got == 0) { rc = -1; break; }
        pkg_progress_add(got);
        rem -= got;
        zs.next_in = inbuf;
        zs.avail_in = (uInt)got;
        while (zs.avail_in > 0) {
            zs.next_out = outbuf;
            zs.avail_out = 256 * 1024;
            int zrc = inflate(&zs, Z_NO_FLUSH);
            size_t produced = (256 * 1024) - zs.avail_out;
            if (produced > 0 && fwrite(outbuf, 1, produced, dst) < produced) { rc = -1; break; }
            if (zrc == Z_STREAM_END) { rem = 0; break; }
            if (zrc != Z_OK) { rc = -1; break; }
        }
        if (rc != 0) break;
    }
    free(inbuf);
    free(outbuf);
    inflateEnd(&zs);
    if (rc != 0) tl_tar_set_err(err, errlen, "failed to decompress compressed pkg payload");
    return rc;
}

static int pkg_decode_payload_to_cpio(FILE *pkg, uint64_t offset, uint64_t length, FILE *cpio_out, char *err, size_t errlen) {
    if (fseeko(pkg, (off_t)offset, SEEK_SET) != 0) return -1;
    unsigned char magic[6] = {0};
    if (length < 6 || fread(magic, 1, 6, pkg) < 6) return -1;

    if (memcmp(magic, "pbzx", 4) == 0) {
        unsigned char flags_buf[8];
        if (fseeko(pkg, (off_t)(offset + 4), SEEK_SET) != 0 || length < 12 || fread(flags_buf, 1, 8, pkg) < 8) return -1;
        uint64_t consumed = 12;
        uint8_t *outbuf = malloc(256 * 1024);
        if (!outbuf) return -1;
        int rc = 0;
        while (consumed + 16 <= length) {
            unsigned char chdr[16];
            if (fread(chdr, 1, 16, pkg) < 16) { rc = -1; break; }
            consumed += 16;
            uint64_t uncomp_sz = pkg_be64(chdr);
            uint64_t comp_sz = pkg_be64(chdr + 8);
            if (comp_sz == 0 || consumed + comp_sz > length) { rc = -1; break; }
            uint8_t *inbuf = malloc((size_t)comp_sz);
            if (!inbuf) { rc = -1; break; }
            if (fread(inbuf, 1, (size_t)comp_sz, pkg) < (size_t)comp_sz) { free(inbuf); rc = -1; break; }
            pkg_progress_add(16 + comp_sz);
            consumed += comp_sz;
            if (comp_sz == uncomp_sz && !(comp_sz >= 6 && inbuf[0] == 0xfd && inbuf[1] == '7' && inbuf[2] == 'z' && inbuf[3] == 'X' && inbuf[4] == 'Z')) {
                if (fwrite(inbuf, 1, (size_t)comp_sz, cpio_out) < (size_t)comp_sz) rc = -1;
            } else {
                compression_stream st;
                memset(&st, 0, sizeof st);
                if (compression_stream_init(&st, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) != COMPRESSION_STATUS_OK) {
                    free(inbuf); rc = -1; break;
                }
                st.src_ptr = inbuf;
                st.src_size = (size_t)comp_sz;
                for (;;) {
                    st.dst_ptr = outbuf;
                    st.dst_size = 256 * 1024;
                    compression_status cs = compression_stream_process(&st, COMPRESSION_STREAM_FINALIZE);
                    size_t produced = (256 * 1024) - st.dst_size;
                    if (produced > 0 && fwrite(outbuf, 1, produced, cpio_out) < produced) { rc = -1; break; }
                    if (cs == COMPRESSION_STATUS_END) break;
                    if (cs == COMPRESSION_STATUS_ERROR) { rc = -1; break; }
                    if (produced == 0 && st.src_size == 0) break;
                }
                compression_stream_destroy(&st);
            }
            free(inbuf);
            if (rc != 0) break;
        }
        free(outbuf);
        if (rc != 0) tl_tar_set_err(err, errlen, "failed to decompress pbzx pkg payload");
        return rc;
    }

    if (memcmp(magic, "070701", 6) == 0 || memcmp(magic, "070702", 6) == 0 || memcmp(magic, "070707", 6) == 0)
        return pkg_copy_range(pkg, offset, length, cpio_out);

    if ((magic[0] == 0x1f && magic[1] == 0x8b) ||
        (magic[0] == 0x78 && (magic[1] == 0x01 || magic[1] == 0x9c || magic[1] == 0xda)))
        return pkg_decompress_stream(pkg, offset, length, 15 + 32, cpio_out, err, errlen);

    tl_tar_set_err(err, errlen, "unsupported pkg payload compression");
    return -1;
}

/* ---- GOG macOS .pkg: the outer XAR's package.pkg/Scripts is a gzip stream of old-ASCII (070707) CPIO whose
   ./payload/ holds the game's .app. Stream it straight to files: uncompressed it can be 8+ GB. ---- */
typedef struct {
    FILE *fp;
    uint64_t remaining; /* compressed bytes left in this XAR entry */
    z_stream z;
    uint8_t in[65536];
    int ended, error;
} PkgGzStream;

static int pkg_gz_read(PkgGzStream *g, void *dst, size_t n) {
    uint8_t *out = dst;
    size_t got = 0;
    while (got < n) {
        if (g->z.avail_in == 0) {
            if (g->remaining == 0) break;
            size_t take = g->remaining < sizeof g->in ? (size_t)g->remaining : sizeof g->in;
            size_t r = fread(g->in, 1, take, g->fp);
            if (r != take) { g->error = 1; return -1; }
            g->remaining -= r;
            pkg_progress_add(r);
            g->z.next_in = g->in;
            g->z.avail_in = (uInt)r;
        }
        g->z.next_out = out + got;
        g->z.avail_out = (uInt)(n - got);
        uInt before_out = g->z.avail_out, before_in = g->z.avail_in;
        int rc = inflate(&g->z, Z_NO_FLUSH);
        got = n - g->z.avail_out;
        if (rc == Z_STREAM_END) { g->ended = 1; break; }
        if (rc != Z_OK) { g->error = 1; return -1; }
        if (g->z.avail_out == before_out && g->z.avail_in == before_in) { g->error = 1; return -1; }
    }
    return (int)got;
}

static int pkg_gz_skip(PkgGzStream *g, uint64_t n) {
    uint8_t buf[16384];
    while (n > 0) {
        size_t take = n > sizeof buf ? sizeof buf : (size_t)n;
        int r = pkg_gz_read(g, buf, take);
        if (r != (int)take) return -1;
        n -= (uint64_t)r;
    }
    return 0;
}

/* Returns the number of payload/ files/dirs extracted (0 when Scripts is not a GOG payload, e.g. an Apple
   installer Scripts archive), or -1 with err set. *out_entries is not changed on failure before payload entries. */
static int pkg_extract_gog_scripts(FILE *pkg, uint64_t offset, uint64_t length, const char *dest_dir, int *out_entries,
                                   char *err, size_t errlen) {
    if (fseeko(pkg, (off_t)offset, SEEK_SET) != 0) return -1;
    PkgGzStream g;
    memset(&g, 0, sizeof g);
    g.fp = pkg;
    g.remaining = length;
    if (inflateInit2(&g.z, 15 + 32) != Z_OK) return -1;
    uint8_t *copy = malloc(256 * 1024);
    if (!copy) { inflateEnd(&g.z); return -1; }
    int rc = 0, entries = 0, saw_gog = 0;
    for (;;) {
        uint8_t hdr[76];
        int got = pkg_gz_read(&g, hdr, 76);
        if (got == 0) break;
        if (got != 76) { rc = -1; tl_tar_set_err(err, errlen, "truncated GOG Scripts CPIO"); break; }
        if (memcmp(hdr, "070707", 6) != 0) {
            if (entries == 0 && !saw_gog) { rc = 0; break; } /* not GOG's old-ASCII CPIO */
            rc = -1; tl_tar_set_err(err, errlen, "unsupported CPIO format inside .pkg Scripts"); break;
        }
        uint64_t mode = pkg_parse_octal((const char *)hdr + 18, 6);
        uint64_t namesize = pkg_parse_octal((const char *)hdr + 59, 6);
        uint64_t filesize = pkg_parse_octal((const char *)hdr + 65, 11);
        if (namesize == 0 || namesize > 4096 || filesize > (20ull << 30)) {
            rc = -1; tl_tar_set_err(err, errlen, "invalid GOG CPIO header"); break;
        }
        char rawname[4097];
        if (pkg_gz_read(&g, rawname, (size_t)namesize) != (int)namesize) {
            rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO name"); break;
        }
        rawname[namesize] = '\0';
        if (rawname[namesize - 1] != '\0') {
            rc = -1; tl_tar_set_err(err, errlen, "unterminated GOG CPIO name"); break;
        }
        if (strcmp(rawname, "TRAILER!!!") == 0) break;
        char rel[PATH_MAX];
        const char *use_rel = NULL;
        if (tl_tar_sanitize_rel(rawname, rel, sizeof rel) && strncmp(rel, "payload/", 8) == 0 && rel[8] != '\0')
            use_rel = rel + 8;
        if (!use_rel) {
            if (pkg_gz_skip(&g, filesize) != 0) {
                rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO data"); break;
            }
            continue;
        }
        saw_gog = 1;
        char full[PATH_MAX];
        if (snprintf(full, sizeof full, "%s/%s", dest_dir, use_rel) >= (int)sizeof full) {
            if (pkg_gz_skip(&g, filesize) != 0) {
                rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO data"); break;
            }
            continue;
        }
        mode_t ftype = (mode_t)(mode & S_IFMT);
        if (ftype == S_IFDIR) {
            tl_tar_mkdirs_under(dest_dir, use_rel, 0755);
            if (pkg_gz_skip(&g, filesize) != 0) {
                rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO directory"); break;
            }
            entries++;
            if (out_entries) (*out_entries)++;
            pkg_progress_entry();
        } else if (ftype == S_IFLNK && filesize < PATH_MAX) {
            char target[PATH_MAX];
            if (pkg_gz_read(&g, target, (size_t)filesize) != (int)filesize) {
                rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO symlink"); break;
            }
            target[filesize] = '\0';
            char parent[PATH_MAX];
            tl_tar_parent(use_rel, parent, sizeof parent);
            if (parent[0]) tl_tar_mkdirs_under(dest_dir, parent, 0755);
            unlink(full);
            symlink(target, full);
            entries++;
            if (out_entries) (*out_entries)++;
            pkg_progress_entry();
        } else if (ftype == S_IFREG) {
            char parent[PATH_MAX];
            tl_tar_parent(use_rel, parent, sizeof parent);
            if (parent[0]) tl_tar_mkdirs_under(dest_dir, parent, 0755);
            unlink(full);
            int fd = open(full, O_WRONLY | O_CREAT | O_TRUNC, ((mode_t)mode & 0777) | 0600);
            if (fd < 0) {
                if (pkg_gz_skip(&g, filesize) != 0) {
                    rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO data"); break;
                }
                continue;
            }
            uint64_t remaining = filesize;
            while (remaining > 0) {
                size_t chunk = remaining > 256 * 1024 ? 256 * 1024 : (size_t)remaining;
                int r = pkg_gz_read(&g, copy, chunk);
                if (r != (int)chunk) { rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO file"); break; }
                if (tl_tar_write_all(fd, copy, chunk) != 0) {
                    int e = errno;
                    rc = -1;
                    tl_tar_set_err(err, errlen, "cannot write GOG game file %s: %s", use_rel, strerror(e));
                    break;
                }
                remaining -= (uint64_t)chunk;
            }
            fchmod(fd, ((mode_t)mode & 0777) | 0600);
            close(fd);
            if (rc != 0) break;
            entries++;
            if (out_entries) (*out_entries)++;
            pkg_progress_entry();
        } else {
            if (pkg_gz_skip(&g, filesize) != 0) {
                rc = -1; tl_tar_set_err(err, errlen, "truncated GOG CPIO data"); break;
            }
        }
    }
    free(copy);
    inflateEnd(&g.z);
    if (rc != 0) return -1;
    return entries;
}

static int pkg_xml_extract_u64(const char *start, const char *end, const char *open_tag, uint64_t *out) {
    const char *p = strstr(start, open_tag);
    if (!p || p >= end) return 0;
    p += strlen(open_tag);
    char *ep = NULL;
    unsigned long long v = strtoull(p, &ep, 10);
    if (!ep || ep == p) return 0;
    *out = (uint64_t)v;
    return 1;
}

static int pkg_import_fp(FILE *fp, const char *dest_dir, int depth, int *out_payloads, int *out_entries,
                         char *err, size_t errlen);

/* Extracts one XAR .pkg (flat component package or product archive whose components are nested .pkg files). */
static int pkg_import_file(const char *pkg_path, const char *dest_dir, int depth, int *out_payloads, int *out_entries,
                           char *err, size_t errlen) {
    if (depth > 4) {
        tl_tar_set_err(err, errlen, "pkg nesting is too deep");
        return -1;
    }
    FILE *fp = fopen(pkg_path, "rb");
    if (!fp) {
        tl_tar_set_err(err, errlen, "cannot open %s: %s", pkg_path, strerror(errno));
        return -1;
    }
    return pkg_import_fp(fp, dest_dir, depth, out_payloads, out_entries, err, errlen);
}

typedef struct {
    TlVolume *vol;
    TlNode node;
    uint64_t pos;
} DmgPkgStream;

static int dmg_pkg_read(void *cookie, char *buf, int n) {
    DmgPkgStream *s = (DmgPkgStream *)cookie;
    if (!s || n <= 0) return 0;
    if (s->pos >= s->node.size) return 0;
    uint64_t avail = s->node.size - s->pos;
    size_t want = (uint64_t)n > avail ? (size_t)avail : (size_t)n;
    ssize_t got = tl_volume_read(s->vol, &s->node, s->pos, buf, want);
    if (got < 0) return -1;
    s->pos += (uint64_t)got;
    return (int)got;
}

static fpos_t dmg_pkg_seek(void *cookie, fpos_t offset, int whence) {
    DmgPkgStream *s = (DmgPkgStream *)cookie;
    if (!s) return -1;
    int64_t next = 0;
    if (whence == SEEK_SET) next = (int64_t)offset;
    else if (whence == SEEK_CUR) next = (int64_t)s->pos + (int64_t)offset;
    else if (whence == SEEK_END) next = (int64_t)s->node.size + (int64_t)offset;
    else return -1;
    if (next < 0) return -1;
    s->pos = (uint64_t)next;
    return (fpos_t)s->pos;
}

static int dmg_pkg_close(void *cookie) {
    free(cookie);
    return 0;
}

static int henge_tl_import_pkg_node(TlVolume *vol, const TlNode *node, const char *dest_dir, char *err, size_t errlen) {
    if (!vol || !node || !dest_dir) {
        tl_tar_set_err(err, errlen, "invalid dmg pkg arguments");
        return -1;
    }
    DmgPkgStream *s = calloc(1, sizeof *s);
    if (!s) {
        tl_tar_set_err(err, errlen, "out of memory streaming .pkg from DMG");
        return -1;
    }
    s->vol = vol;
    s->node = *node;
    FILE *fp = funopen(s, dmg_pkg_read, NULL, dmg_pkg_seek, dmg_pkg_close);
    if (!fp) {
        free(s);
        tl_tar_set_err(err, errlen, "cannot open DMG .pkg stream");
        return -1;
    }
    __atomic_store_n(&g_pkg_done, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_total, node->size, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_stage, 1, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_entries, 0, __ATOMIC_RELAXED);
    int payloads = 0, entries = 0;
    int rc = pkg_import_fp(fp, dest_dir, 0, &payloads, &entries, err, errlen);
    if (rc != 0) return -1;
    return entries > 0 ? 1 : 0;
}

static int pkg_import_fp(FILE *fp, const char *dest_dir, int depth, int *out_payloads, int *out_entries,
                         char *err, size_t errlen) {
    uint8_t xhdr[28];
    if (fread(xhdr, 1, 28, fp) < 28 || memcmp(xhdr, "xar!", 4) != 0) {
        fclose(fp);
        tl_tar_set_err(err, errlen, "not a valid macOS .pkg (XAR) installer");
        return -1;
    }
    uint16_t hdr_size = pkg_be16(xhdr + 4);
    uint64_t toc_comp = pkg_be64(xhdr + 8);
    uint64_t toc_uncomp = pkg_be64(xhdr + 16);
    if (hdr_size < 28 || toc_comp == 0 || toc_uncomp == 0 || toc_uncomp > (32ull << 20)) {
        fclose(fp);
        tl_tar_set_err(err, errlen, "invalid .pkg table of contents");
        return -1;
    }
    uint8_t *zbuf = malloc((size_t)toc_comp);
    char *toc = malloc((size_t)toc_uncomp + 1);
    if (!zbuf || !toc) {
        free(zbuf); free(toc); fclose(fp);
        tl_tar_set_err(err, errlen, "out of memory reading .pkg TOC");
        return -1;
    }
    if (fseeko(fp, (off_t)hdr_size, SEEK_SET) != 0 || fread(zbuf, 1, (size_t)toc_comp, fp) < (size_t)toc_comp) {
        free(zbuf); free(toc); fclose(fp);
        tl_tar_set_err(err, errlen, "truncated .pkg table of contents");
        return -1;
    }
    uLongf ulen = (uLongf)toc_uncomp;
    if (uncompress((Bytef *)toc, &ulen, zbuf, (uLong)toc_comp) != Z_OK) {
        free(zbuf); free(toc); fclose(fp);
        tl_tar_set_err(err, errlen, "cannot inflate .pkg table of contents");
        return -1;
    }
    toc[ulen] = '\0';
    free(zbuf);

    uint64_t heap_start = (uint64_t)hdr_size + toc_comp;
    int payloads = 0, entries = 0, failures = 0, nested_seq = 0;
    char last_fail[256] = "";
    /* Walk <data> blocks rather than <name> text: newer XAR TOCs repeat a file's <name> (and wrap <ea> names),
       which previously extracted each Payload multiple times. Each payload file has exactly one <data> block. */
    const char *p = toc;
    const char *file_start = NULL;
    while (p && *p) {
        const char *next_file = strstr(p, "<file");
        const char *next_data = strstr(p, "<data>");
        if (!next_data) break;
        if (next_file && next_file < next_data) {
            file_start = next_file;
            p = next_file + 5;
            continue;
        }
        const char *data_tag = next_data;
        const char *data_end = strstr(data_tag + 6, "</data>");
        if (!data_end) break;
        const char *file_end = strstr(data_end, "</file>");
        p = data_end + 7;
        if (!file_start || !file_end) continue;
        const char *name_start = NULL, *name_end = NULL;
        int in_ea = 0;
        for (const char *q = file_start; q < file_end; ) {
            const char *lt = memchr(q, '<', (size_t)(file_end - q));
            if (!lt) break;
            if (strncmp(lt, "<ea", 3) == 0) { in_ea++; q = lt + 3; continue; }
            if (strncmp(lt, "</ea", 4) == 0) { if (in_ea > 0) in_ea--; q = lt + 4; continue; }
            if (in_ea == 0 && strncmp(lt, "<name>", 6) == 0) {
                const char *ne = strstr(lt + 6, "</name>");
                if (ne && ne < file_end) { name_start = lt + 6; name_end = ne; }
                break;
            }
            q = lt + 1;
        }
        if (!name_start || !name_end) continue;
        size_t nlen = (size_t)(name_end - name_start);
        int is_payload = (nlen == 7 && memcmp(name_start, "Payload", 7) == 0);
        int is_scripts = (nlen == 7 && memcmp(name_start, "Scripts", 7) == 0);
        int is_pkg = (depth < 4 && nlen > 4 && memcmp(name_start + nlen - 4, ".pkg", 4) == 0);
        if (!is_payload && !is_scripts && !is_pkg) continue;
        uint64_t off = 0, len = 0;
        if (!pkg_xml_extract_u64(data_tag, data_end, "<offset>", &off) ||
            !pkg_xml_extract_u64(data_tag, data_end, "<length>", &len) || len == 0)
            continue;
        if (is_payload) {
            payloads++;
            char payload_fail[256] = "";
            char tmp_path[PATH_MAX];
            snprintf(tmp_path, sizeof tmp_path, "%s/.macrunner_pkg_%d_%d.cpio", dest_dir, (int)getpid(), payloads);
            FILE *cpio_tmp = fopen(tmp_path, "w+b");
            if (cpio_tmp) {
                __atomic_store_n(&g_pkg_stage, 1, __ATOMIC_RELAXED);
                if (pkg_decode_payload_to_cpio(fp, heap_start + off, len, cpio_tmp, payload_fail, sizeof payload_fail) == 0) {
                    fflush(cpio_tmp);
                    rewind(cpio_tmp);
                    __atomic_store_n(&g_pkg_stage, 2, __ATOMIC_RELAXED);
                    if (pkg_extract_cpio_file(cpio_tmp, dest_dir, &entries, payload_fail, sizeof payload_fail) != 0)
                        failures++;
                } else {
                    failures++;
                }
                fclose(cpio_tmp);
                unlink(tmp_path);
                if (payload_fail[0]) snprintf(last_fail, sizeof last_fail, "%s", payload_fail);
                __atomic_store_n(&g_tl_tar_done, (unsigned long long)(heap_start + off + len), __ATOMIC_RELAXED);
            } else {
                failures++;
                snprintf(last_fail, sizeof last_fail, "cannot create temporary pkg payload file");
            }
        } else if (is_scripts) {
            /* GOG macOS installer: package.pkg/Scripts is a gzip CPIO with ./payload/<Game>.app; Apple component
               packages also carry Scripts archives, so only stream ones that are gzip and contain payload/ paths. */
            unsigned char magic[2] = {0};
            int compressed = 0;
            if (fseeko(fp, (off_t)(heap_start + off), SEEK_SET) == 0 && fread(magic, 1, 2, fp) == 2 &&
                ((magic[0] == 0x1f && magic[1] == 0x8b) ||
                 (magic[0] == 0x78 && (magic[1] == 0x01 || magic[1] == 0x9c || magic[1] == 0xda))))
                compressed = 1;
            if (compressed) {
                int before = entries;
                char scripts_err[256] = "";
                __atomic_store_n(&g_pkg_stage, 2, __ATOMIC_RELAXED);
                int got_entries = pkg_extract_gog_scripts(fp, heap_start + off, len, dest_dir, &entries, scripts_err,
                                                           sizeof scripts_err);
                if (got_entries > 0 && entries > before) {
                    payloads++;
                    __atomic_store_n(&g_tl_tar_done, (unsigned long long)(heap_start + off + len), __ATOMIC_RELAXED);
                } else if (got_entries < 0 && scripts_err[0]) {
                    snprintf(last_fail, sizeof last_fail, "%s", scripts_err);
                }
            }
        } else if (is_pkg) {
            nested_seq++;
            char raw_path[PATH_MAX], xar_path[PATH_MAX];
            snprintf(raw_path, sizeof raw_path, "%s/.macrunner_nested_%d_%d_%d.raw", dest_dir, (int)getpid(), depth,
                     nested_seq);
            snprintf(xar_path, sizeof xar_path, "%s/.macrunner_nested_%d_%d_%d.pkg", dest_dir, (int)getpid(), depth,
                     nested_seq);
            FILE *raw = fopen(raw_path, "w+b");
            int have = 0;
            if (raw) {
                if (pkg_copy_range(fp, heap_start + off, len, raw) == 0) {
                    fflush(raw);
                    fseeko(raw, 0, SEEK_SET);
                    unsigned char m[2] = {0};
                    have = fread(m, 1, 2, raw) == 2;
                    fclose(raw);
                    raw = NULL;
                    const char *use_path = raw_path;
                    if (have && m[0] == 0x1f && m[1] == 0x8b) {
                        FILE *gf = fopen(raw_path, "rb");
                        FILE *xf = fopen(xar_path, "wb");
                        if (gf && xf && pkg_decompress_stream(gf, 0, len, 16 + MAX_WBITS, xf, last_fail,
                                                              sizeof last_fail) == 0) {
                            use_path = xar_path;
                        } else {
                            have = 0;
                            failures++;
                            if (!last_fail[0])
                                snprintf(last_fail, sizeof last_fail, "cannot decompress nested pkg component");
                        }
                        if (gf) fclose(gf);
                        if (xf) fclose(xf);
                    }
                    if (have) {
                        int sub_payloads = 0, sub_entries = 0;
                        char sub_err[256] = "";
                        if (pkg_import_file(use_path, dest_dir, depth + 1, &sub_payloads, &sub_entries, sub_err,
                                            sizeof sub_err) == 0 && sub_payloads > 0) {
                            payloads += sub_payloads;
                            entries += sub_entries;
                        } else {
                            failures++;
                            if (sub_err[0]) snprintf(last_fail, sizeof last_fail, "%s", sub_err);
                        }
                    }
                } else {
                    failures++;
                    if (raw) fclose(raw);
                    snprintf(last_fail, sizeof last_fail, "cannot extract nested pkg component");
                }
            } else {
                failures++;
                snprintf(last_fail, sizeof last_fail, "cannot create temporary nested pkg file");
            }
            unlink(raw_path);
            unlink(xar_path);
        }
    }

    free(toc);
    fclose(fp);
    if (out_payloads) *out_payloads += payloads;
    if (out_entries) *out_entries += entries;
    if (payloads == 0) {
        tl_tar_set_err(err, errlen, "%s", last_fail[0] ? last_fail : "no Payload found inside .pkg installer");
        return -1;
    }
    if (entries == 0 && failures > 0) {
        tl_tar_set_err(err, errlen, "%s", last_fail[0] ? last_fail : "failed to extract pkg payload");
        return -1;
    }
    return 0;
}

int henge_tl_import_pkg(const char *pkg_path, const char *dest_dir, char *err, size_t errlen) {
    if (!pkg_path || !dest_dir) {
        tl_tar_set_err(err, errlen, "invalid pkg arguments");
        return -1;
    }
    struct stat st;
    if (stat(pkg_path, &st) != 0) {
        tl_tar_set_err(err, errlen, "cannot stat %s: %s", pkg_path, strerror(errno));
        return -1;
    }
    if (S_ISDIR(st.st_mode)) {
        /* Legacy bundle-style package: Contents/Archive.pax[.gz|.bz2|.xz]. */
        static const char *const arcs[] = { "Contents/Archive.pax.gz", "Contents/Archive.pax.bz2",
                                            "Contents/Archive.pax.xz", "Contents/Archive.pax" };
        char arc[PATH_MAX];
        for (size_t i = 0; i < sizeof arcs / sizeof arcs[0]; i++) {
            snprintf(arc, sizeof arc, "%s/%s", pkg_path, arcs[i]);
            if (access(arc, R_OK) == 0) return henge_tl_import_tar(arc, dest_dir, err, errlen);
        }
        tl_tar_set_err(err, errlen, "bundle-style .pkg has no Contents/Archive.pax archive");
        return -1;
    }
    __atomic_store_n(&g_tl_tar_total, (unsigned long long)st.st_size, __ATOMIC_RELAXED);
    __atomic_store_n(&g_tl_tar_done, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_total, (uint64_t)st.st_size, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_done, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_entries, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_stage, 1, __ATOMIC_RELAXED);
    int payloads = 0, entries = 0;
    char local_err[256] = "";
    if (pkg_import_file(pkg_path, dest_dir, 0, &payloads, &entries, local_err, sizeof local_err) != 0) {
        __atomic_store_n(&g_pkg_stage, 0, __ATOMIC_RELAXED);
        tl_tar_set_err(err, errlen, "%s", local_err[0] ? local_err : "cannot extract .pkg installer");
        return -1;
    }
    __atomic_store_n(&g_tl_tar_done, (unsigned long long)st.st_size, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_done, (uint64_t)st.st_size, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pkg_stage, 0, __ATOMIC_RELAXED);
    return entries > 0 ? entries : 1;
}

/* ---- On-device Mach-O compatibility inspector ---- */
#include <dlfcn.h>

static int compat_is_shimmed_lib(const char *name) {
    static const char *const shimmed[] = {
        "/AppKit.framework/", "/Cocoa.framework/", "/Carbon.framework/",
        "/ApplicationServices.framework/", "/HIToolbox.framework/", "/CoreAudio.framework/",
        "/OpenGL.framework/", "/IOKit.framework/", "/DiskArbitration.framework/",
        "/SystemConfiguration.framework/", "/ServiceManagement.framework/", "/ScriptingBridge.framework/",
        "/CoreWLAN.framework/", "/CoreMediaIO.framework/", "/PrintCore.framework/",
    };
    for (size_t i = 0; i < sizeof shimmed / sizeof *shimmed; i++) {
        if (strstr(name, shimmed[i])) return 1;
    }
    return 0;
}

static void compat_append_missing(char *buf, size_t sz, const char *install_name) {
    const char *base = strrchr(install_name, '/');
    const char *label = base ? base + 1 : install_name;
    if (strstr(buf, label)) return;
    size_t cur = strlen(buf);
    if (cur + strlen(label) + 3 >= sz) return;
    if (cur > 0) strlcat(buf, ", ", sz);
    strlcat(buf, label, sz);
}


/* ---- preflight API coverage: external imports with no iOS library or shim behind them ---- */
/* The loader answers a missing import with a stub (0), and apps die later when they hand that 0 to a system API.
   Before launching, walk every arm64 Mach-O in the app (chained fixups, dyld bind opcodes, or the symbol table)
   and check each non-weak external import against the same sources the loader will use: the runtime overrides,
   Henge's shim table, the ObjC runtime (classes), and the iOS frameworks named in the load commands. */

#include <mach-o/fixup-chains.h>
#include <mach-o/nlist.h>

void *hk_lookup(const char *install_name, const char *symbol); /* HKLookup.m */
extern void *objc_getClass(const char *name);

typedef struct {
    char **raw; /* "Framework|_symbol", deduplicated when reported */
    int nraw, craw;
    int imported;
} CompatGaps;

typedef struct {
    const char *name; /* into the load-command buffer */
    int weak, bundled, shimmed;
    void *handle;
} CompatDep;

static void compat_gap_push(CompatGaps *g, const char *label, const char *sym) {
    if (!g || !sym || g->nraw >= 60000) return;
    if (g->nraw == g->craw) {
        int nc = g->craw ? g->craw * 2 : 64;
        char **n = realloc(g->raw, (size_t)nc * sizeof *n);
        if (!n) return;
        g->raw = n;
        g->craw = nc;
    }
    size_t len = strlen(label) + 1 + strlen(sym) + 1;
    char *s = malloc(len);
    if (!s) return;
    snprintf(s, len, "%s|%s", label, sym);
    g->raw[g->nraw++] = s;
}

static void compat_gap_label(const char *lib, char *out, size_t sz) {
    if (!lib || !*lib) { snprintf(out, sz, "global"); return; }
    const char *fw = NULL;
    for (const char *p = lib; (p = strstr(p, ".framework/")) != NULL; p++) fw = p;
    if (fw) {
        const char *start = fw;
        while (start > lib && start[-1] != '/') start--;
        size_t n = (size_t)(fw - start);
        if (n >= sz) n = sz - 1;
        memcpy(out, start, n);
        out[n] = '\0';
        return;
    }
    const char *base = strrchr(lib, '/');
    base = base ? base + 1 : lib;
    snprintf(out, sz, "%s", base);
    char *dot = strchr(out, '.');
    if (dot && dot != out) *dot = '\0';
}

static int compat_import_available(const CompatDep *deps, int ndeps, int ordinal, const char *sym) {
    const CompatDep *dep = ordinal >= 1 && ordinal <= ndeps ? &deps[ordinal - 1] : NULL;
    const char *lib = dep ? dep->name : NULL;
    if (tl_runtime_lookup(sym)) return 1;
    if (hk_lookup(lib, sym)) return 1;
    if (sym[0] != '_') return 1;
    const char *name = sym + 1;
    if (!strncmp(name, "OBJC_CLASS_$_", 13)) {
        if (objc_getClass(name + 13)) return 1;
    } else if (!strncmp(name, "OBJC_METACLASS_$_", 17)) {
        if (objc_getClass(name + 17)) return 1;
    }
    if (dlsym(RTLD_DEFAULT, name)) return 1;
    if (dep && dep->handle && dlsym(dep->handle, name)) return 1;
    return 0;
}

static void compat_check_import(CompatGaps *g, const CompatDep *deps, int ndeps, int ordinal,
                                const char *sym, int weak) {
    if (weak || ordinal == 0 || !sym || !*sym) return;
    const CompatDep *dep = ordinal >= 1 && ordinal <= ndeps ? &deps[ordinal - 1] : NULL;
    if (dep && (dep->bundled || dep->weak)) return;
    if (ordinal == -1) return; /* the main executable's own exports */
    if (dep && !dep->shimmed && !dep->handle) return; /* wholly absent library: already in missing_list */
    g->imported++;
    if (compat_import_available(deps, ndeps, ordinal, sym)) return;
    char label[48];
    compat_gap_label(dep ? dep->name : NULL, label, sizeof label);
    compat_gap_push(g, label, sym);
}

static uint64_t compat_uleb(const uint8_t **pp, const uint8_t *end) {
    uint64_t r = 0;
    int shift = 0;
    while (*pp < end && shift < 64) {
        uint8_t b = *(*pp)++;
        r |= (uint64_t)(b & 0x7f) << shift;
        if (!(b & 0x80)) break;
        shift += 7;
    }
    return r;
}

static int64_t compat_sleb(const uint8_t **pp, const uint8_t *end) {
    int64_t r = 0;
    int shift = 0;
    uint8_t b = 0;
    while (*pp < end && shift < 64) {
        b = *(*pp)++;
        r |= (int64_t)(b & 0x7f) << shift;
        shift += 7;
        if (!(b & 0x80)) break;
    }
    if (shift < 64 && (b & 0x40)) r |= -(int64_t)1 << shift;
    return r;
}

static void compat_scan_bind_stream(const uint8_t *p, const uint8_t *end, CompatGaps *g,
                                    const CompatDep *deps, int ndeps) {
    int ordinal = 0, weak = 0;
    const char *sym = NULL;
    while (p < end) {
        uint8_t b = *p++;
        uint8_t op = b & BIND_OPCODE_MASK, imm = b & BIND_IMMEDIATE_MASK;
        switch (op) {
        case BIND_OPCODE_DONE: break;
        case BIND_OPCODE_SET_DYLIB_ORDINAL_IMM: ordinal = imm; break;
        case BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB: ordinal = (int)compat_uleb(&p, end); break;
        case BIND_OPCODE_SET_DYLIB_SPECIAL_IMM: ordinal = imm ? (int)(int8_t)(0xF0 | imm) : 0; break;
        case BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM: {
            weak = (imm & BIND_SYMBOL_FLAGS_WEAK_IMPORT) != 0;
            sym = (const char *)p;
            const uint8_t *z = memchr(p, 0, (size_t)(end - p));
            if (!z) return;
            p = z + 1;
            break;
        }
        case BIND_OPCODE_SET_TYPE_IMM: break;
        case BIND_OPCODE_SET_ADDEND_SLEB: (void)compat_sleb(&p, end); break;
        case BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB: (void)compat_uleb(&p, end); break;
        case BIND_OPCODE_ADD_ADDR_ULEB: (void)compat_uleb(&p, end); break;
        case BIND_OPCODE_DO_BIND:
            if (sym) compat_check_import(g, deps, ndeps, ordinal, sym, weak);
            break;
        case BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB:
            if (sym) compat_check_import(g, deps, ndeps, ordinal, sym, weak);
            (void)compat_uleb(&p, end);
            break;
        case BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED:
            if (sym) compat_check_import(g, deps, ndeps, ordinal, sym, weak);
            break;
        case BIND_OPCODE_DO_BIND_ULEB_TIMES_SKIPPING_ULEB:
            (void)compat_uleb(&p, end);
            (void)compat_uleb(&p, end);
            if (sym) compat_check_import(g, deps, ndeps, ordinal, sym, weak);
            break;
        case BIND_OPCODE_THREADED:
            if (imm == BIND_SUBOPCODE_THREADED_SET_BIND_ORDINAL_TABLE_SIZE_ULEB)
                (void)compat_uleb(&p, end);
            break;
        default: break;
        }
    }
}

static void compat_scan_chained(FILE *fp, uint64_t slice_off, const struct linkedit_data_command *lc,
                                CompatGaps *g, const CompatDep *deps, int ndeps) {
    if (lc->datasize < sizeof(struct dyld_chained_fixups_header) || lc->datasize > (256u << 20)) return;
    uint8_t *data = malloc((size_t)lc->datasize);
    if (!data) return;
    if (fseeko(fp, (off_t)(slice_off + lc->dataoff), SEEK_SET) != 0 ||
        fread(data, 1, (size_t)lc->datasize, fp) != (size_t)lc->datasize) {
        free(data);
        return;
    }
    const struct dyld_chained_fixups_header *h = (const void *)data;
    if (h->fixups_version == 0 && h->symbols_format == 0 && h->imports_offset < lc->datasize &&
        h->symbols_offset < lc->datasize) {
        const char *syms = (const char *)data + h->symbols_offset;
        size_t sym_space = (size_t)lc->datasize - h->symbols_offset;
        uint32_t isz = h->imports_format == DYLD_CHAINED_IMPORT ? 4 :
                       h->imports_format == DYLD_CHAINED_IMPORT_ADDEND ? 8 :
                       h->imports_format == DYLD_CHAINED_IMPORT_ADDEND64 ? 16 : 0;
        if (isz && (uint64_t)h->imports_offset + (uint64_t)isz * h->imports_count <= lc->datasize) {
            const uint8_t *imp = data + h->imports_offset;
            for (uint32_t i = 0; i < h->imports_count; i++) {
                int ordinal, weak = 0;
                uint32_t name_off;
                if (h->imports_format == DYLD_CHAINED_IMPORT) {
                    const struct dyld_chained_import *x = (const void *)(imp + 4 * i);
                    ordinal = x->lib_ordinal > 0xF0 ? (int8_t)x->lib_ordinal : x->lib_ordinal;
                    weak = x->weak_import;
                    name_off = x->name_offset;
                } else if (h->imports_format == DYLD_CHAINED_IMPORT_ADDEND) {
                    const struct dyld_chained_import_addend *x = (const void *)(imp + 8 * i);
                    ordinal = x->lib_ordinal > 0xF0 ? (int8_t)x->lib_ordinal : x->lib_ordinal;
                    weak = x->weak_import;
                    name_off = x->name_offset;
                } else {
                    const struct dyld_chained_import_addend64 *x = (const void *)(imp + 16 * i);
                    ordinal = x->lib_ordinal > 0xFFF0 ? (int16_t)x->lib_ordinal : x->lib_ordinal;
                    weak = x->weak_import;
                    name_off = x->name_offset;
                }
                if (name_off >= sym_space) continue;
                const char *sym = syms + name_off;
                size_t slen = 0;
                while (name_off + slen < sym_space && sym[slen]) slen++;
                if (slen == 0 || name_off + slen == sym_space) continue;
                compat_check_import(g, deps, ndeps, ordinal, sym, weak);
            }
        }
    }
    free(data);
}

static void compat_scan_symtab(FILE *fp, uint64_t slice_off, const struct symtab_command *st,
                               CompatGaps *g, const CompatDep *deps, int ndeps) {
    if (!st->nsyms || st->nsyms > 2000000 || st->strsize > (64u << 20)) return;
    size_t nbytes = (size_t)st->nsyms * sizeof(struct nlist_64);
    uint8_t *tab = malloc(nbytes), *strs = malloc(st->strsize ? st->strsize : 1);
    if (!tab || !strs) { free(tab); free(strs); return; }
    if (fseeko(fp, (off_t)(slice_off + st->symoff), SEEK_SET) == 0 &&
        fread(tab, 1, nbytes, fp) == nbytes &&
        fseeko(fp, (off_t)(slice_off + st->stroff), SEEK_SET) == 0 &&
        fread(strs, 1, st->strsize, fp) == st->strsize) {
        const struct nlist_64 *nl = (const void *)tab;
        for (uint32_t i = 0; i < st->nsyms; i++) {
            if ((nl[i].n_type & N_TYPE) != N_UNDF || nl[i].n_value != 0) continue;
            if (nl[i].n_un.n_strx == 0 || nl[i].n_un.n_strx >= st->strsize) continue;
            const char *sym = (const char *)strs + nl[i].n_un.n_strx;
            if (!memchr(sym, 0, st->strsize - nl[i].n_un.n_strx)) continue;
            int ord = (int)((nl[i].n_desc >> 8) & 0xff);
            if (ord == 0xFE) ord = -2; else if (ord == 0xFF) ord = -1;
            int weak = (nl[i].n_desc & N_WEAK_REF) != 0;
            compat_check_import(g, deps, ndeps, ord, sym, weak);
        }
    }
    free(tab);
    free(strs);
}

static void compat_scan_file(const char *path, CompatGaps *g) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return;
    uint8_t head[4096];
    size_t got = fread(head, 1, sizeof head, fp);
    if (got < sizeof(struct mach_header_64)) { fclose(fp); return; }
    uint32_t magic = *(const uint32_t *)head;
    uint64_t slice_off = 0;
    if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
        int swap = magic == FAT_CIGAM;
        const struct fat_header *fh = (const void *)head;
        uint32_t n = swap ? OSSwapInt32(fh->nfat_arch) : fh->nfat_arch;
        if (n > 32) n = 32;
        const struct fat_arch *fa = (const void *)(fh + 1);
        uint64_t arm64e_off = 0;
        int found = 0;
        for (uint32_t i = 0; i < n && (const uint8_t *)(fa + i + 1) <= head + got; i++) {
            uint32_t cpu = swap ? OSSwapInt32(fa[i].cputype) : fa[i].cputype;
            uint32_t sub = swap ? OSSwapInt32(fa[i].cpusubtype) : fa[i].cpusubtype;
            uint32_t off = swap ? OSSwapInt32(fa[i].offset) : fa[i].offset;
            if (cpu != CPU_TYPE_ARM64) continue;
            if ((sub & ~CPU_SUBTYPE_MASK) > CPU_SUBTYPE_ARM64_V8) { if (!arm64e_off) arm64e_off = off; }
            else { slice_off = off; found = 1; break; }
        }
        if (!found) {
            if (!arm64e_off) { fclose(fp); return; }
            slice_off = arm64e_off;
        }
    } else if (magic == MH_MAGIC_64) {
        const struct mach_header_64 *mh = (const void *)head;
        if (mh->cputype != CPU_TYPE_ARM64) { fclose(fp); return; }
    } else {
        fclose(fp);
        return;
    }
    struct mach_header_64 mh;
    if (fseeko(fp, (off_t)slice_off, SEEK_SET) != 0 || fread(&mh, 1, sizeof mh, fp) != sizeof mh ||
        mh.magic != MH_MAGIC_64 || mh.sizeofcmds == 0 || mh.sizeofcmds > (32u << 20)) {
        fclose(fp);
        return;
    }
    uint8_t *cmds = malloc(mh.sizeofcmds);
    if (!cmds) { fclose(fp); return; }
    if (fread(cmds, 1, mh.sizeofcmds, fp) != mh.sizeofcmds) { free(cmds); fclose(fp); return; }

    CompatDep deps[256];
    int ndeps = 0;
    const struct linkedit_data_command *chained = NULL;
    const struct dyld_info_command *dyld = NULL;
    const struct symtab_command *symtab = NULL;
    const uint8_t *p = cmds, *end = cmds + mh.sizeofcmds;
    for (uint32_t i = 0; i < mh.ncmds && p + sizeof(struct load_command) <= end; i++) {
        const struct load_command *lc = (const void *)p;
        if (lc->cmdsize < sizeof(struct load_command) || p + lc->cmdsize > end) break;
        switch (lc->cmd) {
        case LC_LOAD_DYLIB: case LC_LOAD_WEAK_DYLIB: case LC_REEXPORT_DYLIB: case LC_LOAD_UPWARD_DYLIB:
        case LC_LAZY_LOAD_DYLIB:
            if (ndeps < 256) {
                const struct dylib_command *d = (const void *)lc;
                if (d->dylib.name.offset < lc->cmdsize) {
                    CompatDep *dep = &deps[ndeps++];
                    memset(dep, 0, sizeof *dep);
                    dep->name = (const char *)lc + d->dylib.name.offset;
                    dep->weak = lc->cmd == LC_LOAD_WEAK_DYLIB;
                }
            }
            break;
        case LC_DYLD_CHAINED_FIXUPS: chained = (const void *)lc; break;
        case LC_DYLD_INFO: case LC_DYLD_INFO_ONLY: dyld = (const void *)lc; break;
        case LC_SYMTAB: symtab = (const void *)lc; break;
        default: break;
        }
        p += lc->cmdsize;
    }
    for (int i = 0; i < ndeps; i++) {
        CompatDep *dep = &deps[i];
        if (dep->name[0] == '@') { dep->bundled = 1; continue; }
        dep->shimmed = compat_is_shimmed_lib(dep->name);
        if (!dep->shimmed) {
            char mapped[PATH_MAX];
            const char *ios_path = tl_ios_map_install_name(dep->name, mapped, sizeof mapped);
            if (ios_path && ios_path[0] == '/') dep->handle = dlopen(ios_path, RTLD_LAZY);
        }
    }
    if (chained) {
        compat_scan_chained(fp, slice_off, chained, g, deps, ndeps);
    } else if (dyld && (dyld->bind_size || dyld->lazy_bind_size)) {
        struct { uint32_t off, size; } streams[2] = {
            { dyld->bind_off, dyld->bind_size }, { dyld->lazy_bind_off, dyld->lazy_bind_size }
        };
        for (int k = 0; k < 2; k++) {
            if (!streams[k].size || streams[k].size > (64u << 20)) continue;
            uint8_t *buf = malloc(streams[k].size);
            if (!buf) continue;
            if (fseeko(fp, (off_t)(slice_off + streams[k].off), SEEK_SET) == 0 &&
                fread(buf, 1, streams[k].size, fp) == streams[k].size)
                compat_scan_bind_stream(buf, buf + streams[k].size, g, deps, ndeps);
            free(buf);
        }
    } else if (symtab) {
        compat_scan_symtab(fp, slice_off, symtab, g, deps, ndeps);
    }
    free(cmds);
    fclose(fp);
}

static void compat_scan_dir(const char *dir, const char *exe_real, CompatGaps *g, int depth, int *files) {
    if (depth > 12 || *files >= 400) return;
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d)) != NULL && *files < 400) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char path[PATH_MAX];
        if (snprintf(path, sizeof path, "%s/%s", dir, e->d_name) >= (int)sizeof path) continue;
        struct stat st;
        if (lstat(path, &st) != 0) continue;
        if (S_ISLNK(st.st_mode)) continue;
        if (S_ISDIR(st.st_mode)) { compat_scan_dir(path, exe_real, g, depth + 1, files); continue; }
        if (!S_ISREG(st.st_mode)) continue;
        char real[PATH_MAX];
        if (exe_real && realpath(path, real) && !strcmp(real, exe_real)) continue;
        uint32_t m = 0;
        FILE *f = fopen(path, "rb");
        if (!f) continue;
        size_t n = fread(&m, 1, sizeof m, f);
        fclose(f);
        if (n < sizeof m) continue;
        if (m != MH_MAGIC_64 && m != FAT_CIGAM && m != FAT_MAGIC) continue;
        (*files)++;
        compat_scan_file(path, g);
    }
    closedir(d);
}

static void compat_scan_bundle(const char *path, const char *exe, CompatGaps *g) {
    char exe_real[PATH_MAX];
    const char *real = realpath(exe, exe_real) ? exe_real : NULL;
    compat_scan_file(exe, g);
    struct stat st;
    if (path && stat(path, &st) == 0 && S_ISDIR(st.st_mode)) {
        int files = 0;
        compat_scan_dir(path, real, g, 0, &files);
    }
}

static int compat_cmp_gapstr(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static void compat_report_gaps(CompatGaps *g, HengeTlCompatReport *out) {
    out->imported_symbols = g->imported;
    out->missing_symbols = 0;
    out->gap_summary[0] = '\0';
    out->gap_list[0] = '\0';
    if (!g->nraw) {
        if (g->imported > 0)
            snprintf(out->gap_summary, sizeof out->gap_summary, "All %d checked imports resolved", g->imported);
        return;
    }
    qsort(g->raw, (size_t)g->nraw, sizeof *g->raw, compat_cmp_gapstr);
    int unique = 0;
    const char *last = NULL;
    for (int i = 0; i < g->nraw; i++) {
        if (last && !strcmp(g->raw[i], last)) { free(g->raw[i]); continue; }
        last = g->raw[i];
        g->raw[unique++] = g->raw[i];
    }
    g->nraw = unique;
    out->missing_symbols = unique;

    typedef struct { char name[48]; int count; } GapGroup;
    GapGroup groups[32];
    int ng = 0;
    for (int i = 0; i < unique; i++) {
        const char *bar = strchr(g->raw[i], '|');
        if (!bar) continue;
        size_t len = (size_t)(bar - g->raw[i]);
        if (len >= sizeof groups[0].name) len = sizeof groups[0].name - 1;
        char name[48];
        memcpy(name, g->raw[i], len);
        name[len] = '\0';
        int gi = 0;
        while (gi < ng && strcmp(groups[gi].name, name)) gi++;
        if (gi == ng && ng < 32) {
            snprintf(groups[ng].name, sizeof groups[ng].name, "%s", name);
            groups[ng].count = 0;
            ng++;
        }
        if (gi < ng) groups[gi].count++;
    }
    for (int i = 0; i < ng; i++)
        for (int j = i + 1; j < ng; j++)
            if (groups[j].count > groups[i].count) { GapGroup t = groups[i]; groups[i] = groups[j]; groups[j] = t; }

    size_t used = 0;
    for (int i = 0; i < ng && i < 6; i++) {
        int n = snprintf(out->gap_summary + used, sizeof out->gap_summary - used, "%s%s %d",
                         used ? ", " : "", groups[i].name, groups[i].count);
        if (n < 0 || (size_t)n >= sizeof out->gap_summary - used) break;
        used += (size_t)n;
    }
    if (ng > 6) {
        int n = snprintf(out->gap_summary + used, sizeof out->gap_summary - used, ", +%d more", ng - 6);
        if (n > 0 && (size_t)n < sizeof out->gap_summary - used) used += (size_t)n;
    }

    size_t lused = 0;
    int shown = 0;
    for (int gi = 0; gi < ng && gi < 12 && shown < 24; gi++) {
        int in_group = 0;
        for (int i = 0; i < unique && shown < 24 && in_group < 6; i++) {
            const char *bar = strchr(g->raw[i], '|');
            if (!bar) continue;
            size_t len = (size_t)(bar - g->raw[i]);
            if (strlen(groups[gi].name) != len || strncmp(g->raw[i], groups[gi].name, len)) continue;
            int n = snprintf(out->gap_list + lused, sizeof out->gap_list - lused, "%s%s (%s)",
                             lused ? ", " : "", bar + 1, groups[gi].name);
            if (n < 0 || (size_t)n >= sizeof out->gap_list - lused) break;
            lused += (size_t)n;
            shown++;
            in_group++;
        }
    }
    if (shown < unique) {
        int n = snprintf(out->gap_list + lused, sizeof out->gap_list - lused, "%s+%d more",
                         lused ? ", " : "", unique - shown);
        (void)n;
    }

    for (int i = 0; i < unique; i++) free(g->raw[i]);
    free(g->raw);
    g->raw = NULL;
    g->nraw = g->craw = 0;
}

int henge_tl_inspect_compat(const char *path, HengeTlCompatReport *out, char *err, size_t errlen) {
    if (!path || !out) return -1;
    memset(out, 0, sizeof *out);

    HengeTlInfo info;
    if (henge_tl_info(path, &info, err, errlen) != 0) return -1;
    const char *exe = info.executable[0] ? info.executable : path;

    FILE *fp = fopen(exe, "rb");
    if (!fp) {
        if (err && errlen) snprintf(err, errlen, "cannot open %s", exe);
        return -1;
    }
    uint8_t head[4096];
    size_t got = fread(head, 1, sizeof head, fp);
    if (got < sizeof(struct mach_header_64)) {
        fclose(fp);
        if (err && errlen) snprintf(err, errlen, "file too small to be Mach-O");
        return -1;
    }

    uint64_t slice_off = 0;
    uint32_t magic = *(const uint32_t *)head;
    if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
        int swap = (magic == FAT_CIGAM);
        const struct fat_header *fh = (const void *)head;
        uint32_t n = swap ? OSSwapInt32(fh->nfat_arch) : fh->nfat_arch;
        if (n > 32) n = 32;
        const struct fat_arch *fa = (const void *)(fh + 1);
        uint64_t arm64e_off = 0, x86_off = 0;
        int found_arm64 = 0, found_x86 = 0;
        for (uint32_t i = 0; i < n && (const uint8_t *)(fa + i + 1) <= head + got; i++) {
            uint32_t cpu = swap ? OSSwapInt32(fa[i].cputype) : fa[i].cputype;
            uint32_t sub = swap ? OSSwapInt32(fa[i].cpusubtype) : fa[i].cpusubtype;
            uint32_t off = swap ? OSSwapInt32(fa[i].offset) : fa[i].offset;
            if (cpu == CPU_TYPE_X86_64) {
                out->has_x86_64 = 1;
                if (!found_x86) { x86_off = off; found_x86 = 1; }
            } else if (cpu == CPU_TYPE_ARM64) {
                if ((sub & ~CPU_SUBTYPE_MASK) > CPU_SUBTYPE_ARM64_V8) {
                    out->has_arm64e = 1;
                    if (!arm64e_off) arm64e_off = off;
                } else {
                    out->has_arm64 = 1;
                    if (!found_arm64) { slice_off = off; found_arm64 = 1; }
                }
            }
        }
        if (!found_arm64 && out->has_arm64e) slice_off = arm64e_off;
        else if (!found_arm64 && !out->has_arm64e && found_x86) slice_off = x86_off;
    } else if (magic == MH_MAGIC_64) {
        const struct mach_header_64 *mh = (const void *)head;
        if (mh->cputype == CPU_TYPE_X86_64) out->has_x86_64 = 1;
        else if (mh->cputype == CPU_TYPE_ARM64) {
            if ((mh->cpusubtype & ~CPU_SUBTYPE_MASK) > CPU_SUBTYPE_ARM64_V8) out->has_arm64e = 1;
            else out->has_arm64 = 1;
        }
    }

    int intel_only = (!out->has_arm64 && !out->has_arm64e);
    if (intel_only && !out->has_x86_64) {
        fclose(fp);
        out->score = 0;
        snprintf(out->summary, sizeof out->summary, "Unsupported CPU architecture.");
        return 0;
    }

    struct mach_header_64 mh;
    if (fseeko(fp, (off_t)slice_off, SEEK_SET) != 0 || fread(&mh, 1, sizeof mh, fp) < sizeof mh || mh.magic != MH_MAGIC_64) {
        fclose(fp);
        return -1;
    }
    uint8_t *cmds = malloc(mh.sizeofcmds);
    if (!cmds) { fclose(fp); return -1; }
    if (fread(cmds, 1, mh.sizeofcmds, fp) < mh.sizeofcmds) {
        free(cmds); fclose(fp); return -1;
    }
    fclose(fp);

    const uint8_t *p = cmds, *end = cmds + mh.sizeofcmds;
    for (uint32_t i = 0; i < mh.ncmds && p + sizeof(struct load_command) <= end; i++) {
        const struct load_command *lc = (const void *)p;
        if (lc->cmdsize < sizeof(struct load_command) || p + lc->cmdsize > end) break;
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB || lc->cmd == LC_LOAD_UPWARD_DYLIB) {
            const struct dylib_command *dc = (const void *)lc;
            if (dc->dylib.name.offset < lc->cmdsize) {
                const char *name = (const char *)lc + dc->dylib.name.offset;
                out->total_dylibs++;
                if (strstr(name, "/AppKit.framework/") || strstr(name, "/Cocoa.framework/")) out->uses_appkit = 1;
                if (strstr(name, "/Metal.framework/")) out->uses_metal = 1;
                if (strstr(name, "/OpenGL.framework/")) out->uses_opengl = 1;
                if (strstr(name, "/CoreAudio.framework/")) out->uses_coreaudio = 1;
                if (strstr(name, "libswift")) out->uses_swift = 1;

                if (name[0] == '@') {
                    out->bundled_dylibs++;
                } else if (compat_is_shimmed_lib(name)) {
                    out->shimmed_dylibs++;
                } else {
                    char mapped[PATH_MAX];
                    const char *ios_path = tl_ios_map_install_name(name, mapped, sizeof mapped);
                    void *h = ios_path ? dlopen(ios_path, RTLD_LAZY | RTLD_NOLOAD) : NULL;
                    if (!h && ios_path) h = dlopen(ios_path, RTLD_LAZY);
                    if (h) {
                        out->ios_native_dylibs++;
                    } else if (lc->cmd != LC_LOAD_WEAK_DYLIB) {
                        out->missing_dylibs++;
                        compat_append_missing(out->missing_list, sizeof out->missing_list, name);
                    }
                }
            }
        }
        p += lc->cmdsize;
    }
    free(cmds);

    /* Preflight API coverage: imports across the app's arm64 Mach-Os with no iOS library or shim behind them. */
    if (!intel_only) {
        CompatGaps gaps;
        memset(&gaps, 0, sizeof gaps);
        compat_scan_bundle(path, exe, &gaps);
        compat_report_gaps(&gaps, out);
    }

    if (intel_only) {
        out->score = 1;
        snprintf(out->summary, sizeof out->summary, "Experimental Intel x86_64 (%d iOS libs, %d shimmed, %d bundled)",
                 out->ios_native_dylibs, out->shimmed_dylibs, out->bundled_dylibs);
    } else if (out->missing_dylibs == 0 && !out->uses_appkit) {
        out->score = 3;
        snprintf(out->summary, sizeof out->summary, "Native ARM64 Ready (%d iOS libs, %d bundled%s)",
                 out->ios_native_dylibs, out->bundled_dylibs, out->has_arm64e && !out->has_arm64 ? ", arm64e PAC-stripped" : "");
    } else if (out->missing_dylibs == 0) {
        out->score = 2;
        snprintf(out->summary, sizeof out->summary, "Shimmed AppKit Ready (%d iOS libs, %d shimmed%s)",
                 out->ios_native_dylibs, out->shimmed_dylibs, out->has_arm64e && !out->has_arm64 ? ", arm64e PAC-stripped" : "");
    } else {
        out->score = 1;
        snprintf(out->summary, sizeof out->summary, "Experimental (%d missing macOS libs: %s)",
                 out->missing_dylibs, out->missing_list[0] ? out->missing_list : "unknown");
    }
    return 0;
}


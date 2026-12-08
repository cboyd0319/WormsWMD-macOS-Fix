#import <Cocoa/Cocoa.h>
#import <CoreFoundation/CoreFoundation.h>
#import <GameController/GameController.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hid/IOHIDUsageTables.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Standard Apple dyld interpose macro.
#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { \
        const void *replacement; \
        const void *replacee; \
    } _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(unsigned long)&_replacement, \
        (const void *)(unsigned long)&_replacee \
    };

static const int MAX_DEVS = 8;
static const int NUM_ELEMS = 17;

struct VirtualHIDElement {
    uint32_t usagePage;
    uint32_t usage;
    IOHIDElementType type;
    CFIndex logicalMin;
    CFIndex logicalMax;
    int devIndex;
    int elemIndex;
};

struct VirtualHIDValue {
    CFIndex intValue;
};

struct RawFallbackMap {
    bool valid;
    bool hasGaps;
    IOHIDElementRef elems[NUM_ELEMS];
    CFIndex mins[NUM_ELEMS];
    CFIndex maxs[NUM_ELEMS];
};

struct VirtualHIDDevice {
    bool active;
    bool reported;
    CFTypeRef controllerRef;
    IOHIDDeviceRef realDevice;
    CFStringRef productName;
    RawFallbackMap rawMap;
    VirtualHIDElement elements[NUM_ELEMS];
    VirtualHIDValue values[NUM_ELEMS];
};

// Keep devices, elements, and values in contiguous arrays so CFGetTypeID can
// classify virtual pointers via unsigned range checks without dereferencing.
struct VirtualTypeRanges {
    VirtualHIDDevice devices[MAX_DEVS];
    VirtualHIDElement elements[MAX_DEVS][NUM_ELEMS];
    VirtualHIDValue values[MAX_DEVS][NUM_ELEMS];
};

static VirtualTypeRanges g_pool;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static IOHIDManagerRef g_hid_mgr = NULL;
static IOHIDDeviceCallback g_add_cb = NULL;
static void *g_add_ctx = NULL;
static IOHIDDeviceCallback g_rem_cb = NULL;
static void *g_rem_ctx = NULL;
static CFRunLoopRef g_runloop = NULL;
static bool g_gc_initialized = false;
static bool g_in_copy_devices = false;

static uintptr_t g_main_text_start = 0;
static uintptr_t g_main_text_end = 0;
static void **g_input_service_instance_ptr = NULL;
static void (*g_force_send_status_fn)(void *) = NULL;
static const char *g_log_path = NULL;

static void gpad_log(const char *fmt, ...) {
    if (!g_log_path) return;
    FILE *f = fopen(g_log_path, "a");
    if (!f) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

// Resolve unstripped C++ symbols from the main executable's Mach-O symbol table
// at runtime so we do not rely on hardcoded build offsets.
static void *lookup_main_symbol(const struct mach_header_64 *mh, intptr_t slide, const char *symName) {
    if (!mh || !symName) return NULL;

    const struct load_command *lc = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
    const struct symtab_command *symtab = NULL;
    uintptr_t linkedit_vmaddr = 0;
    uint64_t linkedit_fileoff = 0;

    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, SEG_LINKEDIT) == 0) {
                linkedit_vmaddr = (uintptr_t)seg->vmaddr;
                linkedit_fileoff = seg->fileoff;
            }
        } else if (lc->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)lc;
        }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }

    if (!symtab || linkedit_vmaddr == 0) return NULL;

    uintptr_t linkedit_base = linkedit_vmaddr + (uintptr_t)slide - (uintptr_t)linkedit_fileoff;
    const struct nlist_64 *syms = (const struct nlist_64 *)(linkedit_base + symtab->symoff);
    const char *strs = (const char *)(linkedit_base + symtab->stroff);

    for (uint32_t i = 0; i < symtab->nsyms; i++) {
        uint32_t strx = syms[i].n_un.n_strx;
        if (strx == 0 || strx >= symtab->strsize) continue;
        if ((syms[i].n_type & N_TYPE) == N_SECT && strcmp(strs + strx, symName) == 0) {
            return (void *)((uintptr_t)syms[i].n_value + (uintptr_t)slide);
        }
    }
    return NULL;
}

__attribute__((constructor))
static void init_bridge(void) {
    const char *envLog = getenv("WORMS_GAMEPAD_LOG");
    if (envLog && envLog[0] != '\0' && strcmp(envLog, "0") != 0) {
        g_log_path = (strcmp(envLog, "1") == 0) ? "/tmp/worms_gamepad.log" : envLog;
        FILE *f = fopen(g_log_path, "w");
        if (f) {
            fprintf(f, "[worms_gamepad] dylib loaded\n");
            fclose(f);
        }
    }

    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!mh) return;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    unsigned long size = 0;
    const uint8_t *seg = getsegmentdata(mh, SEG_TEXT, &size);
    if (seg && size > 0) {
        g_main_text_start = (uintptr_t)seg;
        g_main_text_end = (uintptr_t)seg + (uintptr_t)size;
    }

    g_input_service_instance_ptr = (void **)lookup_main_symbol(mh, slide, "__ZN12InputService14c_pTheInstanceE");
    g_force_send_status_fn =
        (void (*)(void *))lookup_main_symbol(mh, slide, "__ZN12InputService29ForceSendDeviceStatusMessagesEv");

    gpad_log("[worms_gamepad] main __TEXT=[%p..%p) slide=0x%lx inst=%p fn=%p",
             (void *)g_main_text_start, (void *)g_main_text_end, (unsigned long)slide,
             (void *)g_input_service_instance_ptr, (void *)g_force_send_status_fn);
}

static bool is_caller_system_gc(void *retaddr) {
    Dl_info info;
    if (dladdr(retaddr, &info) && info.dli_fname) {
        if (strstr(info.dli_fname, "GameController.framework") != NULL ||
            strstr(info.dli_fname, "/System/Library/") != NULL ||
            strstr(info.dli_fname, "/usr/lib/") != NULL) {
            return true;
        }
    }
    return false;
}

static bool is_caller_worms_or_overlay(void *retaddr) {
    uintptr_t ra = (uintptr_t)retaddr;
    if (ra >= g_main_text_start && ra < g_main_text_end) {
        return true;
    }
    return !is_caller_system_gc(retaddr);
}

// Target element layout matching Worms W.M.D's ProcessHIDInput_SonyMapping,
// which supports all 6 analog axes (L/R sticks + L/R triggers), Hat D-pad,
// and all 12 standard gamepad buttons (including LStick and RStick).
static const uint32_t kElemUsagePages[NUM_ELEMS] = {
    kHIDPage_GenericDesktop, kHIDPage_GenericDesktop, kHIDPage_GenericDesktop,
    kHIDPage_GenericDesktop, kHIDPage_GenericDesktop, kHIDPage_GenericDesktop,
    kHIDPage_GenericDesktop,
    kHIDPage_Button, kHIDPage_Button, kHIDPage_Button, kHIDPage_Button,
    kHIDPage_Button, kHIDPage_Button,
    kHIDPage_Button, kHIDPage_Button, kHIDPage_Button, kHIDPage_Button,
};

static const uint32_t kElemUsages[NUM_ELEMS] = {
    kHIDUsage_GD_X,         // 0: LeftX
    kHIDUsage_GD_Y,         // 1: LeftY
    kHIDUsage_GD_Z,         // 2: RightX
    kHIDUsage_GD_Rz,        // 3: RightY
    kHIDUsage_GD_Rx,        // 4: Ltrigger
    kHIDUsage_GD_Ry,        // 5: Rtrigger
    kHIDUsage_GD_Hatswitch, // 6: D-pad
    1,  // 7:  Button 1  -> X
    2,  // 8:  Button 2  -> A
    3,  // 9:  Button 3  -> B
    4,  // 10: Button 4  -> Y
    5,  // 11: Button 5  -> LB
    6,  // 12: Button 6  -> RB
    9,  // 13: Button 9  -> Back / View
    10, // 14: Button 10 -> Start / Menu
    11, // 15: Button 11 -> LStick
    12, // 16: Button 12 -> RStick
};

static inline bool is_virtual_device(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= (uintptr_t)&g_pool.devices[0] && a < (uintptr_t)&g_pool.devices[MAX_DEVS];
}

static inline bool is_virtual_element(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= (uintptr_t)&g_pool.elements[0][0] && a < (uintptr_t)&g_pool.elements[MAX_DEVS][0];
}

static inline bool is_virtual_value(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= (uintptr_t)&g_pool.values[0][0] && a < (uintptr_t)&g_pool.values[MAX_DEVS][0];
}

static void init_slot_descriptors(int idx) {
    for (int e = 0; e < NUM_ELEMS; e++) {
        VirtualHIDElement *el = &g_pool.elements[idx][e];
        el->usagePage = kElemUsagePages[e];
        el->usage = kElemUsages[e];
        el->devIndex = idx;
        el->elemIndex = e;
        if (e <= 3) {
            el->type = kIOHIDElementTypeInput_Axis;
            el->logicalMin = 0;
            el->logicalMax = 65535;
        } else if (e <= 5) {
            el->type = kIOHIDElementTypeInput_Axis;
            el->logicalMin = 0;
            el->logicalMax = 255;
        } else if (e == 6) {
            el->type = kIOHIDElementTypeInput_Misc;
            el->logicalMin = 0;
            el->logicalMax = 7;
        } else {
            el->type = kIOHIDElementTypeInput_Button;
            el->logicalMin = 0;
            el->logicalMax = 1;
        }
        g_pool.values[idx][e].intValue = (e == 6) ? 8 : (e <= 3 ? 32768 : 0);
    }
}

static void release_raw_map(RawFallbackMap *m) {
    for (int i = 0; i < NUM_ELEMS; i++) {
        if (m->elems[i]) {
            CFRelease(m->elems[i]);
            m->elems[i] = NULL;
        }
        m->mins[i] = 0;
        m->maxs[i] = 0;
    }
    m->valid = false;
    m->hasGaps = false;
}

static void build_raw_map_for_hid(IOHIDDeviceRef dev, RawFallbackMap *m) {
    release_raw_map(m);
    if (!dev) return;

    CFArrayRef elems = IOHIDDeviceCopyMatchingElements(dev, NULL, kIOHIDOptionsTypeNone);
    if (!elems) return;

    CFIndex n = CFArrayGetCount(elems);
    uint32_t maxBtn = 0;
    bool hasBtn3 = false;
    bool hasBtn6 = false;

    for (CFIndex i = 0; i < n; i++) {
        IOHIDElementRef el = (IOHIDElementRef)CFArrayGetValueAtIndex(elems, i);
        if (!el || CFGetTypeID(el) != IOHIDElementGetTypeID()) continue;
        uint32_t up = IOHIDElementGetUsagePage(el);
        uint32_t u = IOHIDElementGetUsage(el);
        IOHIDElementType t = IOHIDElementGetType(el);
        if (up == kHIDPage_Button && t == kIOHIDElementTypeInput_Button) {
            if (u > maxBtn) maxBtn = u;
            if (u == 3) hasBtn3 = true;
            if (u == 6) hasBtn6 = true;
        }
    }

    // Some Apple Xbox HID descriptors leave gaps at buttons 3, 6, 9, 10, 13.
    bool gaps = (maxBtn >= 14 && (!hasBtn3 || !hasBtn6));
    m->hasGaps = gaps;

    for (CFIndex i = 0; i < n; i++) {
        IOHIDElementRef el = (IOHIDElementRef)CFArrayGetValueAtIndex(elems, i);
        if (!el || CFGetTypeID(el) != IOHIDElementGetTypeID()) continue;
        uint32_t up = IOHIDElementGetUsagePage(el);
        uint32_t u = IOHIDElementGetUsage(el);
        IOHIDElementType t = IOHIDElementGetType(el);
        int slot = -1;

        if (up == kHIDPage_GenericDesktop &&
            (t == kIOHIDElementTypeInput_Axis || t == kIOHIDElementTypeInput_Misc)) {
            switch (u) {
                case kHIDUsage_GD_X: slot = 0; break;
                case kHIDUsage_GD_Y: slot = 1; break;
                case kHIDUsage_GD_Z: slot = 2; break;
                case kHIDUsage_GD_Rz: slot = 3; break;
                case kHIDUsage_GD_Rx: slot = 4; break;
                case kHIDUsage_GD_Ry: slot = 5; break;
                case kHIDUsage_GD_Hatswitch: slot = 6; break;
                default: break;
            }
        } else if (up == kHIDPage_Simulation &&
                   (t == kIOHIDElementTypeInput_Axis || t == kIOHIDElementTypeInput_Misc)) {
            if (u == kHIDUsage_Sim_Brake) slot = 4;
            else if (u == kHIDUsage_Sim_Accelerator) slot = 5;
        } else if (up == kHIDPage_Consumer && t == kIOHIDElementTypeInput_Button) {
            if (u == kHIDUsage_Csmr_ACBack) slot = 13;
        } else if (up == kHIDPage_Button && t == kIOHIDElementTypeInput_Button) {
            if (gaps) {
                switch (u) {
                    case 1: slot = 8; break;
                    case 2: slot = 9; break;
                    case 4: slot = 7; break;
                    case 5: slot = 10; break;
                    case 7: slot = 11; break;
                    case 8: slot = 12; break;
                    case 11: slot = 13; break;
                    case 12: slot = 14; break;
                    case 14: slot = 15; break;
                    case 15: slot = 16; break;
                    default: break;
                }
            } else {
                switch (u) {
                    case 1: slot = 8; break;
                    case 2: slot = 9; break;
                    case 3: slot = 7; break;
                    case 4: slot = 10; break;
                    case 5: slot = 11; break;
                    case 6: slot = 12; break;
                    case 7: slot = 13; break;
                    case 8: slot = 14; break;
                    case 9: slot = 15; break;
                    case 10: slot = 16; break;
                    default: break;
                }
            }
        }

        if (slot >= 0 && slot < NUM_ELEMS && m->elems[slot] == NULL) {
            m->elems[slot] = (IOHIDElementRef)CFRetain(el);
            m->mins[slot] = IOHIDElementGetLogicalMin(el);
            m->maxs[slot] = IOHIDElementGetLogicalMax(el);
        }
    }
    CFRelease(elems);
    m->valid = true;
}

static void trigger_worms_status_refresh(void) {
    if (!g_input_service_instance_ptr || !g_force_send_status_fn) return;
    void *inst = *g_input_service_instance_ptr;
    if (inst) {
        gpad_log("[worms_gamepad] refreshing InputService status (%p)", inst);
        g_force_send_status_fn(inst);
    }
}

static void notify_game_device_change(bool added, int idx) {
    IOHIDDeviceCallback cb = added ? g_add_cb : g_rem_cb;
    void *ctx = added ? g_add_ctx : g_rem_ctx;
    IOHIDManagerRef mgr = g_hid_mgr;
    CFRunLoopRef rl = g_runloop ? g_runloop : CFRunLoopGetMain();
    if (!cb || !mgr) return;

    IOHIDDeviceRef dev = (IOHIDDeviceRef)&g_pool.devices[idx];
    void (^work)(void) = ^{
        gpad_log("[worms_gamepad] notifying game device %s slot=%d", added ? "ADDED" : "REMOVED", idx);
        cb(ctx, kIOReturnSuccess, mgr, dev);
        if (added) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                trigger_worms_status_refresh();
            });
        }
    };
    if (CFRunLoopGetCurrent() == rl) {
        work();
    } else {
        CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, work);
        CFRunLoopWakeUp(rl);
    }
}

static bool is_virtual_ghost_pad(IOHIDDeviceRef dev) {
    if (!dev) return false;
    CFTypeRef prod = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDProductKey));
    if (prod && CFGetTypeID(prod) == CFStringGetTypeID()) {
        if (CFStringCompare((CFStringRef)prod, CFSTR("GamePad-1"), 0) == kCFCompareEqualTo) {
            return true;
        }
    }
    return false;
}

static void log_real_hid_info(const char *prefix, IOHIDDeviceRef dev) {
    if (!g_log_path) return;
    int32_t vid = 0, pid = 0;
    char prodBuf[128] = "(null)", mfgBuf[128] = "(null)";
    CFTypeRef v = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDVendorIDKey));
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberSInt32Type, &vid);
    CFTypeRef p = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDProductIDKey));
    if (p && CFGetTypeID(p) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)p, kCFNumberSInt32Type, &pid);
    CFTypeRef pr = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDProductKey));
    if (pr && CFGetTypeID(pr) == CFStringGetTypeID()) CFStringGetCString((CFStringRef)pr, prodBuf, sizeof(prodBuf), kCFStringEncodingUTF8);
    CFTypeRef mf = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDManufacturerKey));
    if (mf && CFGetTypeID(mf) == CFStringGetTypeID()) CFStringGetCString((CFStringRef)mf, mfgBuf, sizeof(mfgBuf), kCFStringEncodingUTF8);
    gpad_log("%s dev=%p VID=0x%04x PID=0x%04x Mfg='%s' Prod='%s'", prefix, (void *)dev, vid, pid, mfgBuf, prodBuf);
}

static bool is_gamepad_hid(IOHIDDeviceRef dev) {
    if (!dev || is_virtual_device(dev)) return false;
    if (@available(macOS 11.0, *)) {
        if ([GCController supportsHIDDevice:dev]) {
            return true;
        }
    }
    CFTypeRef vidRef = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDVendorIDKey));
    if (vidRef && CFGetTypeID(vidRef) == CFNumberGetTypeID()) {
        int32_t vid = 0;
        CFNumberGetValue((CFNumberRef)vidRef, kCFNumberSInt32Type, &vid);
        if (vid == 0x045e || vid == 0x054c) {
            return true;
        }
    }
    return false;
}

static void sync_gc_controllers(bool allow_callbacks) {
    NSArray<GCController *> *controllers = [GCController controllers];
    int added_slots[MAX_DEVS];
    int added_count = 0;
    int removed_slots[MAX_DEVS];
    int removed_count = 0;

    pthread_mutex_lock(&g_lock);

    for (int i = 0; i < MAX_DEVS; i++) {
        if (!g_pool.devices[i].active) continue;
        if (g_pool.devices[i].controllerRef == NULL) continue;
        GCController *cur = (__bridge GCController *)g_pool.devices[i].controllerRef;
        bool still_present = false;
        for (GCController *c in controllers) {
            if (c == cur && c.extendedGamepad != nil) {
                still_present = true;
                break;
            }
        }
        if (!still_present) {
            CFRelease(g_pool.devices[i].controllerRef);
            g_pool.devices[i].controllerRef = NULL;
            if (g_pool.devices[i].realDevice == NULL) {
                g_pool.devices[i].active = false;
                if (g_pool.devices[i].productName) {
                    CFRelease(g_pool.devices[i].productName);
                    g_pool.devices[i].productName = NULL;
                }
                if (g_pool.devices[i].reported) {
                    g_pool.devices[i].reported = false;
                    removed_slots[removed_count++] = i;
                }
            }
        }
    }

    bool hasRealGC = false;
    for (GCController *c in controllers) {
        if (c.extendedGamepad != nil && ![c.vendorName isEqualToString:@"GamePad-1"]) {
            hasRealGC = true;
            break;
        }
    }

    for (GCController *c in controllers) {
        if (c.extendedGamepad == nil) continue;
        if (hasRealGC && [c.vendorName isEqualToString:@"GamePad-1"]) {
            gpad_log("[worms_gamepad] skipping ghost GCController (%s)", c.vendorName.UTF8String);
            continue;
        }
        bool already = false;
        for (int i = 0; i < MAX_DEVS; i++) {
            if (g_pool.devices[i].active &&
                g_pool.devices[i].controllerRef != NULL &&
                (__bridge GCController *)g_pool.devices[i].controllerRef == c) {
                already = true;
                break;
            }
        }
        if (already) continue;

        int target = -1;
        for (int i = 0; i < MAX_DEVS; i++) {
            if (g_pool.devices[i].active && g_pool.devices[i].controllerRef == NULL && g_pool.devices[i].productName) {
                NSString *pname = (__bridge NSString *)g_pool.devices[i].productName;
                if (c.vendorName && [pname isEqualToString:c.vendorName]) {
                    target = i;
                    break;
                }
            }
        }
        if (target < 0) {
            for (int i = 0; i < MAX_DEVS; i++) {
                if (g_pool.devices[i].active && g_pool.devices[i].controllerRef == NULL) {
                    target = i;
                    break;
                }
            }
        }
        if (target >= 0) {
            g_pool.devices[target].controllerRef = CFBridgingRetain(c);
            gpad_log("[worms_gamepad] upgraded slot %d to GCController (%s)",
                     target, c.vendorName.UTF8String ?: "unknown");
            continue;
        }

        for (int i = 0; i < MAX_DEVS; i++) {
            if (!g_pool.devices[i].active && !g_pool.devices[i].reported) {
                g_pool.devices[i].active = true;
                g_pool.devices[i].controllerRef = CFBridgingRetain(c);
                NSString *name = c.vendorName ?: @"Xbox Wireless Controller";
                g_pool.devices[i].productName = (CFStringRef)CFRetain((__bridge CFStringRef)name);
                init_slot_descriptors(i);
                gpad_log("[worms_gamepad] added GCController slot %d (%s)", i, name.UTF8String);
                if (allow_callbacks && g_add_cb != NULL) {
                    g_pool.devices[i].reported = true;
                    added_slots[added_count++] = i;
                }
                break;
            }
        }
    }

    pthread_mutex_unlock(&g_lock);

    if (allow_callbacks) {
        for (int i = 0; i < removed_count; i++) {
            notify_game_device_change(false, removed_slots[i]);
        }
        for (int i = 0; i < added_count; i++) {
            notify_game_device_change(true, added_slots[i]);
        }
    }
}

static void register_real_hid_fallback(IOHIDDeviceRef realDev, bool allow_callbacks) {
    if (!realDev) return;
    int added_slot = -1;

    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_DEVS; i++) {
        if (g_pool.devices[i].active && g_pool.devices[i].realDevice == realDev) {
            pthread_mutex_unlock(&g_lock);
            return;
        }
    }
    for (int i = 0; i < MAX_DEVS; i++) {
        if (g_pool.devices[i].active && g_pool.devices[i].realDevice == NULL) {
            g_pool.devices[i].realDevice = (IOHIDDeviceRef)CFRetain(realDev);
            build_raw_map_for_hid(realDev, &g_pool.devices[i].rawMap);
            pthread_mutex_unlock(&g_lock);
            return;
        }
    }
    for (int i = 0; i < MAX_DEVS; i++) {
        if (!g_pool.devices[i].active && !g_pool.devices[i].reported) {
            g_pool.devices[i].active = true;
            g_pool.devices[i].realDevice = (IOHIDDeviceRef)CFRetain(realDev);
            CFTypeRef prod = IOHIDDeviceGetProperty(realDev, CFSTR(kIOHIDProductKey));
            if (prod && CFGetTypeID(prod) == CFStringGetTypeID()) {
                g_pool.devices[i].productName = (CFStringRef)CFRetain(prod);
            } else {
                g_pool.devices[i].productName = (CFStringRef)CFRetain(CFSTR("Xbox Controller"));
            }
            init_slot_descriptors(i);
            build_raw_map_for_hid(realDev, &g_pool.devices[i].rawMap);
            gpad_log("[worms_gamepad] registered raw HID fallback slot %d", i);
            if (allow_callbacks && g_add_cb != NULL) {
                g_pool.devices[i].reported = true;
                added_slot = i;
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_lock);

    if (added_slot >= 0) {
        notify_game_device_change(true, added_slot);
    }
}

static void unregister_real_hid_fallback(IOHIDDeviceRef realDev) {
    if (!realDev) return;
    int removed_slot = -1;

    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_DEVS; i++) {
        if (g_pool.devices[i].realDevice == realDev) {
            release_raw_map(&g_pool.devices[i].rawMap);
            CFRelease(g_pool.devices[i].realDevice);
            g_pool.devices[i].realDevice = NULL;
            if (g_pool.devices[i].controllerRef == NULL) {
                g_pool.devices[i].active = false;
                if (g_pool.devices[i].productName) {
                    CFRelease(g_pool.devices[i].productName);
                    g_pool.devices[i].productName = NULL;
                }
                if (g_pool.devices[i].reported) {
                    g_pool.devices[i].reported = false;
                    removed_slot = i;
                }
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_lock);

    if (removed_slot >= 0) {
        notify_game_device_change(false, removed_slot);
    }
}

static void ensure_gc_initialized(void) {
    if (g_gc_initialized) return;
    g_gc_initialized = true;

    if (@available(macOS 11.3, *)) {
        GCController.shouldMonitorBackgroundEvents = YES;
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:GCControllerDidConnectNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sync_gc_controllers(true);
                }];
    [nc addObserverForName:GCControllerDidDisconnectNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    sync_gc_controllers(true);
                }];

    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        sync_gc_controllers(true);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        sync_gc_controllers(true);
    });
}

static void wrapped_hid_added(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)context;
    if (is_gamepad_hid(device)) {
        bool notify = !g_in_copy_devices;
        sync_gc_controllers(notify);
        register_real_hid_fallback(device, notify);
        return;
    }
    if (g_add_cb) {
        g_add_cb(g_add_ctx, result, sender, device);
    }
}

static void wrapped_hid_removed(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)context;
    if (is_gamepad_hid(device)) {
        unregister_real_hid_fallback(device);
        sync_gc_controllers(true);
        return;
    }
    if (g_rem_cb) {
        g_rem_cb(g_rem_ctx, result, sender, device);
    }
}

static inline CFIndex scale_axis(float v) {
    if (v < -1.0f) v = -1.0f;
    if (v > 1.0f) v = 1.0f;
    return (CFIndex)lroundf((v * 0.5f + 0.5f) * 65535.0f);
}

static inline CFIndex scale_trigger(float v) {
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;
    return (CFIndex)lroundf(v * 255.0f);
}

static CFIndex dpad_hat_value(GCControllerDirectionPad *dpad) {
    bool up = dpad.up.isPressed;
    bool right = dpad.right.isPressed;
    bool down = dpad.down.isPressed;
    bool left = dpad.left.isPressed;
    if (up && right) return 1;
    if (right && down) return 3;
    if (down && left) return 5;
    if (left && up) return 7;
    if (up) return 0;
    if (right) return 2;
    if (down) return 4;
    if (left) return 6;
    return 8;
}

static CFIndex read_raw_fallback_value(VirtualHIDDevice *vdev, int elemIdx) {
    CFIndex defVal = (elemIdx == 6) ? 8 : (elemIdx <= 3 ? 32768 : 0);
    if (!vdev->realDevice || !vdev->rawMap.valid) return defVal;
    IOHIDElementRef el = vdev->rawMap.elems[elemIdx];
    if (!el) return defVal;

    IOHIDValueRef valRef = NULL;
    if (IOHIDDeviceGetValue(vdev->realDevice, el, &valRef) != kIOReturnSuccess || !valRef) {
        return defVal;
    }
    if (CFGetTypeID(valRef) != IOHIDValueGetTypeID()) {
        return defVal;
    }
    CFIndex raw = IOHIDValueGetIntegerValue(valRef);
    CFIndex minV = vdev->rawMap.mins[elemIdx];
    CFIndex maxV = vdev->rawMap.maxs[elemIdx];

    if (elemIdx <= 3) {
        if (maxV <= minV) return 32768;
        double norm = (double)(raw - minV) / (double)(maxV - minV);
        if (norm < 0.0) norm = 0.0;
        if (norm > 1.0) norm = 1.0;
        return (CFIndex)llround(norm * 65535.0);
    } else if (elemIdx <= 5) {
        if (maxV <= minV) return 0;
        double norm = (double)(raw - minV) / (double)(maxV - minV);
        if (norm < 0.0) norm = 0.0;
        if (norm > 1.0) norm = 1.0;
        return (CFIndex)llround(norm * 255.0);
    } else if (elemIdx == 6) {
        if (minV == 1 && maxV == 8) {
            return (raw >= 1 && raw <= 8) ? (raw - 1) : 8;
        }
        return (raw >= 0 && raw <= 7) ? raw : 8;
    } else {
        return raw ? 1 : 0;
    }
}

static void update_virtual_element_value(int devIdx, int elemIdx) {
    pthread_mutex_lock(&g_lock);
    VirtualHIDDevice *vdev = &g_pool.devices[devIdx];
    GCController *c = vdev->controllerRef ? (__bridge GCController *)vdev->controllerRef : nil;
    GCExtendedGamepad *gp = (vdev->active && c) ? c.extendedGamepad : nil;
    CFIndex val = (elemIdx == 6) ? 8 : (elemIdx <= 3 ? 32768 : 0);

    if (gp) {
        val = 0;
        switch (elemIdx) {
            case 0: val = scale_axis(gp.leftThumbstick.xAxis.value); break;
            case 1: val = scale_axis(-gp.leftThumbstick.yAxis.value); break;
            case 2: val = scale_axis(gp.rightThumbstick.xAxis.value); break;
            case 3: val = scale_axis(-gp.rightThumbstick.yAxis.value); break;
            case 4: val = scale_trigger(gp.leftTrigger.value); break;
            case 5: val = scale_trigger(gp.rightTrigger.value); break;
            case 6: val = dpad_hat_value(gp.dpad); break;
            case 7: val = gp.buttonX.isPressed ? 1 : 0; break;
            case 8: val = gp.buttonA.isPressed ? 1 : 0; break;
            case 9: val = gp.buttonB.isPressed ? 1 : 0; break;
            case 10: val = gp.buttonY.isPressed ? 1 : 0; break;
            case 11: val = gp.leftShoulder.isPressed ? 1 : 0; break;
            case 12: val = gp.rightShoulder.isPressed ? 1 : 0; break;
            case 13:
                if (@available(macOS 10.15, *)) {
                    if (gp.buttonOptions) val = gp.buttonOptions.isPressed ? 1 : 0;
                }
                break;
            case 14:
                if (@available(macOS 10.15, *)) {
                    if (gp.buttonMenu) val = gp.buttonMenu.isPressed ? 1 : 0;
                }
                break;
            case 15:
                if (@available(macOS 10.14.1, *)) {
                    if (gp.leftThumbstickButton) val = gp.leftThumbstickButton.isPressed ? 1 : 0;
                }
                break;
            case 16:
                if (@available(macOS 10.14.1, *)) {
                    if (gp.rightThumbstickButton) val = gp.rightThumbstickButton.isPressed ? 1 : 0;
                }
                break;
            default: break;
        }
    } else if (vdev->active && vdev->realDevice) {
        val = read_raw_fallback_value(vdev, elemIdx);
    }

    g_pool.values[devIdx][elemIdx].intValue = val;
    pthread_mutex_unlock(&g_lock);
}

// --- Interposed functions ---

static CFTypeID hook_CFGetTypeID(CFTypeRef cf) {
    if (is_virtual_device(cf)) return IOHIDDeviceGetTypeID();
    if (is_virtual_element(cf)) return IOHIDElementGetTypeID();
    if (is_virtual_value(cf)) return IOHIDValueGetTypeID();
    return CFGetTypeID(cf);
}

static IOHIDManagerRef hook_IOHIDManagerCreate(CFAllocatorRef allocator, IOOptionBits options) {
    IOHIDManagerRef mgr = IOHIDManagerCreate(allocator, options);
    void *ra = __builtin_return_address(0);
    if (is_caller_worms_or_overlay(ra)) {
        g_hid_mgr = mgr;
        gpad_log("[worms_gamepad] IOHIDManagerCreate -> %p (ra=%p)", (void *)mgr, ra);
        ensure_gc_initialized();
    }
    return mgr;
}

static void hook_IOHIDManagerRegisterDeviceMatchingCallback(IOHIDManagerRef manager,
                                                           IOHIDDeviceCallback callback,
                                                           void *context) {
    if (manager && manager == g_hid_mgr && is_caller_worms_or_overlay(__builtin_return_address(0))) {
        g_add_cb = callback;
        g_add_ctx = context;
        IOHIDManagerRegisterDeviceMatchingCallback(manager, wrapped_hid_added, NULL);
        return;
    }
    IOHIDManagerRegisterDeviceMatchingCallback(manager, callback, context);
}

static void hook_IOHIDManagerRegisterDeviceRemovalCallback(IOHIDManagerRef manager,
                                                           IOHIDDeviceCallback callback,
                                                           void *context) {
    if (manager && manager == g_hid_mgr && is_caller_worms_or_overlay(__builtin_return_address(0))) {
        g_rem_cb = callback;
        g_rem_ctx = context;
        IOHIDManagerRegisterDeviceRemovalCallback(manager, wrapped_hid_removed, NULL);
        return;
    }
    IOHIDManagerRegisterDeviceRemovalCallback(manager, callback, context);
}

static void hook_IOHIDManagerScheduleWithRunLoop(IOHIDManagerRef manager,
                                                 CFRunLoopRef runLoop,
                                                 CFStringRef runLoopMode) {
    if (manager && manager == g_hid_mgr && is_caller_worms_or_overlay(__builtin_return_address(0))) {
        g_runloop = runLoop;
    }
    IOHIDManagerScheduleWithRunLoop(manager, runLoop, runLoopMode);
}

static CFSetRef hook_IOHIDManagerCopyDevices(IOHIDManagerRef manager) {
    if (!manager || manager != g_hid_mgr) {
        return IOHIDManagerCopyDevices(manager);
    }
    ensure_gc_initialized();

    CFSetRef realSet = IOHIDManagerCopyDevices(manager);
    CFIndex realCount = realSet ? CFSetGetCount(realSet) : 0;
    const void *realDevs[64];
    bool hasRealGamepad = false;
    bool hasNonGhostGamepad = false;
    if (realSet && realCount > 0 && realCount <= 64) {
        CFSetGetValues(realSet, realDevs);
        for (CFIndex i = 0; i < realCount; i++) {
            IOHIDDeviceRef d = (IOHIDDeviceRef)realDevs[i];
            log_real_hid_info("[worms_gamepad] real HID", d);
            if (is_gamepad_hid(d)) {
                hasRealGamepad = true;
                if (!is_virtual_ghost_pad(d)) {
                    hasNonGhostGamepad = true;
                }
            }
        }
    }

    if (hasRealGamepad && [GCController controllers].count == 0) {
        g_in_copy_devices = true;
        for (int attempt = 0; attempt < 15 && [GCController controllers].count == 0; attempt++) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
        }
        g_in_copy_devices = false;
    }

    sync_gc_controllers(false);

    if (realSet && realCount > 0 && realCount <= 64) {
        for (CFIndex i = 0; i < realCount; i++) {
            IOHIDDeviceRef d = (IOHIDDeviceRef)realDevs[i];
            if (is_gamepad_hid(d) && !(hasNonGhostGamepad && is_virtual_ghost_pad(d))) {
                register_real_hid_fallback(d, false);
            }
        }
    }

    const void *devs[64];
    CFIndex outCount = 0;

    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_DEVS && outCount < 64; i++) {
        if (g_pool.devices[i].active) {
            g_pool.devices[i].reported = true;
            devs[outCount++] = &g_pool.devices[i];
        }
    }
    pthread_mutex_unlock(&g_lock);

    if (realSet && realCount > 0 && realCount <= 64) {
        for (CFIndex i = 0; i < realCount && outCount < 64; i++) {
            IOHIDDeviceRef d = (IOHIDDeviceRef)realDevs[i];
            if (!is_gamepad_hid(d)) {
                devs[outCount++] = d;
            }
        }
    }
    if (realSet) {
        CFRelease(realSet);
    }

    gpad_log("[worms_gamepad] IOHIDManagerCopyDevices -> returning %ld device(s)", (long)outCount);
    return CFSetCreate(kCFAllocatorDefault, devs, outCount, NULL);
}

static CFTypeRef hook_IOHIDDeviceGetProperty(IOHIDDeviceRef device, CFStringRef key) {
    if (!is_virtual_device(device)) {
        return IOHIDDeviceGetProperty(device, key);
    }
    VirtualHIDDevice *vdev = (VirtualHIDDevice *)device;
    if (CFEqual(key, CFSTR(kIOHIDManufacturerKey))) {
        return CFRetain(CFSTR("Sony"));
    }
    if (CFEqual(key, CFSTR(kIOHIDTransportKey))) {
        return CFRetain(CFSTR("Bluetooth"));
    }
    if (CFEqual(key, CFSTR(kIOHIDProductKey))) {
        pthread_mutex_lock(&g_lock);
        CFTypeRef res = vdev->productName ? CFRetain(vdev->productName) : CFRetain(CFSTR("Controller"));
        pthread_mutex_unlock(&g_lock);
        return res;
    }
    return NULL;
}

static CFArrayRef hook_IOHIDDeviceCopyMatchingElements(IOHIDDeviceRef device,
                                                      CFDictionaryRef matching,
                                                      IOOptionBits options) {
    if (!is_virtual_device(device)) {
        return IOHIDDeviceCopyMatchingElements(device, matching, options);
    }
    VirtualHIDDevice *vdev = (VirtualHIDDevice *)device;
    int devIdx = (int)(vdev - &g_pool.devices[0]);
    const void *elems[NUM_ELEMS];
    for (int i = 0; i < NUM_ELEMS; i++) {
        elems[i] = &g_pool.elements[devIdx][i];
    }
    return CFArrayCreate(kCFAllocatorDefault, elems, NUM_ELEMS, NULL);
}

static IOReturn hook_IOHIDDeviceGetValue(IOHIDDeviceRef device,
                                         IOHIDElementRef element,
                                         IOHIDValueRef *pValue) {
    if (!is_virtual_device(device)) {
        return IOHIDDeviceGetValue(device, element, pValue);
    }
    if (!is_virtual_element(element) || !pValue) {
        return kIOReturnBadArgument;
    }
    VirtualHIDElement *el = (VirtualHIDElement *)element;
    update_virtual_element_value(el->devIndex, el->elemIndex);
    *pValue = (IOHIDValueRef)&g_pool.values[el->devIndex][el->elemIndex];
    return kIOReturnSuccess;
}

static uint32_t hook_IOHIDElementGetUsagePage(IOHIDElementRef element) {
    if (!is_virtual_element(element)) return IOHIDElementGetUsagePage(element);
    return ((VirtualHIDElement *)element)->usagePage;
}

static uint32_t hook_IOHIDElementGetUsage(IOHIDElementRef element) {
    if (!is_virtual_element(element)) return IOHIDElementGetUsage(element);
    return ((VirtualHIDElement *)element)->usage;
}

static IOHIDElementType hook_IOHIDElementGetType(IOHIDElementRef element) {
    if (!is_virtual_element(element)) return IOHIDElementGetType(element);
    return ((VirtualHIDElement *)element)->type;
}

static CFIndex hook_IOHIDElementGetLogicalMin(IOHIDElementRef element) {
    if (!is_virtual_element(element)) return IOHIDElementGetLogicalMin(element);
    return ((VirtualHIDElement *)element)->logicalMin;
}

static CFIndex hook_IOHIDElementGetLogicalMax(IOHIDElementRef element) {
    if (!is_virtual_element(element)) return IOHIDElementGetLogicalMax(element);
    return ((VirtualHIDElement *)element)->logicalMax;
}

static CFIndex hook_IOHIDValueGetIntegerValue(IOHIDValueRef value) {
    if (!is_virtual_value(value)) return IOHIDValueGetIntegerValue(value);
    return ((VirtualHIDValue *)value)->intValue;
}

DYLD_INTERPOSE(hook_CFGetTypeID, CFGetTypeID)
DYLD_INTERPOSE(hook_IOHIDManagerCreate, IOHIDManagerCreate)
DYLD_INTERPOSE(hook_IOHIDManagerRegisterDeviceMatchingCallback, IOHIDManagerRegisterDeviceMatchingCallback)
DYLD_INTERPOSE(hook_IOHIDManagerRegisterDeviceRemovalCallback, IOHIDManagerRegisterDeviceRemovalCallback)
DYLD_INTERPOSE(hook_IOHIDManagerScheduleWithRunLoop, IOHIDManagerScheduleWithRunLoop)
DYLD_INTERPOSE(hook_IOHIDManagerCopyDevices, IOHIDManagerCopyDevices)
DYLD_INTERPOSE(hook_IOHIDDeviceGetProperty, IOHIDDeviceGetProperty)
DYLD_INTERPOSE(hook_IOHIDDeviceCopyMatchingElements, IOHIDDeviceCopyMatchingElements)
DYLD_INTERPOSE(hook_IOHIDDeviceGetValue, IOHIDDeviceGetValue)
DYLD_INTERPOSE(hook_IOHIDElementGetUsagePage, IOHIDElementGetUsagePage)
DYLD_INTERPOSE(hook_IOHIDElementGetUsage, IOHIDElementGetUsage)
DYLD_INTERPOSE(hook_IOHIDElementGetType, IOHIDElementGetType)
DYLD_INTERPOSE(hook_IOHIDElementGetLogicalMin, IOHIDElementGetLogicalMin)
DYLD_INTERPOSE(hook_IOHIDElementGetLogicalMax, IOHIDElementGetLogicalMax)
DYLD_INTERPOSE(hook_IOHIDValueGetIntegerValue, IOHIDValueGetIntegerValue)

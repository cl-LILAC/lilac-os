#ifndef LILAC_EFI_H
#define LILAC_EFI_H

/* UEFI 2.10, x64 only. The COFF target already uses the Microsoft x64 ABI.
 * Keep unused trailing members out and check the offsets of service slots. */
#include <stddef.h>
#include <stdint.h>

typedef uint64_t Status;
typedef void *Handle;
typedef void *Event;
typedef uint16_t Char16;
typedef struct { uint32_t a; uint16_t b, c; uint8_t d[8]; } Guid;
typedef struct { uint16_t scan; Char16 unicode; } Key;
typedef struct Input Input;
typedef struct Output Output;
typedef struct File File;
typedef struct Filesystem Filesystem;

#define EFI_ERROR(n) ((UINT64_C(1) << 63) | (n))
#define EFI_LOAD_ERROR EFI_ERROR(1)
#define EFI_NOT_FOUND EFI_ERROR(14)
#define EFI_NOT_READY EFI_ERROR(6)
#define EVT_TIMER UINT32_C(0x80000000)
enum { FILE_READ = 1, FILE_WRITE = 2, TIMER_PERIODIC = 1 };

struct Input {
    void *reset;
    Status (*read_key)(Input *, Key *);
    Event wait_for_key;
};

struct Output {
    void *reset;
    Status (*print)(Output *, const Char16 *);
    void *test, *query, *set_mode;
    Status (*attribute)(Output *, size_t);
    Status (*clear)(Output *);
};

struct File {
    uint64_t revision;
    Status (*open)(File *, File **, const Char16 *, uint64_t, uint64_t);
    Status (*close)(File *);
    void *delete_file;
    Status (*read)(File *, size_t *, void *);
    Status (*write)(File *, size_t *, const void *);
    void *get_position, *set_position, *get_info, *set_info;
    Status (*flush)(File *);
};

struct Filesystem {
    uint64_t revision;
    Status (*open_volume)(Filesystem *, File **);
};

typedef struct {
    uint32_t revision;
    Handle parent;
    void *system;
    Handle device;
    void *file_path, *reserved;
    uint32_t options_size;
    void *options;
} LoadedImage;

typedef struct {
    uint64_t header[3];
    void *tpl_and_memory[7];
    Status (*create_event)(uint32_t, size_t, void (*)(Event, void *), void *, Event *);
    Status (*set_timer)(Event, unsigned, uint64_t);
    Status (*wait)(size_t, Event *, size_t *);
    void *signal;
    Status (*close_event)(Event);
    void *check_and_install[4];
    Status (*protocol)(Handle, const Guid *, void **);
    void *reserved_through_configuration[5];
    Status (*load_image)(uint8_t, Handle, void *, void *, size_t, Handle *);
    Status (*start_image)(Handle, size_t *, Char16 **);
    void *exit_image;
    Status (*unload_image)(Handle);
    void *exit_boot_services, *monotonic_count, *stall;
    Status (*watchdog)(size_t, uint64_t, size_t, Char16 *);
} BootServices;

typedef struct {
    uint64_t header[3];
    Char16 *vendor;
    uint32_t revision;
    Handle input_handle;
    Input *in;
    Handle output_handle;
    Output *out;
    Handle error_handle;
    Output *error;
    void *runtime;
    BootServices *boot;
} SystemTable;

_Static_assert(sizeof(wchar_t) == 2, "EFI strings");
_Static_assert(offsetof(SystemTable, boot) == 96, "EFI_SYSTEM_TABLE");
_Static_assert(offsetof(BootServices, protocol) == 152, "HandleProtocol");
_Static_assert(offsetof(BootServices, load_image) == 200, "LoadImage");
_Static_assert(offsetof(BootServices, watchdog) == 256, "SetWatchdogTimer");
_Static_assert(offsetof(LoadedImage, options) == 56, "LoadOptions");
_Static_assert(offsetof(File, flush) == 80, "Flush");

#endif

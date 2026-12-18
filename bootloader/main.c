#include "efi.h"
#include "boot.h"

static const Guid loaded_image = {0x5b1b31a1, 0x9562, 0x11d2, {0x8e,0x3f,0,0xa0,0xc9,0x69,0x72,0x3b}};
static const Guid simple_fs = {0x964e5b22, 0x6459, 0x11d2, {0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b}};
static const Guid device_path = {0x09576e91, 0x6d3f, 0x11d2, {0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b}};
static const Char16 manifest_path[] = L"\\EFI\\lilac\\boot.sexp";
static const Char16 state_path[] = L"\\EFI\\lilac\\trial.dat";

static BootServices *bs;
static Output *out;
static File *root;
static Handle parent;
static const uint8_t *device;
static char text[MANIFEST_MAX + 1];
static Manifest menu;

static void print(const Char16 *s)
{
    out->print(out, s);
}

static void ascii(const char *s)
{
    Char16 buf[81];
    while (*s) {
        size_t n = 0;
        while (*s && n < 80)
            buf[n++] = (unsigned char)*s++;
        buf[n] = 0;
        print(buf);
    }
}

static void number(int n)
{
    Char16 buf[] = {(Char16)('0' + n), 0};
    print(buf);
}

static void failure(const Char16 *message, Status status)
{
    Char16 hex[17];
    for (int i = 0; i < 16; ++i)
        hex[i] = L"0123456789abcdef"[(status >> (60 - 4*i)) & 15];
    hex[16] = 0;
    print(message);
    print(L" (EFI 0x");
    print(hex);
    print(L")\r\n");
}

static void *protocol(Handle handle, const Guid *guid)
{
    void *ptr = NULL;
    return bs->protocol(handle, guid, &ptr) ? NULL : ptr;
}

/* Request one byte beyond the limit. Never parse a truncated prefix. */
static size_t read_file(const Char16 *path, void *buf, size_t capacity)
{
    File *file;
    if (root->open(root, &file, path, FILE_READ, 0))
        return 0;
    size_t length = capacity;
    Status status = file->read(file, &length, buf);
    if (file->close(file) || status)
        return 0;
    return length;
}

static int read_budget(void)
{
    char buf[STATE_LEN + 1];
    size_t n = read_file(state_path, buf, sizeof buf);
    return remaining(&menu, buf, n);
}

static bool consume(int left)
{
    File *file;
    if (!left || read_budget() != left ||
        root->open(root, &file, state_path, FILE_READ | FILE_WRITE, 0))
        return false;
    char record[STATE_LEN], check[STATE_LEN + 1];
    encode_state(&menu, left - 1, record);
    size_t n = sizeof record;
    bool ok = !file->write(file, &n, record) && n == sizeof record && !file->flush(file);
    if (file->close(file) || !ok || read_file(state_path, check, sizeof check) != sizeof record)
        return false;
    for (size_t i = 0; i < sizeof record; ++i)
        if (record[i] != check[i])
            return false;
    return true;
}

static void draw(int selected, int automatic, int left)
{
    out->attribute(out, 7);
    out->clear(out);
    print(L"\r\n  LILAC Boot\r\n  --------------------------------------------\r\n\r\n");
    for (int i = 0; i <= menu.recovery; ++i) {
        if (i == menu.recovery)
            print(L"\r\n");
        if (i == selected)
            out->attribute(out, 0x1f);
        print(i == selected ? L"  > " : L"    ");
        ascii(menu.entries[i].id);
        if (i == (menu.trial == NO_TRIAL ? menu.good : menu.trial))
            print(L"  [active]");
        if (i == menu.good)
            print(L"  [known good]");
        if (i == menu.trial) {
            print(L"  [trial ");
            number(left);
            print(L" left]");
        }
        if (i == automatic)
            print(L"  [default]");
        out->attribute(out, 7);
        print(L"\r\n");
    }
    print(L"\r\n  Up/Down select    Enter boot    R Recovery\r\n");
    if (menu.trial != NO_TRIAL && !left)
        print(L"  Trial exhausted or unavailable. Falling back to known good.\r\n");
}

static int choose(Input *in, int left)
{
    int automatic = default_entry(&menu, left);
    int selected = automatic, seconds = menu.timeout;
    draw(selected, automatic, left);
    if (!in || !in->wait_for_key)
        return automatic;
    Event events[2] = {in->wait_for_key, NULL};
    if (bs->create_event(EVT_TIMER, 0, NULL, NULL, &events[1]))
        return automatic;
    if (bs->set_timer(events[1], TIMER_PERIODIC, 10000000)) {
        bs->close_event(events[1]);
        return automatic;
    }
    bool countdown = true;
    for (;;) {
        if (countdown) {
            print(L"\r  Boot in ");
            number(seconds);
            print(L"s ");
        }
        size_t event;
        if (bs->wait(countdown ? 2 : 1, events, &event)) {
            selected = automatic;
            break;
        }
        if (event == 1) {
            if (!--seconds)
                break;
            continue;
        }
        Key key;
        Status status = in->read_key(in, &key);
        if (status == EFI_NOT_READY)
            continue;
        if (status) {
            selected = automatic;
            break;
        }
        if (key.unicode == 'r' || key.unicode == 'R') {
            selected = menu.recovery;
            break;
        }
        if (key.unicode == '\r')
            break;
        if (key.scan == 1 || key.scan == 2) {
            countdown = false;
            selected = next_entry(&menu, left, selected, key.scan == 1 ? -1 : 1);
            draw(selected, automatic, left);
        }
    }
    bs->close_event(events[1]);
    print(L"\r\n");
    return selected;
}

/* Append a MEDIA_FILEPATH_DP to the loaded volume's single device path.
 * Device path nodes can be unaligned. Lengths include the node headers. */
static uint8_t *image_path(const char *name)
{
    enum { DEVICE_MAX = 1024 };
    static uint8_t path[DEVICE_MAX + 4 + (PATH_MAX_CHARS + 1)*2 + 4];
    size_t pos = 0;
    while (pos + 4 <= DEVICE_MAX) {
        size_t size = device[pos+2] | (device[pos+3] << 8);
        if (size < 4 || pos + size > DEVICE_MAX)
            return NULL;
        if (device[pos] == 0x7f) {
            if (device[pos+1] != 0xff || size != 4)
                return NULL;
            size_t start = pos;
            path[pos++] = 4;
            path[pos++] = 4;
            pos += 2;
            do {
                path[pos++] = *name == '/' ? '\\' : *name;
                path[pos++] = 0;
            } while (*name++);
            path[start+2] = (uint8_t)(pos - start);
            path[start+3] = (uint8_t)((pos - start) >> 8);
            path[pos++] = 0x7f;
            path[pos++] = 0xff;
            path[pos++] = 4;
            path[pos] = 0;
            return path;
        }
        for (size_t i = 0; i < size; ++i)
            path[pos+i] = device[pos+i];
        pos += size;
    }
    return NULL;
}

static Char16 *append(Char16 *p, const char *s, bool path)
{
    while (*s) {
        *p++ = path && *s == '/' ? '\\' : (unsigned char)*s;
        ++s;
    }
    *p = 0;
    return p;
}

static Status launch(int index)
{
    const Entry *entry = &menu.entries[index];
    print(L"  Starting ");
    ascii(entry->id);
    print(L"\r\n");
    Char16 initrd[PATH_MAX_CHARS + 1];
    append(initrd, entry->initrd, true);
    char byte;
    if (read_file(initrd, &byte, 1) != 1) {
        print(L"  Missing or empty initrd\r\n");
        return EFI_NOT_FOUND;
    }
    uint8_t *path = image_path(entry->kernel);
    if (!path)
        return EFI_LOAD_ERROR;
    Handle child = NULL;
    Status status = bs->load_image(0, parent, path, NULL, 0, &child);
    if (status) {
        if (child)
            bs->unload_image(child);
        return status;
    }
    LoadedImage *image = protocol(child, &loaded_image);
    if (!image) {
        bs->unload_image(child);
        return EFI_LOAD_ERROR;
    }

    /* Parser bounds: cmdline + subvol (64) + initrd path + fixed tokens + NUL. */
    static Char16 options[CMDLINE_MAX + 64 + PATH_MAX_CHARS + 64];
    Char16 *end = append(options, entry->cmdline, false);
    if (entry->subvol) {
        end = append(end, " rootflags=subvol=", false);
        end = append(end, entry->subvol, false);
    }
    end = append(end, " initrd=", false);
    end = append(end, entry->initrd, true);
    image->options = options;
    image->options_size = (uint32_t)((end + 1 - options) * sizeof(Char16));
    status = bs->start_image(child, NULL, NULL);
    /* A kernel that actually took over cannot return. */
    return status ? status : EFI_LOAD_ERROR;
}

Status efi_main(Handle handle, SystemTable *system)
{
    bs = system->boot;
    out = system->out;
    parent = handle;
    if (!out)
        return EFI_LOAD_ERROR;
    bs->watchdog(0, 0, 0, NULL);
    LoadedImage *self = protocol(handle, &loaded_image);
    if (!self)
        return EFI_NOT_FOUND;
    Filesystem *fs = protocol(self->device, &simple_fs);
    device = protocol(self->device, &device_path);
    if (!fs || !device || fs->open_volume(fs, &root))
        return EFI_NOT_FOUND;
    size_t length = read_file(manifest_path, text, sizeof text);
    if (!parse_manifest(&menu, text, length)) {
        print(L"LILAC Boot: missing or invalid boot.sexp\r\n");
        root->close(root);
        return EFI_LOAD_ERROR;
    }

    int left = menu.trial == NO_TRIAL ? 0 : read_budget();
    int selected = choose(system->in, left);
    if (selected == menu.trial) {
        if (!consume(left)) {
            print(L"  Trial state write failed. Falling back to known good.\r\n");
            selected = menu.good;
        } else {
            print(L"  Trial attempt recorded, remaining ");
            number(left - 1);
            print(L"\r\n");
        }
    }
    Status status = launch(selected);
    failure(L"  Handoff failed", status);
    if (selected != menu.good && selected != menu.recovery) {
        print(L"  Trying known good\r\n");
        status = launch(menu.good);
        failure(L"  Known good failed", status);
    }
    /* Never start an administrative recovery environment unattended. */
    root->close(root);
    return status;
}

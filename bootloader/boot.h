#ifndef LILAC_BOOT_H
#define LILAC_BOOT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    MANIFEST_MAX = 16384, OS_MAX = 8, PATH_MAX_CHARS = 192,
    CMDLINE_MAX = 1024, NONCE_LEN = 16, STATE_LEN = NONCE_LEN + 2,
    NO_TRIAL = -1
};

typedef struct {
    const char *id, *subvol, *kernel, *initrd, *cmdline;
} Entry;

typedef struct {
    int timeout, good, trial, limit, recovery;
    const char *nonce;
    Entry entries[OS_MAX + 1]; /* Recovery always last. */
} Manifest;

/* Strings borrow storage from the mutable, length-delimited input. */
bool parse_manifest(Manifest *m, char *input, size_t length);
int remaining(const Manifest *m, const char *state, size_t length);
void encode_state(const Manifest *m, int left, char state[STATE_LEN]);
int default_entry(const Manifest *m, int left);
int next_entry(const Manifest *m, int left, int selected, int direction);

#endif

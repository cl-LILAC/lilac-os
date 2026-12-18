#include "boot.h"
#include <assert.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static char sample[MANIFEST_MAX + 1], input[MANIFEST_MAX + 1];

static void append(size_t *used, const char *format, ...)
{
    va_list args;
    va_start(args, format);
    int n = vsnprintf(sample + *used, sizeof sample - *used, format, args);
    va_end(args);
    assert(n > 0 && (size_t)n < sizeof sample - *used);
    *used += (size_t)n;
}

static void check_limits(void)
{
    const char *payload = " :kernel \"/EFI/lilac/images/os.efi\""
                          " :initrd \"/EFI/lilac/images/os.img\" :cmdline \"rw\")";
    for (int count = 0; count <= OS_MAX + 1; ++count) {
        size_t used = 0;
        append(&used, "(:lilac-boot 1 :timeout 9 :known-good \"g0\" :trial () :entries (");
        for (int i = 0; i < count; ++i)
            append(&used, "(:os \"g%d\" :subvol \"@snapshots/g%d\"%s", i, i, payload);
        append(&used, "(:recovery%s))", payload);
        memset(sample + used, ' ', MANIFEST_MAX - used);
        memcpy(input, sample, MANIFEST_MAX);
        Manifest m;
        bool valid = parse_manifest(&m, input, MANIFEST_MAX);
        assert(valid == (count >= 1 && count <= OS_MAX));
        if (valid) {
            assert(m.recovery == count && m.trial == NO_TRIAL);
            assert(default_entry(&m, 0) == 0);
            assert(remaining(&m, "c0ffee001234abcd18", STATE_LEN) == 0);
        }
    }
}

static void reject_mutations(void)
{
    FILE *f = fopen("tests/invalid.tsv", "r");
    assert(f);
    char line[512];
    Manifest m;
    int cases = 0;
    while (fgets(line, sizeof line, f)) {
        line[strcspn(line, "\n")] = 0;
        char *replacement = strchr(line, '\t');
        assert(replacement);
        *replacement++ = 0;
        const char *p = strstr(sample, line);
        assert(p);
        int n = snprintf(input, sizeof input, "%.*s%s%s",
                         (int)(p - sample), sample, replacement, p + strlen(line));
        assert(n > 0 && n <= MANIFEST_MAX);
        if (parse_manifest(&m, input, (size_t)n)) {
            fprintf(stderr, "Accepted invalid replacement: %s -> %s\n", line, replacement);
            assert(false);
        }
        ++cases;
    }
    assert(feof(f) && cases);
    fclose(f);
    printf("C rejected %d malformed manifests\n", cases);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    FILE *f = fopen(argv[1], "r");
    assert(f);
    size_t n = fread(sample, 1, sizeof sample, f);
    assert(feof(f) && n > 1 && n < sizeof sample);
    fclose(f);

    Manifest m;
    reject_mutations();
    for (size_t i = 0; i < n - 1; ++i) { /* all except trailing LF */
        memcpy(input, sample, i);
        assert(!parse_manifest(&m, input, i));
    }
    memcpy(input, sample, n);
    input[n] = '\0';
    assert(!parse_manifest(&m, input, n + 1));
    assert(!parse_manifest(&m, input, MANIFEST_MAX + 1));

    memcpy(input, sample, n);
    assert(parse_manifest(&m, input, n));
    assert(m.good == 0 && m.trial == 1 && m.recovery == 2 && m.timeout == 2);
    assert(!strcmp(m.entries[m.trial].subvol, "@snapshots/os-world-002"));
    assert(!strcmp(m.entries[m.recovery].initrd, "/EFI/lilac/images/rescue.img"));
    assert(m.entries[m.recovery].subvol == NULL);
    assert(default_entry(&m, 1) == m.trial && default_entry(&m, 0) == m.good);
    assert(next_entry(&m, 1, m.good, 1) == m.trial);
    assert(next_entry(&m, 0, m.good, 1) == m.recovery);
    assert(next_entry(&m, 0, m.recovery, -1) == m.good);
    assert(next_entry(&m, 0, m.good, -1) == m.recovery);

    char state[STATE_LEN];
    encode_state(&m, 1, state);
    assert(!memcmp(state, "c0ffee001234abcd18", STATE_LEN));
    assert(remaining(&m, state, sizeof state) == 1);
    assert(remaining(&m, state, sizeof state - 1) == 0);
    assert(remaining(&m, state, sizeof state + 1) == 0);
    assert(remaining(&m, NULL, 0) == 0);
    for (size_t i = 0; i < sizeof state; ++i) {
        state[i] ^= 1;
        assert(remaining(&m, state, sizeof state) == 0);
        state[i] ^= 1;
    }
    assert(remaining(&m, "c0ffee001234abcd27", STATE_LEN) == 0);
    m.limit = 9;
    for (int i = 9; i >= 0; --i) {
        encode_state(&m, i, state);
        assert(remaining(&m, state, sizeof state) == i);
    }
    check_limits();
    puts("C manifest, navigation and trial checks passed");
}

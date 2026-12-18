#include "boot.h"

/* Closed grammar, no recursion, allocation, reader macros or escaped strings. */
typedef struct { char *p, *end; } Reader;

static bool space(char c)
{
    return c == ' ' || c == '\r' || c == '\n' || c == '\t';
}

static void skip(Reader *r)
{
    while (r->p < r->end && space(*r->p))
        ++r->p;
}

static bool boundary(const char *p, const char *end)
{
    return p == end || space(*p) || *p == '(' || *p == ')';
}

static bool take(Reader *r, const char *word)
{
    skip(r);
    char *p = r->p;
    bool paren = *word == '(' || *word == ')';
    while (*word)
        if (p == r->end || *p++ != *word++)
            return false;
    if (!paren && !boundary(p, r->end))
        return false;
    r->p = p;
    return true;
}

static int digit(Reader *r)
{
    skip(r);
    if (r->p == r->end)
        return -1;
    int n = *r->p++ - '0';
    return (n >= 1 && n <= 9 && boundary(r->p, r->end)) ? n : -1;
}

static bool quoted(Reader *r, const char **out, size_t max)
{
    skip(r);
    if (r->p == r->end || *r->p++ != '"')
        return false;
    char *start = r->p;
    while (r->p < r->end && *r->p != '"') {
        unsigned char c = *r->p++;
        if (c < 32 || c > 126 || c == '\\')
            return false;
    }
    if (r->p == r->end || r->p == start || (size_t)(r->p - start) > max)
        return false;
    *r->p++ = 0;
    *out = start;
    return boundary(r->p, r->end);
}

static bool prefix(const char *s, const char *part)
{
    while (*part)
        if (*s++ != *part++)
            return false;
    return true;
}

static bool same(const char *a, const char *b)
{
    while (*a && *a == *b) {
        ++a;
        ++b;
    }
    return *a == *b;
}

static bool slug(char c)
{
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
           (c >= 'A' && c <= 'Z') || c == '-' || c == '_';
}

static bool path(Reader *r, const char **out)
{
    static const char base[] = "/EFI/lilac/images/";
    if (!quoted(r, out, PATH_MAX_CHARS) || !prefix(*out, base))
        return false;
    const char *s = *out + sizeof(base) - 1;
    if (!slug(*s))
        return false;
    for (; *s; ++s) {
        if (slug(*s))
            continue;
        if ((*s != '/' && *s != '.') || !slug(s[1]))
            return false;
    }
    return true;
}

static bool payload(Reader *r, Entry *e)
{
    if (!take(r, ":kernel") || !path(r, &e->kernel) ||
        !take(r, ":initrd") || !path(r, &e->initrd) ||
        !take(r, ":cmdline") || !quoted(r, &e->cmdline, CMDLINE_MAX) || !take(r, ")"))
        return false;
    /* The loader alone supplies the subvolume and EFI-stub initrd path. */
    for (const char *p = e->cmdline; *p; ++p) {
        if (p != e->cmdline && p[-1] != ' ')
            continue;
        if (prefix(p, "initrd=") || prefix(p, "rootflags=") ||
            prefix(p, "-- ") || same(p, "--"))
            return false;
    }
    return true;
}

static bool os_entry(Reader *r, Entry *e)
{
    static const char snapshots[] = "@snapshots/";
    if (!quoted(r, &e->id, 40) || !take(r, ":subvol") || !quoted(r, &e->subvol, 64))
        return false;
    for (const char *s = e->id; *s; ++s)
        if (!slug(*s))
            return false;
    if (!same(e->subvol, "@root") &&
        !(prefix(e->subvol, snapshots) && same(e->subvol + sizeof(snapshots) - 1, e->id)
          && !same(e->id, "os-001"))) /* installer's read-only baseline */
        return false;
    return payload(r, e);
}

bool parse_manifest(Manifest *m, char *input, size_t length)
{
    if (!length || length > MANIFEST_MAX)
        return false;
    Reader r = {input, input + length};
    const char *good, *trial = NULL;
    m->good = m->trial = NO_TRIAL;
    m->limit = 0;
    m->nonce = NULL;
    if (!take(&r, "(") || !take(&r, ":lilac-boot") || !take(&r, "1") ||
        !take(&r, ":timeout") || (m->timeout = digit(&r)) < 1 ||
        !take(&r, ":known-good") || !quoted(&r, &good, 40) ||
        !take(&r, ":trial") || !take(&r, "("))
        return false;
    if (!take(&r, ")")) {
        if (!quoted(&r, &trial, 40) || !quoted(&r, &m->nonce, NONCE_LEN) ||
            (m->limit = digit(&r)) < 1 || !take(&r, ")"))
            return false;
        for (int i = 0; i < NONCE_LEN; ++i) {
            char c = m->nonce[i];
            if (!(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f'))
                return false;
        }
    }
    if (!take(&r, ":entries") || !take(&r, "("))
        return false;
    int count = 0;
    for (;;) {
        if (!take(&r, "("))
            return false;
        Entry *e = &m->entries[count];
        if (take(&r, ":recovery")) {
            m->recovery = count;
            e->id = "Recovery Environment";
            e->subvol = NULL;
            if (!payload(&r, e))
                return false;
            break;
        }
        if (count == OS_MAX || !take(&r, ":os") || !os_entry(&r, e))
            return false;
        for (int i = 0; i < count; ++i)
            if (same(m->entries[i].id, e->id) || same(m->entries[i].subvol, e->subvol))
                return false;
        if (same(good, e->id))
            m->good = count;
        if (trial && same(trial, e->id))
            m->trial = count;
        ++count;
    }
    if (!take(&r, ")") || !take(&r, ")"))
        return false;
    skip(&r);
    return r.p == r.end && m->good >= 0 &&
           (!trial || (m->trial >= 0 && m->trial != m->good));
}

/* A missing, torn or stale record must never replenish a trial. */
int remaining(const Manifest *m, const char *state, size_t length)
{
    if (m->trial == NO_TRIAL || length != STATE_LEN)
        return 0;
    for (int i = 0; i < NONCE_LEN; ++i)
        if (state[i] != m->nonce[i])
            return 0;
    int n = state[NONCE_LEN] - '0';
    return n >= 0 && n <= m->limit && state[NONCE_LEN + 1] == '9' - n ? n : 0;
}

void encode_state(const Manifest *m, int left, char state[STATE_LEN])
{
    for (int i = 0; i < NONCE_LEN; ++i)
        state[i] = m->nonce[i];
    state[NONCE_LEN] = '0' + left;
    state[NONCE_LEN + 1] = '9' - left;
}

int default_entry(const Manifest *m, int left)
{
    return m->trial != NO_TRIAL && left > 0 ? m->trial : m->good;
}

int next_entry(const Manifest *m, int left, int selected, int direction)
{
    int n = m->recovery + 1;
    do {
        selected = (selected + direction + n) % n;
    } while (selected == m->trial && !left);
    return selected;
}

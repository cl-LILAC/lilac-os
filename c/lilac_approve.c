/* One non-setuid, hostd-owned authorization on a reserved Linux VT. This
 * process never receives a command, creates a ticket or runs the operation.
 * Only the exit status is consumed. The desktop never supplies a password. */
#include <errno.h>
#include <fcntl.h>
#include <linux/kd.h>
#include <linux/vt.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

#define APPROVAL_VT 12
#define CANCELLED 3
#define EXPIRED 4

extern int lilac_verify_pam(const char *, const char *, const char *);

static volatile sig_atomic_t stop;
static void interrupt(int sig) { stop = sig == SIGALRM ? EXPIRED : CANCELLED; }

static int active_vt(int fd)
{
    struct vt_stat state = {0};
    if (ioctl(fd, VT_GETSTATE, &state) < 0)
        return -1;
    return state.v_active;
}

static int safe_text(const char *text)
{
    const unsigned char *p = (const unsigned char *)text;
    if (!*p || strlen(text) > 2048) return 0;
    while (*p) {
        if (*p < 0x20 || *p > 0x7e) return 0;
        ++p;
    }
    return 1;
}

/* Enter is the consent gesture. Esc, Ctrl+C, loss of VT or parent exit
 * cancel the entire request. Refuse oversized input instead of truncating. */
static int get_consent(int fd, const char *service, const char *user)
{
    unsigned char password[4096] = {0};
    size_t used = 0;
    int result = CANCELLED;
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    if (mlock(password, sizeof password)) return 2;
    while (!stop && active_vt(fd) == APPROVAL_VT) {
        int ready = poll(&pfd, 1, 150);
        if (!ready || (ready < 0 && errno == EINTR)) continue;
        if (ready < 0 || pfd.revents != POLLIN) break;
        unsigned char ch;
        if (read(fd, &ch, 1) != 1 || active_vt(fd) != APPROVAL_VT) break;
        if (ch == 27 || ch == 3 || ch == 4 || ch == 0) break;
        if (ch == '\r' || ch == '\n') {
            if (used && !stop) result = lilac_verify_pam(service, user, (char *)password);
            break;
        }
        if (ch == 21) { explicit_bzero(password, used); used = 0; continue; }
        if (ch == 8 || ch == 127) {
            if (used) password[--used] = 0;
            continue;
        }
        if (ch < 32 || used >= sizeof(password) - 1) break;
        password[used++] = ch;
    }
    explicit_bzero(password, sizeof password);
    munlock(password, sizeof password);
    if (stop) return stop;
    return active_vt(fd) == APPROVAL_VT ? result : CANCELLED;
}

int main(int argc, char **argv)
{
    /* SERVICE USER RETURN-VT CODE authoritative-summary [extra-lines ...] */
    if (getuid() || geteuid() || argc < 6 || argc > 17) return 2;
    for (int i = 1; i < argc; ++i) if (!safe_text(argv[i])) return 2;
    char *end;
    long from = strtol(argv[3], &end, 10);
    if (*end || from < 1 || from > 63 || from == APPROVAL_VT) return 2;
    if (prctl(PR_SET_DUMPABLE, 0) || prctl(PR_SET_PDEATHSIG, SIGTERM) || getppid() == 1)
        return 2;
    struct sigaction sa = { .sa_handler = interrupt };
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGALRM, &sa, NULL) || sigaction(SIGTERM, &sa, NULL) ||
        sigaction(SIGHUP, &sa, NULL) || sigaction(SIGINT, &sa, NULL)) return 2;
    alarm(90);

    /* VT 12 must be unused, in text mode and outside any login session. */
    int ctl = open("/dev/tty0", O_RDWR | O_CLOEXEC | O_NOCTTY);
    struct vt_stat state = {0};
    if (ctl < 0 || ioctl(ctl, VT_GETSTATE, &state) < 0 ||
        state.v_active != from || (state.v_state & (1U << APPROVAL_VT))) return 2;
    int fd = open("/dev/tty12", O_RDWR | O_CLOEXEC | O_NOCTTY | O_NOFOLLOW);
    int mode;
    struct stat st;
    struct termios old, raw;
    if (fd < 0 || fstat(fd, &st) || !S_ISCHR(st.st_mode) || st.st_uid ||
        ioctl(fd, KDGETMODE, &mode) < 0 || mode != KD_TEXT || tcgetattr(fd, &old) ||
        ioctl(fd, TIOCEXCL) < 0) return 2;
    raw = old;
    cfmakeraw(&raw);
    int result = 2;
    if (fchmod(fd, 0600)) goto done;
    if (tcsetattr(fd, TCSAFLUSH, &raw)) goto restore;
    if (dprintf(fd, "\033c\033[2J\033[H\033[1;36mLILAC OS   /   SINGLE ACTION APPROVAL   /   VT 12\033[0m\r\n"
                    "\r\nAccount   %s     Request   %s\r\n\r\n", argv[2], argv[4]) < 0) goto restore;
    for (int i = 5; i < argc; ++i)
        if (dprintf(fd, "%s\r\n", argv[i]) < 0) goto restore;
    if (dprintf(fd, "\r\nCheck the action, target and request code before approving.\r\n"
                    "Esc cancels. Enter confirms this one action. Ctrl+U clears input.\r\n") < 0)
        goto restore;
    while (!stop && active_vt(fd) == from) poll(NULL, 0, 100);
    if (stop || active_vt(fd) != APPROVAL_VT || tcflush(fd, TCIFLUSH)) goto restore;
    if (dprintf(fd, "\r\nLogin password (hidden)   ") < 0) goto restore;
    result = get_consent(fd, argv[1], argv[2]);
restore:
    (void)dprintf(fd, "\033c\033[2J\033[H");
    if (active_vt(fd) == APPROVAL_VT) (void)ioctl(ctl, VT_ACTIVATE, from);
    if (tcsetattr(fd, TCSAFLUSH, &old)) result = 2;
    if (fchmod(fd, st.st_mode & 0777)) result = 2;
done:
    (void)ioctl(fd, TIOCNXCL);
    close(fd);
    close(ctl);
    return stop ? stop : result;
}

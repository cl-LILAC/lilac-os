/* PID 1 in the disposable test initramfs. Do not touch the ESP or mount root. */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <unistd.h>

static int read_line(const char *path, char *buf, int size)
{
    FILE *fp = fopen(path, "r");
    if (!fp)
        return 0;
    int ok = fgets(buf, size, fp) != NULL;
    fclose(fp);
    return ok;
}

int main(void)
{
    if (getpid() != 1)
        return 1;
    mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    int fd = open("/dev/console", O_WRONLY);
    char mode[16], cmdline[2048];
    if (!mount("proc", "/proc", "proc", 0, NULL) &&
        read_line("/proc/cmdline", cmdline, sizeof cmdline) &&
        read_line("/mode", mode, sizeof mode))
        dprintf(fd, "LILAC PID1 [%s] %s", mode, cmdline);
    reboot(RB_POWER_OFF);
    return 1;
}

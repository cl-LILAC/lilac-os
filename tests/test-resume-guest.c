/* Test-only PID 1 for the disposable QEMU root. Never writes power state. */
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int matches(const char *path, const char *needle, int exact) {
    FILE *file = fopen(path, "r");
    char line[1024];
    int found = 0;
    if (!file) return 0;
    while (fgets(line, sizeof line, file))
        if (exact ? strcmp(line, needle) == 0 : strstr(line, needle) != NULL) found = 1;
    fclose(file);
    return found;
}

int main(void) {
    if (getpid() != 1) return 1;
    FILE *out = fopen("/dev/console", "w");
    if (!out) return 1;
    int enabled = matches("/proc/cmdline", "lilac.resume=", 0);
    char dev[48] = {0}, expected[80], device_line[50];
    FILE *fp = fopen("/sys/class/block/vda2/dev", "r");
    int ok = fp && fscanf(fp, "%47s", dev) == 1;
    if (fp) fclose(fp);
    snprintf(expected, sizeof expected, "/dev/vda2 %s\n", dev);
    snprintf(device_line, sizeof device_line, "%s\n", dev);
    ok = ok && matches("/proc/mounts", " / btrfs ", 0) &&
         matches("/proc/swaps", "Filename", 0) &&
         matches("/proc/swaps", "/dev/vda2", 0) == enabled;
    if (enabled) {
        ok = ok && matches("/run/lilac-resume", expected, 1) &&
             matches("/sys/power/resume", device_line, 1) &&
             matches("/sys/power/resume_offset", "0\n", 1);
    } else {
        ok = ok && access("/run/lilac-resume", F_OK) != 0 &&
             matches("/sys/power/resume", "0:0\n", 1);
    }
    fprintf(out, "RESUME-TEST %s %s %s\n", ok ? "PASS" : "FAIL",
            enabled ? "enabled" : "disabled", dev);
    fclose(out);
    for (;;) pause();
}

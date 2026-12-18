/*
 * lilac-auth: minimal non-setuid C11 PAM verification helper for lilac-hostd.
 *
 * Usage:
 *   lilac-auth [--service NAME]
 *
 * Reads "username\0password\0" (max 4096 bytes) from stdin. Never accepts
 * passwords via argv or environment variables. Always zeroes the password
 * buffer via explicit_bzero() before exiting.
 *
 * Exit codes:
 *   0 - authenticated and account valid
 *   1 - authentication or account validation denied
 *   2 - malformed input, invalid usage, or PAM initialization error
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <security/pam_appl.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_INPUT_BYTES    4096U
#define MAX_USERNAME_BYTES 128U
#define MAX_SERVICE_BYTES  128U

struct conv_ctx {
    const char *password;
};

static int is_valid_service_char(unsigned char c)
{
    return (c >= 'A' && c <= 'Z') ||
           (c >= 'a' && c <= 'z') ||
           (c >= '0' && c <= '9') ||
           c == '.' || c == '_' || c == '-';
}

static int valid_service_name(const char *s)
{
    if (!s || s[0] == '\0')
        return 0;
    if (strcmp(s, ".") == 0 || strcmp(s, "..") == 0)
        return 0;
    size_t len = 0;
    for (; s[len] != '\0'; len++) {
        if (len >= MAX_SERVICE_BYTES)
            return 0;
        if (!is_valid_service_char((unsigned char)s[len]))
            return 0;
    }
    return len > 0;
}

static int is_valid_username_char(unsigned char c)
{
    return (c >= 'A' && c <= 'Z') ||
           (c >= 'a' && c <= 'z') ||
           (c >= '0' && c <= '9') ||
           c == '.' || c == '_' || c == '-' || c == '@';
}

static int valid_username(const char *s, size_t len)
{
    if (!s || len == 0 || len > MAX_USERNAME_BYTES)
        return 0;
    if (s[0] == '-')
        return 0;
    for (size_t i = 0; i < len; i++) {
        if (!is_valid_username_char((unsigned char)s[i]))
            return 0;
    }
    return 1;
}

static void free_pam_responses(struct pam_response *resp, int count)
{
    if (!resp)
        return;
    for (int i = 0; i < count; i++) {
        if (resp[i].resp) {
            explicit_bzero(resp[i].resp, strlen(resp[i].resp));
            free(resp[i].resp);
            resp[i].resp = NULL;
        }
    }
    free(resp);
}

static int lilac_pam_conv(int num_msg,
                          const struct pam_message **msg,
                          struct pam_response **resp_out,
                          void *appdata_ptr)
{
    if (num_msg <= 0 || num_msg > PAM_MAX_NUM_MSG || !msg || !resp_out || !appdata_ptr)
        return PAM_CONV_ERR;

    const struct conv_ctx *ctx = (const struct conv_ctx *)appdata_ptr;
    struct pam_response *resp = calloc((size_t)num_msg, sizeof(*resp));
    if (!resp)
        return PAM_BUF_ERR;

    for (int i = 0; i < num_msg; i++) {
        if (!msg[i]) {
            free_pam_responses(resp, num_msg);
            return PAM_CONV_ERR;
        }
        resp[i].resp = NULL;
        resp[i].resp_retcode = 0;

        switch (msg[i]->msg_style) {
        case PAM_PROMPT_ECHO_OFF: {
            size_t plen = strlen(ctx->password);
            char *copy = malloc(plen + 1U);
            if (!copy) {
                free_pam_responses(resp, num_msg);
                return PAM_BUF_ERR;
            }
            memcpy(copy, ctx->password, plen + 1U);
            resp[i].resp = copy;
            break;
        }
        case PAM_PROMPT_ECHO_ON: {
            char *empty = calloc(1U, 1U);
            if (!empty) {
                free_pam_responses(resp, num_msg);
                return PAM_BUF_ERR;
            }
            resp[i].resp = empty;
            break;
        }
        case PAM_ERROR_MSG:
        case PAM_TEXT_INFO:
            break;
        default:
            free_pam_responses(resp, num_msg);
            return PAM_CONV_ERR;
        }
    }

    *resp_out = resp;
    return PAM_SUCCESS;
}

/* The console helper and the legacy stdin protocol share account checks.
 * Nothing about this call grants a ticket or selects an operation. */
int lilac_verify_pam(const char *service, const char *username, const char *password)
{
    if (!valid_service_name(service) || !valid_username(username, strlen(username)))
        return 2;
    struct conv_ctx ctx = { .password = password };
    struct pam_conv conv = {
        .conv = lilac_pam_conv,
        .appdata_ptr = &ctx
    };

    pam_handle_t *pamh = NULL;
    int rc = pam_start(service, username, &conv, &pamh);
    if (rc != PAM_SUCCESS || !pamh) {
        if (pamh)
            pam_end(pamh, rc);
        return 2;
    }

    rc = pam_authenticate(pamh, 0);
    if (rc != PAM_SUCCESS) {
        pam_end(pamh, rc);
        return 1;
    }

    rc = pam_acct_mgmt(pamh, 0);
    if (rc != PAM_SUCCESS) {
        pam_end(pamh, rc);
        return 1;
    }

    pam_end(pamh, PAM_SUCCESS);
    return 0;

}
#ifndef LILAC_AUTH_LIBRARY
int main(int argc, char **argv)
{
    const char *service = "lilac-auth";

    if (argc == 1) {
        /* Default service */
    } else if (argc == 3 && strcmp(argv[1], "--service") == 0) {
        service = argv[2];
    } else {
        return 2;
    }

    if (!valid_service_name(service))
        return 2;

    unsigned char buf[MAX_INPUT_BYTES + 1U];
    memset(buf, 0, sizeof(buf));

    size_t total = 0;
    while (total < sizeof(buf)) {
        ssize_t n = read(STDIN_FILENO, buf + total, sizeof(buf) - total);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            explicit_bzero(buf, sizeof(buf));
            return 2;
        }
        if (n == 0)
            break;
        total += (size_t)n;
    }

    int exit_code = 2;

    if (total == 0 || total > MAX_INPUT_BYTES)
        goto cleanup;

    unsigned char *nul1 = memchr(buf, '\0', total);
    if (!nul1)
        goto cleanup;

    size_t ulen = (size_t)(nul1 - buf);
    const char *username = (const char *)buf;
    if (!valid_username(username, ulen))
        goto cleanup;

    size_t rest_offset = ulen + 1U;
    if (rest_offset >= total)
        goto cleanup;

    unsigned char *nul2 = memchr(buf + rest_offset, '\0', total - rest_offset);
    if (!nul2)
        goto cleanup;

    /* Reject trailing bytes after the terminating NUL of password. */
    if ((size_t)(nul2 - buf) + 1U != total)
        goto cleanup;

    const char *password = (const char *)(buf + rest_offset);

    exit_code = lilac_verify_pam(service, username, password);

cleanup:
    explicit_bzero(buf, sizeof(buf));
    return exit_code;
}
#endif

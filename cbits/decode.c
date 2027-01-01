/*
 * libpandoc: bytes in an encoding that the system knows, as UTF-8, for the
 * include step (LibPandoc.Panclude). GHC's own encodings are not used: it
 * takes only those that the system can write as well as read, and musl (the
 * static library, wasm) can read GBK, Big5 and EUC-KR, not write them.
 *
 * Copyright (C) 2027 Kolen Cheung
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * 0, and the text in *out (to be freed) and *out_len; or not 0: the name is
 * not one of an encoding that the system knows, the bytes are not in it, or
 * there is no memory. Nothing is replaced or left out.
 */
int libpandoc_decode(const char *name, char *in, size_t in_len, char **out, size_t *out_len);

#ifdef _WIN32

#include <windows.h>

/* Windows numbers its encodings: the names that are not a number. */
static const struct { const char *name; UINT page; } pages[] = {
    {"utf-8", CP_UTF8},    {"utf8", CP_UTF8},     {"ascii", 20127},
    {"us-ascii", 20127},   {"latin1", 28591},     {"big5", 950},
    {"euc-jp", 20932},     {"euc-kr", 949},       {"gb18030", 54936},
    {"gb2312", 936},       {"gbk", 936},          {"koi8-r", 20866},
    {"koi8-u", 21866},     {"macintosh", 10000},  {"shift_jis", 932},
    {"shift-jis", 932},    {"sjis", 932},
};

static UINT code_page(const char *name)
{
    static const struct { const char *prefix; UINT add; } numbered[] = {
        {"cp", 0}, {"windows-", 0}, {"iso-8859-", 28590},
    };
    for (size_t i = 0; i < sizeof pages / sizeof *pages; i++)
        if (_stricmp(name, pages[i].name) == 0)
            return pages[i].page;
    for (size_t i = 0; i < sizeof numbered / sizeof *numbered; i++) {
        size_t n = strlen(numbered[i].prefix);
        if (_strnicmp(name, numbered[i].prefix, n) == 0) {
            const char *digits = name + n;
            size_t len = strlen(digits);
            /* (0 to 3 stand for the user's own settings) */
            if (len < 1 || len > 5 || strspn(digits, "0123456789") != len)
                return 0;
            UINT page = (UINT)atoi(digits) + numbered[i].add;
            return page > 3 ? page : 0;
        }
    }
    return 0;
}

/* UTF-16, which is no code page: its byte order as named, or as a mark says,
 * or little-endian. -1: not one of its names; 1: not UTF-16. */
static int utf16(const char *name, const char *in, size_t in_len, WCHAR **wide, int *wide_len)
{
    int big = _stricmp(name, "utf-16be") == 0;
    int any = _stricmp(name, "utf-16") == 0;
    if (!big && !any && _stricmp(name, "utf-16le") != 0)
        return -1;
    const unsigned char *b = (const unsigned char *)in;
    if (any && in_len >= 2 && b[0] == 0xFE && b[1] == 0xFF)
        big = 1;
    if (in_len % 2 != 0)
        return 1;
    *wide_len = (int)(in_len / 2);
    *wide = malloc(in_len + 2);
    if (!*wide)
        return 1;
    for (size_t i = 0; i < in_len / 2; i++)
        (*wide)[i] = (WCHAR)(big ? b[2 * i] << 8 | b[2 * i + 1] : b[2 * i + 1] << 8 | b[2 * i]);
    return 0;
}

int libpandoc_decode(const char *name, char *in, size_t in_len, char **out, size_t *out_len)
{
    WCHAR *wide = NULL;
    int wide_len = 0, done = 1;
    if (in_len > INT_MAX / 4)
        return 1;
    int is16 = utf16(name, in, in_len, &wide, &wide_len);
    if (is16 > 0)
        return 1;
    if (is16 < 0) {
        UINT page = code_page(name);
        if (page == 0)
            return 1;
        /* (a size of 0 is an error to these functions) */
        if (in_len > 0) {
            wide_len = MultiByteToWideChar(page, MB_ERR_INVALID_CHARS, in, (int)in_len, NULL, 0);
            if (wide_len <= 0)
                return 1;
        }
        wide = malloc(((size_t)wide_len + 1) * sizeof(WCHAR));
        if (!wide)
            return 1;
        if (wide_len > 0)
            MultiByteToWideChar(page, MB_ERR_INVALID_CHARS, in, (int)in_len, wide, wide_len);
    }
    int len = 0;
    if (wide_len > 0)
        len = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide, wide_len, NULL, 0, NULL, NULL);
    if (len > 0 || wide_len == 0) {
        *out = malloc((size_t)len + 1);
        if (*out) {
            if (len > 0)
                WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide, wide_len, *out, len, NULL, NULL);
            *out_len = (size_t)len;
            done = 0;
        }
    }
    free(wide);
    return done;
}

#else

#include <errno.h>
#include <iconv.h>

int libpandoc_decode(const char *name, char *in, size_t in_len, char **out, size_t *out_len)
{
    iconv_t cd = iconv_open("UTF-8", name);
    if (cd == (iconv_t)-1)
        return 1;
    size_t size = in_len + in_len / 2 + 16, used = 0;
    char *text = malloc(size);
    int flushing = 0, failed = !text;
    while (!failed) {
        char *to = text + used;
        size_t left = size - used;
        /* (the last call, without input, writes what the encoding held back) */
        size_t r = flushing ? iconv(cd, NULL, NULL, &to, &left) : iconv(cd, &in, &in_len, &to, &left);
        int error = errno;
        used = size - left;
        if (r != (size_t)-1) {
            if (flushing)
                break;
            flushing = 1;
        } else if (error == E2BIG && size <= SIZE_MAX / 2) {
            char *more = realloc(text, size * 2);
            failed = !more;
            if (more) {
                text = more;
                size *= 2;
            }
        } else {
            failed = 1;
        }
    }
    iconv_close(cd);
    if (failed) {
        free(text);
        return 1;
    }
    *out = text;
    *out_len = used;
    return 0;
}

#endif

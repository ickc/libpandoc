/* A format of the caller's (pandoc_register_format, 1.20): registered
 * before anything else is called, then read and written by its function,
 * in conversions, by pandoc_read_many and by the command's arguments, from
 * several threads' worth of texts at once. What it is told is tested in
 * wasm/test.mjs.
 *
 *   cc test/formats.c -Idist/include -Ldist/lib -lpandoc && ./a.out
 */
#include <stdio.h>
#include <string.h>
#include <libpandoc.h>

static int failures = 0;

static void check(int ok, const char *what)
{
    printf("%s: %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

static const char document[] =
    "{\"pandoc-api-version\":[1,24],\"meta\":{},\"blocks\":"
    "[{\"t\":\"Para\",\"c\":[{\"t\":\"Str\",\"c\":\"read\"}]}]}";

/* Reads any text as one paragraph, "read"; writes userdata. */
static int toy(void *userdata, const char *doc, size_t doc_len,
               const char *context, size_t context_len, pandoc_buffer *out)
{
    char c[4096];
    size_t n = context_len < sizeof c - 1 ? context_len : sizeof c - 1;
    (void)doc;
    (void)doc_len;
    memcpy(c, context, n);
    c[n] = 0;
    if (strstr(c, "+refused")) {
        pandoc_buffer_set(out, "refused", 7);
        return 1;
    }
    if (strstr(c, "\"call\":\"read\""))
        pandoc_buffer_set(out, document, sizeof document - 1);
    else
        pandoc_buffer_set(out, userdata, strlen(userdata));
    return 0;
}

static int other(void *userdata, const char *doc, size_t doc_len,
                 const char *context, size_t context_len, pandoc_buffer *out)
{
    return toy(userdata, doc, doc_len, context, context_len, out);
}

/* Whether the call succeeded with this output, or, with none expected,
 * failed with a message holding `error`. */
static int gives(pandoc_result *r, const char *expected, const char *error)
{
    int ok = expected != NULL
        ? r->status == 0 && r->output_len == strlen(expected) && memcmp(r->output, expected, r->output_len) == 0
        : r->status != 0 && strcmp(r->error_kind, "PandocFormatError") == 0 && strstr(r->error_message, error) != NULL;
    if (!ok)
        printf("  status %d: %s%s\n", r->status, r->status ? r->error_message : "", r->status ? "" : r->output);
    pandoc_result_free(r);
    return ok;
}

static pandoc_result *convert(const char *options, const char *input)
{
    return pandoc_convert(options, strlen(options), input, strlen(input));
}

int main(void)
{
    static char written[] = "written\n";
    const char *args[] = {"-f", "toy", "-t", "html"};
    const char many[] = "{\"options\":{\"from\":\"toy\"},\"inputs\":[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\",\"h\"]}";
    pandoc_result *r;
    const char *p;
    int n = 0;

    check(pandoc_register_format("toy", toy, written) == 0, "registered");
    check(pandoc_register_format("toy", toy, written) == 0, "again, the same");
    check(pandoc_register_format("toy", other, written) == -1, "again, another function");
    check(pandoc_register_format("toy", toy, NULL) == -1, "again, other data");
    check(pandoc_register_format("mine:toy", other, written) == 0, "a second one");
    check(pandoc_register_format(NULL, toy, NULL) == -1 && pandoc_register_format("", toy, NULL) == -1
          && pandoc_register_format("Toy", toy, NULL) == -1 && pandoc_register_format("a-b", toy, NULL) == -1
          && pandoc_register_format("a.lua", toy, NULL) == -1
          && pandoc_register_format("pandoc:toy", toy, NULL) == -1, "names refused");
    check(pandoc_register_format("null", NULL, NULL) == -1, "no function");

    check(gives(convert("{\"from\":\"toy\",\"to\":\"html\"}", "x"), "<p>read</p>\n", NULL), "read");
    check(gives(convert("{\"from\":\"markdown\",\"to\":\"mine:toy+x\"}", "x"), "written\n", NULL), "written");
    check(gives(convert("{\"from\":\"toy\",\"to\":\"toy\"}", "x"), "written\n", NULL), "both");
    check(gives(convert("{\"from\":\"pandoc:markdown\",\"to\":\"html\"}", "*x*"), "<p><em>x</em></p>\n", NULL), "pandoc's own");
    check(gives(convert("{\"from\":\"toy+refused\",\"to\":\"html\"}", "x"), NULL, "refused"), "refused, reading");
    check(gives(convert("{\"from\":\"markdown\",\"to\":\"toy+refused\"}", "x"), NULL, "refused"), "refused, writing");
    check(gives(pandoc_convert_args(4, args, "x", 1), "<p>read</p>\n", NULL), "the arguments");

    r = pandoc_read_many(many, sizeof many - 1);
    if (r->status == 0)
        for (p = r->output; (p = strstr(p, "\"read\"")) != NULL; p++) n++;
    check(n == 8, "many texts");
    pandoc_result_free(r);
    printf(failures ? "%d failed\n" : "all passed\n", failures);
    return failures != 0;
}

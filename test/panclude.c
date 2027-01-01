/* The include step built in ("panclude" among the filters, 1.15): what
 * panclude's conformance cases (test/panclude.mjs) don't cover. The
 * options: the entries' spellings and their errors, the host's roots for
 * untrusted options; the step's place among the filters; and each guarantee
 * the step could have broken: nothing read outside its roots (through ..,
 * an absolute path, a symbolic link), nothing read under pandoc's sandbox
 * or for untrusted options without roots given, nothing read by an
 * included file's own includes (LaTeX's \input), nothing of a file in a
 * message, and a program named panclude not run; a file read once in a
 * conversion (1.17), whatever includes it, and nothing of it kept for the
 * next; an included notebook's media in the media bag, for --extract-media.
 * The canaries are files this test writes (and removes) under pcl/ in the
 * current directory.
 *
 *   cc test/panclude.c -Idist/include -Ldist/lib -lpandoc && ./a.out
 *
 * Not on Windows: the symbolic links, the program named panclude, and the
 * named pipes that tell how many times a file is read. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libpandoc.h>
#ifdef _WIN32
#include <direct.h>
#define make_dir(d) _mkdir(d)
#define get_cwd _getcwd
#define remove_dir _rmdir
#else
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#define make_dir(d) mkdir(d, 0755)
#define get_cwd getcwd
#define remove_dir rmdir
#endif

static int failures = 0;

static void check(int ok, const char *what)
{
    printf("%s: %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

static void write_file(const char *path, const char *text)
{
    FILE *f = fopen(path, "wb");
    if (f) { fputs(text, f); fclose(f); }
}

static int has(const char *s, const char *what) { return s && strstr(s, what); }

static int count(const char *s, const char *what)
{
    int n = 0;
    for (const char *p = s ? strstr(s, what) : NULL; p; p = strstr(p + 1, what)) n++;
    return n;
}

static int exists(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (f) fclose(f);
    return f != NULL;
}

#ifndef _WIN32
/* A named pipe holding these bytes, with no writer left: the first to read
 * it gets them, and whoever reads it again gets an empty file. Returns the
 * reading end that keeps the bytes there (to close afterwards), -1 if the
 * pipe can't be made. */
static int pipe_with(const char *path, const char *bytes, size_t len)
{
    if (mkfifo(path, 0644) != 0) return -1;
    int keep = open(path, O_RDONLY | O_NONBLOCK);
    if (keep < 0) return -1;
    int w = open(path, O_WRONLY | O_NONBLOCK);
    if (w < 0 || write(w, bytes, len) != (ssize_t)len) { close(keep); return -1; }
    close(w);
    return keep;
}
#endif

static void show(const pandoc_result *r)
{
    if (r && r->error_kind) printf("      %s: %.300s\n", r->error_kind, r->error_message);
}

/* The result shows nothing of the canaries: output, error, log. */
static int clean(const pandoc_result *r)
{
    return r && !has(r->output, "CANARY") && !has(r->error_message, "CANARY") && !has(r->log, "CANARY");
}

static pandoc_result *convert(const char *opts, const char *input)
{
    return pandoc_convert(opts, strlen(opts), input, input ? strlen(input) : 0);
}

static int option_error(const pandoc_result *r, const char *what)
{
    return r && r->status != 0 && has(r->error_kind, "PandocOptionError") && has(r->error_message, what);
}

/* A callback filter that notes whether the document it is given still has
 * the include attribute, and whether it has the file's text. */
static int seen_include[2], seen_content[2];

static int spy(void *data, const char *doc, size_t len, const char *ctx, size_t ctx_len, pandoc_buffer *out)
{
    (void)ctx; (void)ctx_len;
    int i = *(int *)data;
    char *s = malloc(len + 1);
    if (!s) return 1;
    memcpy(s, doc, len);
    s[len] = 0;
    seen_include[i] = has(s, "\"include\"");
    seen_content[i] = has(s, "INSIDE-X");
    free(s);
    pandoc_buffer_set(out, doc, len);
    return 0;
}

#define INC(path) "```{include=\"" path "\"}\nplaceholder\n```\n\n"
/* a failure's message in the log, up to its reason */
#define MSG(path) "\"message\": \"panclude: cannot include \\\"" path "\\\" in standard input: "
#define DIV(path) "::: {include=\"" path "\"}\nplaceholder\n:::\n\n"

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    pandoc_result *r;
    make_dir("pcl");
    make_dir("pcl/in");
    write_file("pcl/secret.txt", "CANARY-SECRET\n");
    write_file("pcl/in/x.txt", "INSIDE-X\n");
    write_file("pcl/in/doc.md", INC("x.txt") INC("../secret.txt"));
    write_file("pcl/in/part.tex", "\\input{pcl/secret.txt}\n\nINSIDE-TEX\n");
    write_file("pcl/in/bad.json", "{\"CANARY-JSON\": [\n");
    char cwd[2048], abs_doc[2600];
    if (!get_cwd(cwd, sizeof cwd)) return 1;
    for (char *p = cwd; *p; p++) if (*p == '\\') *p = '/';
    snprintf(abs_doc, sizeof abs_doc, INC("%s/pcl/secret.txt"), cwd);
#ifndef _WIN32
    int linked = symlink("../secret.txt", "pcl/in/link.txt") == 0 && symlink("..", "pcl/in/up") == 0;
    check(linked, "(the symbolic links made)");
#endif

    /* "panclude" with the input given: its root is the working directory,
     * and the input is "standard input" (not the temporary file holding it) */
    r = convert("{\"to\": \"plain\", \"filters\": [\"panclude\"]}", INC("pcl/in/x.txt") INC("pcl/missing.txt"));
    show(r);
    check(r && r->status == 0 && has(r->output, "INSIDE-X"), "\"panclude\": the file's text, from the working directory");
    check(r && has(r->log, "\"type\": \"ScriptingWarning\"")
          && has(r->log, "panclude: cannot include \\\"pcl/missing.txt\\\" in standard input: not found"),
          "a failure is a ScriptingWarning in the log, naming standard input");
    pandoc_result_free(r);
    r = convert("{\"to\": \"plain\", \"filters\": [{\"type\": \"panclude\"}]}", INC("pcl/in/x.txt"));
    check(r && r->status == 0 && has(r->output, "INSIDE-X"), "{\"type\": \"panclude\"}: the same");
    pandoc_result_free(r);

    /* the main document's directory, as its first input file */
    r = convert("{\"to\": \"plain\", \"input-files\": [\"pcl/in/doc.md\"], \"filters\": [\"panclude\"]}", NULL);
    show(r);
    check(r && r->status == 0 && has(r->output, "INSIDE-X") && clean(r)
          && has(r->log, "cannot include \\\"../secret.txt\\\" in pcl/in/doc.md: outside the roots"),
          "the main document's directory is the root: .. leaving it is outside");
    pandoc_result_free(r);

    /* the input given, with the file it stands for ("input-name", 1.19) */
    r = convert("{\"to\": \"plain\", \"input-name\": \"pcl/in/none.md\", \"filters\": [\"panclude\"]}",
                INC("x.txt") INC("../secret.txt"));
    show(r);
    check(r && r->status == 0 && has(r->output, "INSIDE-X") && clean(r)
          && has(r->log, "cannot include \\\"../secret.txt\\\" in pcl/in/none.md: outside the roots"),
          "\"input-name\": its directory is the root, though no such file is there");
    pandoc_result_free(r);
    write_file("pcl/name.lua", "function Pandoc(d)\n  return pandoc.Pandoc({pandoc.Para({pandoc.Str(\n"
               "    #PANDOC_STATE.input_files .. ':' .. PANDOC_STATE.input_files[1])})})\nend\n");
    r = convert("{\"to\": \"plain\", \"input-name\": \"pcl/in/none.md\", \"filters\": [\"pcl/name.lua\"]}", "x");
    show(r);
    check(r && r->status == 0 && has(r->output, "1:pcl/in/none.md"), "\"input-name\": a Lua filter's PANDOC_STATE.input_files");
    pandoc_result_free(r);
    r = convert("{\"to\": \"plain\", \"filters\": [\"pcl/name.lua\"]}", "x");
    check(r && r->status == 0 && has(r->output, "1:-"), "... without it: -");
    pandoc_result_free(r);
    r = convert("{\"to\": \"plain\", \"untrusted\": true, \"input-name\": \"pcl/in/none.md\", \"filters\": [\"panclude\"]}",
                INC("x.txt"));
    check(r && r->status == 0 && !has(r->output, "INSIDE-X") && has(r->log, "in pcl/in/none.md: there are no roots"),
          "\"input-name\" from untrusted options opens no root");
    pandoc_result_free(r);
    r = convert("{\"to\": \"plain\", \"input-files\": [\"pcl/in/doc.md\"], \"input-name\": \"a.md\"}", NULL);
    check(option_error(r, "\"input-name\" names the input given"), "\"input-name\" without input");

    /* roots given: nothing outside them, however it is named */
    {
        char doc[8192];
        snprintf(doc, sizeof doc, "%s%s%s%s%s%s%s%s", INC("pcl/in/x.txt"), INC("pcl/secret.txt"),
                 INC("pcl/in/../secret.txt"), abs_doc, INC("pcl/in/up/secret.txt"), INC("pcl/in/link.txt"),
                 DIV("pcl/in/part.tex"), DIV("pcl/in/bad.json"));
        r = convert("{\"to\": \"plain\", \"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl/in\"]}]}", doc);
        show(r);
        check(r && r->status == 0 && has(r->output, "INSIDE-X"), "roots given: inside, read");
        check(clean(r), "roots given: nothing outside read (a path, .., an absolute path, links), nor shown");
        check(has(r ? r->log : NULL, "\\\"pcl/secret.txt\\\" in standard input: outside the roots")
              && has(r->log, "\\\"pcl/in/../secret.txt\\\" in standard input: outside the roots")
              && has(r->log, "/pcl/secret.txt\\\" in standard input: outside the roots"),
              "roots given: outside the roots, as written");
#ifndef _WIN32
        check(has(r ? r->log : NULL, "\\\"pcl/in/up/secret.txt\\\" in standard input: a symbolic link leads outside the roots")
              && has(r->log, "\\\"pcl/in/link.txt\\\" in standard input: a symbolic link leads outside the roots"),
              "roots given: a symbolic link leading out of them");
#endif
        check(r && has(r->output, "INSIDE-TEX") && has(r->log, "Could not load include file"),
              "an included file's own includes (LaTeX's \\input) read nothing");
        check(has(r ? r->log : NULL, "\\\"pcl/in/bad.json\\\" in standard input: pandoc cannot read it as \\\"json\\\""),
              "a file that doesn't parse: the message doesn't quote it");
        pandoc_result_free(r);
    }

    /* options: the entries' errors */
    struct { const char *what, *opts, *error; } bad[] = {
        {"roots not a list", "{\"filters\": [{\"type\": \"panclude\", \"roots\": \"pcl/in\"}]}",
         "panclude: \"roots\" is a list of directories"},
        {"roots not strings", "{\"filters\": [{\"type\": \"panclude\", \"roots\": [1]}]}",
         "panclude: \"roots\" is a list of directories"},
        {"an unknown field", "{\"filters\": [{\"type\": \"panclude\", \"root\": [\"pcl/in\"]}]}",
         "panclude: unknown field \"root\""},
        {"a root that doesn't exist (also with nothing to include)",
         "{\"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl/in\", \"pcl/no-such\"]}]}",
         "panclude: the root \"pcl/no-such\" is not a directory"},
        {"a root that is a file", "{\"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl/secret.txt\"]}]}",
         "is not a directory"},
        {"an empty root", "{\"filters\": [{\"type\": \"panclude\", \"roots\": [\"\"]}]}", "is not a directory"},
        {"\"panclude-roots\" in trusted options", "{\"filters\": [\"panclude\"], \"panclude-roots\": [\"pcl/in\"]}",
         "\"panclude-roots\" is the host's"},
    };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        r = convert(bad[i].opts, "nothing to include");
        if (!option_error(r, bad[i].error)) show(r);
        char what[256];
        snprintf(what, sizeof what, "an option error: %s", bad[i].what);
        check(option_error(r, bad[i].error), what);
        pandoc_result_free(r);
    }

    /* pandoc's sandbox: no roots unless named */
    r = convert("{\"to\": \"plain\", \"sandbox\": true, \"filters\": [\"panclude\"]}", INC("pcl/in/x.txt"));
    check(r && r->status == 0 && !has(r->output, "INSIDE-X")
          && has(r->log, "there are no roots, so no file is included"),
          "sandbox: \"panclude\" has no roots, reads nothing");
    pandoc_result_free(r);
    r = convert("{\"to\": \"plain\", \"sandbox\": true, \"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl/in\"]}]}",
                INC("pcl/in/x.txt") INC("pcl/secret.txt"));
    check(r && r->status == 0 && has(r->output, "INSIDE-X") && clean(r), "sandbox: roots named are read, only they");
    pandoc_result_free(r);

    /* untrusted options: the step by name, with the host's roots only */
    r = convert("{\"to\": \"plain\", \"untrusted\": true, \"filters\": [\"panclude\"]}", INC("pcl/in/x.txt"));
    show(r);
    check(r && r->status == 0 && !has(r->output, "INSIDE-X")
          && has(r->log, "there are no roots, so no file is included"),
          "untrusted: without the host's roots, nothing read");
    pandoc_result_free(r);
    r = convert("{\"to\": \"plain\", \"untrusted\": {\"panclude-roots\": [\"pcl/in\"]}, \"filters\": [\"panclude\"]}",
                INC("pcl/in/x.txt") INC("pcl/secret.txt") INC("pcl/in/../secret.txt"));
    show(r);
    check(r && r->status == 0 && has(r->output, "INSIDE-X") && clean(r),
          "untrusted: the host's roots read, nothing outside them");
    pandoc_result_free(r);
    r = convert("{\"to\": \"plain\", \"untrusted\": {\"panclude-roots\": [\"pcl/in\"], \"cancel-token\": 0},"
                " \"filters\": [\"panclude\", \"citeproc\"]}", "x");
    check(r && (r->status == 0 || !has(r->error_message, "not allowed")),
          "untrusted: \"filters\" may name \"panclude\" and \"citeproc\"");
    pandoc_result_free(r);
    struct { const char *what, *opts, *error; } refused[] = {
        {"another filter beside it", "{\"untrusted\": true, \"filters\": [\"panclude\", \"x.lua\"]}",
         "not allowed for untrusted code: filters"},
        {"the step with roots of its own",
         "{\"untrusted\": true, \"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl\"]}]}",
         "not allowed for untrusted code: filters"},
        {"roots of the code's own", "{\"untrusted\": true, \"filters\": [\"panclude\"], \"panclude-roots\": [\"pcl\"]}",
         "not allowed for untrusted code: panclude-roots"},
        {"the host's roots not a list", "{\"untrusted\": {\"panclude-roots\": \"pcl\"}, \"filters\": [\"panclude\"]}",
         "\"panclude-roots\" is a list of directories"},
        {"the host's root not a directory",
         "{\"untrusted\": {\"panclude-roots\": [\"pcl/no-such\"]}, \"filters\": [\"panclude\"]}",
         "the root \"pcl/no-such\" is not a directory"},
    };
    for (size_t i = 0; i < sizeof refused / sizeof refused[0]; i++) {
        r = convert(refused[i].opts, "x");
        if (!option_error(r, refused[i].error)) show(r);
        char what[256];
        snprintf(what, sizeof what, "untrusted, refused: %s", refused[i].what);
        check(option_error(r, refused[i].error), what);
        pandoc_result_free(r);
    }
    {
        const char *rm = "{\"options\": {\"untrusted\": {\"panclude-roots\": [\"pcl\"]}}, \"inputs\": [\"x\"]}";
        r = pandoc_read_many(rm, strlen(rm));
        check(option_error(r, "is for pandoc_convert"), "untrusted: pandoc_read_many takes no \"panclude-roots\"");
        pandoc_result_free(r);
        const char *q = "{\"query\": \"version\", \"untrusted\": {\"panclude-roots\": [\"pcl\"]}}";
        r = pandoc_query(q, strlen(q));
        check(option_error(r, "a query takes no \"panclude-roots\""), "untrusted: a query takes no \"panclude-roots\"");
        pandoc_result_free(r);
    }

    /* its place among the filters: where it is put, not moved */
    {
        int ids[2] = {0, 1};
        pandoc_filter fs[] = {{spy, &ids[0]}, {spy, &ids[1]}};
        const char *o = "{\"to\": \"plain\", \"filters\": [{\"type\": \"callback\", \"index\": 0}, \"panclude\","
                        " {\"type\": \"callback\", \"index\": 1}]}";
        const char *in = INC("pcl/in/x.txt");
        r = pandoc_convert_filters(o, strlen(o), in, strlen(in), fs, 2);
        show(r);
        check(r && r->status == 0 && seen_include[0] && !seen_content[0],
              "a filter before the step sees the element as the reader made it");
        check(r && seen_content[1] && !seen_include[1], "a filter after the step sees the file's text");
        pandoc_result_free(r);
    }

    /* --fail-if-warnings: a failure fails the conversion */
    r = convert("{\"to\": \"plain\", \"fail-if-warnings\": true, \"filters\": [\"panclude\"]}", INC("pcl/missing.txt"));
    check(r && r->status != 0 && has(r->log, "pcl/missing.txt\\\" in standard input: not found"),
          "fail-if-warnings: an include that fails fails the conversion");
    pandoc_result_free(r);

    /* the command line: -F panclude, the step, also with a program of that
     * name in the working directory (not run); --sandbox: no roots */
    {
#ifndef _WIN32
        write_file("panclude", "#!/bin/sh\necho ran > pcl/ran\ncat\n");
        chmod("panclude", 0755);
#endif
        const char *args[] = {"-t", "plain", "-F", "panclude"};
        const char *in = INC("pcl/in/x.txt");
        r = pandoc_convert_args(4, args, in, strlen(in));
        show(r);
        check(r && r->status == 0 && has(r->output, "INSIDE-X"), "-F panclude: the step");
#ifndef _WIN32
        FILE *ran = fopen("pcl/ran", "rb");
        check(!ran, "-F panclude: not the program named panclude in the working directory");
        if (ran) fclose(ran);
        remove("pcl/ran");
        remove("panclude");
#endif
        pandoc_result_free(r);
        const char *sargs[] = {"-t", "plain", "--sandbox", "-F", "panclude"};
        r = pandoc_convert_args(5, sargs, in, strlen(in));
        check(r && r->status == 0 && !has(r->output, "INSIDE-X") && has(r->log, "there are no roots"),
              "--sandbox -F panclude: no roots");
        pandoc_result_free(r);
    }

    /* a file is read once in a conversion (1.17), and nothing of it is
     * kept for the next */
#ifndef _WIN32
    {
        /* a pipe's bytes are there for one reading: a second would find
         * an empty file (no heading, no line 3, no error in its bytes) */
        const char *part = "# ONCE-HEADING\n\nONCE-LINE\n";
        int keep = pipe_with("pcl/in/once.md", part, strlen(part));
        int keep_bad = pipe_with("pcl/in/once.bin", "\xff\n", 2);
        int named = symlink("once.md", "pcl/in/once-link.md") == 0;
        check(keep >= 0 && keep_bad >= 0 && named, "(the named pipes made)");
        const char *doc =
            "::: {include=\"pcl/in/once.md\"}\n:::\n\n"
            "::: {include=\"pcl/in/once.md\" shift-heading-level-by=1}\n:::\n\n"
            "::: {include=\"pcl/in/once.md\" format=\"commonmark\"}\n:::\n\n"
            "::: {include=\"pcl/in/once-link.md\"}\n:::\n\n"
            "![](#x){include=\"pcl/in/once.md\"}\n\n"
            "```{include=\"pcl/in/once.md\" startLine=1 endLine=1}\n```\n\n"
            "```{include=\"pcl/in/./once.md\" startLine=3}\n```\n\n"
            "```{include=\"pcl/in/once.bin\"}\n```\n\n"
            "::: {include=\"pcl/in/once.bin\"}\n:::\n";
        r = convert("{\"to\": \"html\", \"filters\": [\"panclude\"]}", doc);
        show(r);
        check(r && r->status == 0 && count(r->output, "ONCE-HEADING</h1>") == 4
              && count(r->output, "ONCE-HEADING</h2>") == 1 && count(r->output, "<p>ONCE-LINE</p>") == 5,
              "a file read once: every div and image including it has its content, each with its own shift");
        check(r && count(r->output, "<code># ONCE-HEADING</code>") == 1 && count(r->output, "<code>ONCE-LINE</code>") == 1,
              "a file read once: the code blocks have its lines too");
        check(r && count(r->log, MSG("pcl/in/once.bin") "not UTF-8\"") == 2 && count(r->log, "\"type\": \"ScriptingWarning\"") == 2,
              "a file that can't be read fails once, the same for each element, each with its warning");
        pandoc_result_free(r);
        if (keep >= 0) close(keep);
        if (keep_bad >= 0) close(keep_bad);
        remove("pcl/in/once-link.md");
        remove("pcl/in/once.md");
        remove("pcl/in/once.bin");
    }
#endif
    {
        /* parsed once for each format it is read as: the reader's warning
         * (a link reference defined twice) comes once a parse */
        write_file("pcl/in/twice.md", "[PARSED][a]\n\n[a]: one\n[a]: two\n");
        r = convert("{\"to\": \"plain\", \"filters\": [\"panclude\"]}",
                    "::: {include=\"pcl/in/twice.md\"}\n:::\n\n::: {include=\"pcl/in/twice.md\"}\n:::\n\n"
                    "![](#x){include=\"pcl/in/twice.md\"}\n");
        show(r);
        int parses = count(r ? r->log : NULL, "\"type\": \"DuplicateLinkReference\"");
        check(r && r->status == 0 && count(r->output, "PARSED") == 3 && parses == 1,
              "a file included three times as one format is parsed once");
        pandoc_result_free(r);
        r = convert("{\"to\": \"plain\", \"filters\": [\"panclude\"]}",
                    "::: {include=\"pcl/in/twice.md\"}\n:::\n\n::: {include=\"pcl/in/twice.md\" format=\"markdown-smart\"}\n:::\n\n"
                    "::: {include=\"pcl/in/twice.md\" format=\"markdown-smart\"}\n:::\n");
        parses = count(r ? r->log : NULL, "\"type\": \"DuplicateLinkReference\"");
        check(r && r->status == 0 && count(r->output, "PARSED") == 3 && parses == 2, "and once more for another format");
        pandoc_result_free(r);
        remove("pcl/in/twice.md");

        /* the next conversion reads the file again */
        write_file("pcl/in/again.txt", "AGAIN-ONE\n");
        r = convert("{\"to\": \"plain\", \"filters\": [\"panclude\"]}", INC("pcl/in/again.txt") DIV("pcl/in/again.txt"));
        int one = r && r->status == 0 && count(r->output, "AGAIN-ONE") == 2;
        pandoc_result_free(r);
        write_file("pcl/in/again.txt", "AGAIN-TWO\n");
        r = convert("{\"to\": \"plain\", \"filters\": [\"panclude\"]}", INC("pcl/in/again.txt") DIV("pcl/in/again.txt"));
        check(one && r && r->status == 0 && count(r->output, "AGAIN-TWO") == 2 && !has(r->output, "AGAIN-ONE"),
              "nothing is kept from one conversion to the next: a file changed between them is read again");
        pandoc_result_free(r);
        remove("pcl/in/again.txt");

        /* read once does not reach past the roots: a file read for one
         * element is not given to another naming it from outside them
         * (the roots are judged for each element, before what was read is
         * looked up) */
        r = convert("{\"to\": \"plain\", \"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl\"]},"
                    " {\"type\": \"panclude\", \"roots\": [\"pcl/in\"]}]}",
                    INC("pcl/secret.txt") INC("pcl/in/x.txt"));
        check(r && r->status == 0 && has(r->output, "CANARY-SECRET") && has(r->output, "INSIDE-X"),
              "(two entries, each with its roots: both files read)");
        pandoc_result_free(r);
        r = convert("{\"to\": \"plain\", \"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl/in\"]},"
                    " {\"type\": \"panclude\", \"roots\": [\"pcl/in\"]}]}",
                    INC("pcl/in/x.txt") INC("pcl/secret.txt") INC("pcl/in/x.txt") DIV("pcl/secret.txt"));
        check(r && r->status == 0 && clean(r) && count(r->output, "INSIDE-X") == 2
              && count(r->log, MSG("pcl/secret.txt") "outside the roots\"") == 4,
              "a file outside the roots is not read, among includes of files that are, in either entry");
        pandoc_result_free(r);
    }
#ifndef _WIN32
    {
        /* a file inside the roots read first, then the same name reached
         * through a link that leads outside: not what was read */
        write_file("pcl/in/same.txt", "INSIDE-SAME\n");
        make_dir("pcl/out");
        write_file("pcl/out/same.txt", "CANARY-SAME\n");
        int ok = symlink("../out", "pcl/in/outside") == 0;
        r = convert("{\"to\": \"plain\", \"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl/in\"]}]}",
                    INC("pcl/in/same.txt") INC("pcl/in/outside/same.txt") DIV("pcl/in/outside/same.txt") INC("pcl/in/same.txt"));
        show(r);
        check(ok && r && r->status == 0 && clean(r) && count(r->output, "INSIDE-SAME") == 2
              && count(r->log, MSG("pcl/in/outside/same.txt") "a symbolic link leads outside the roots\"") == 2,
              "a link leading outside the roots, among includes of a file inside: nothing read through it");
        pandoc_result_free(r);
        remove("pcl/in/outside");
        remove("pcl/out/same.txt");
        remove_dir("pcl/out");
        remove("pcl/in/same.txt");
    }
#endif

    /* what is included again is bounded: files that each include the next
     * twice (2^24 of the last) end, for an untrusted document too; one file
     * taken many times is stopped, as a document and as text; and a hundred
     * pieces of one large file are all taken */
    {
#define AGAIN "too much is included again"
        char name[64], text[256];
        for (int i = 0; i <= 24; i++) {
            snprintf(name, sizeof name, "pcl/in/d%d.md", i);
            snprintf(text, sizeof text, i == 24 ? "x\n" : DIV("d%d.md") DIV("d%d.md"), i + 1, i + 1);
            write_file(name, text);
        }
        const char *opts[] = {
            "{\"to\": \"html\", \"filters\": [{\"type\": \"panclude\", \"roots\": [\"pcl/in\"]}]}",
            "{\"to\": \"html\", \"filters\": [\"panclude\"], \"untrusted\": {\"panclude-roots\": [\"pcl/in\"]}}" };
        for (int i = 0; i < 2; i++) {
            r = convert(opts[i], DIV("pcl/in/d0.md"));
            show(r);
            check(r && r->status == 0 && r->output_len < 20000000 && has(r->log, AGAIN),
                  i ? "files that double are stopped, untrusted" : "files that double are stopped");
            pandoc_result_free(r);
        }
        for (int i = 0; i <= 24; i++) {
            snprintf(name, sizeof name, "pcl/in/d%d.md", i);
            remove(name);
        }
        size_t size = 200000;
        char *large = malloc(size + 1), *doc = malloc(400 * 80 + 1);
        for (size_t i = 0; i < size; i++) large[i] = "a *b* c d\n"[i % 10];
        large[size] = 0;
        write_file("pcl/in/large.md", large);
        const char *each[] = { DIV("pcl/in/large.md"), INC("pcl/in/large.md"),
            "```{include=\"pcl/in/large.md\" startLine=11 endLine=20}\n```\n\n" };
        for (int i = 0; i < 3; i++) {
            doc[0] = 0;
            for (int n = 0, at = 0; n < (i == 2 ? 100 : 200); n++) at += sprintf(doc + at, "%s", each[i]);
            r = convert(opts[0], doc);
            show(r);
            /* (a warning names its reason twice, its type once) */
            int refused = has(r ? r->log : NULL, AGAIN) ? count(r->log, "\"ScriptingWarning\"") : 0;
            check(r && r->status == 0 && (i == 2 ? refused == 0 : refused > 50 && refused < 200),
                  i == 2 ? "a hundred pieces of one file are all taken"
                  : i ? "one file many times is stopped, as text" : "one file many times is stopped, as a document");
            pandoc_result_free(r);
        }
        remove("pcl/in/large.md");
        free(large);
        free(doc);
    }

    /* an included notebook's media are in the conversion's media bag under
     * the names its reader gave them, which are left as they are (1.17):
     * --extract-media writes them, and the image names the file written */
    {
#define PNG_NAME "7e1d1baee823d5e715489481afbf20a8f1c06ba7.png"
        write_file("pcl/in/n.ipynb",
            "{\"cells\": [{\"cell_type\": \"code\", \"execution_count\": 1, \"metadata\": {}, \"source\": \"plot()\","
            " \"outputs\": [{\"output_type\": \"display_data\", \"metadata\": {}, \"data\": {\"image/png\":"
            " \"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgAAACAAAB4iG8MwAAAABJRU5ErkJggg==\"}}]},"
            " {\"cell_type\": \"markdown\", \"metadata\": {}, \"source\": \"![beside](pic.png)\"}],"
            " \"metadata\": {}, \"nbformat\": 4, \"nbformat_minor\": 5}\n");
        write_file("pcl/in/nb.md", DIV("n.ipynb"));
        r = convert("{\"to\": \"native\", \"filters\": [\"panclude\"], \"extract-media\": \"pcl/media\"}",
                    DIV("pcl/in/nb.md") DIV("pcl/in/n.ipynb"));
        show(r);
        check(r && r->status == 0 && count(r->output, "\"pcl/media/" PNG_NAME "\"") == 2 && !has(r->output, "in/" PNG_NAME),
              "an included notebook's output keeps the media bag's name, at each level and read again");
        check(r && count(r->output, "\"pcl/in/pic.png\"") == 2, "the picture beside the notebook is a file: its path is rewritten");
        check(exists("pcl/media/" PNG_NAME), "--extract-media writes the included notebook's output");
        pandoc_result_free(r);
        remove("pcl/media/" PNG_NAME);
        remove_dir("pcl/media");
        remove("pcl/in/nb.md");
        remove("pcl/in/n.ipynb");
    }

#ifndef _WIN32
    remove("pcl/in/link.txt");
    remove("pcl/in/up");
#endif
    remove("pcl/in/x.txt");
    remove("pcl/in/doc.md");
    remove("pcl/in/part.tex");
    remove("pcl/in/bad.json");
    remove("pcl/name.lua");
    remove("pcl/secret.txt");
    remove_dir("pcl/in");
    remove_dir("pcl");
    printf("%s\n", failures ? "FAILED" : "all passed");
    return failures ? 1 : 0;
}

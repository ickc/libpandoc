/* What filters and templates are told of the input and the output: the
 * caller's names, never the temporary files pandoc_convert holds them in.
 * Each case runs a callback filter, a JSON filter and a Lua filter in one
 * conversion. The JSON filter is this program: run as one (pandoc's
 * PANDOC_WRITER_OPTIONS in the environment, the format its argument), it
 * writes what it was told to names-told.json and passes the document on.
 * The expected values are pandoc 3.15's command's, "input-name" in place of
 * "-". Writes its files in the working directory and removes them.
 *
 *   cc test/names.c -Idist/include -Ldist/lib -lpandoc -o names && ./names
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libpandoc.h>

static int failures = 0;

static void check(int ok, const char *what, const char *detail)
{
    printf("%s: %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) {
        failures++;
        printf("  %s\n", detail);
    }
}

static void write_file(const char *name, const char *text)
{
    FILE *f = fopen(name, "wb");
    if (!f || fputs(text, f) < 0 || fclose(f) != 0) {
        perror(name);
        exit(1);
    }
}

/* the file's text, "" if there is none */
static void read_file(const char *name, char *text, size_t size)
{
    FILE *f = fopen(name, "rb");
    size_t n = 0;
    if (f) {
        n = fread(text, 1, size - 1, f);
        fclose(f);
    }
    text[n] = 0;
}

static int as_json_filter(const char *told)
{
    char buf[4096];
    size_t n;
    write_file("names-told.json", told);
    while ((n = fread(buf, 1, sizeof buf, stdin)) > 0)
        fwrite(buf, 1, n, stdout);
    return 0;
}

static char callback_told[65536];

static int callback(void *userdata, const char *doc, size_t doc_len,
                    const char *context, size_t context_len, pandoc_buffer *out)
{
    size_t n = context_len < sizeof callback_told - 1 ? context_len : sizeof callback_told - 1;
    (void)userdata;
    memcpy(callback_told, context, n);
    callback_told[n] = 0;
    pandoc_buffer_set(out, doc, doc_len);
    return 0;
}

static const char lua[] =
    "local function list(x)\n"
    "  if type(x) ~= 'table' then return tostring(x) end\n"
    "  local t = {}\n"
    "  for i, y in ipairs(x) do t[i] = tostring(y) end\n"
    "  return table.concat(t, ',')\n"
    "end\n"
    "function Pandoc()\n"
    "  local v = PANDOC_WRITER_OPTIONS.variables\n"
    "  return pandoc.Pandoc{pandoc.Plain{pandoc.Str(\n"
    "    'sourcefile=' .. list(v.sourcefile) .. ' outputfile=' .. tostring(v.outputfile)\n"
    "    .. ' output_file=' .. tostring(PANDOC_STATE.output_file)\n"
    "    .. ' input_files=' .. table.concat(PANDOC_STATE.input_files, ','))}}\n"
    "end\n";

/* no temporary file's name in it */
static int clean(const char *s)
{
    return !strstr(s, "stdout.out") && !strstr(s, "/stdin") && !strstr(s, "\\\\stdin");
}

static char filters[4096];

/* One case. `options`: its JSON fields, each with a comma after. The
 * variables as JSON (`sourcefile` an array's content), and what Lua says. */
static void names(const char *what, const char *options, const char *input,
                  const char *sourcefile, const char *outputfile, const char *lua_says,
                  const char *output_file)
{
    static char o[8192], told[65536], got[65536], detail[200000], source[512], output[512];
    pandoc_filter fs[] = {{callback, NULL}};
    pandoc_result *r;

    snprintf(o, sizeof o, "{%s\"to\": \"plain\", \"wrap\": \"none\", \"filters\": [%s]}", options, filters);
    snprintf(source, sizeof source, "\"sourcefile\":[%s]", sourcefile);
    snprintf(output, sizeof output, "\"outputfile\":\"%s\"", outputfile);
    callback_told[0] = 0;
    remove("names-told.json");
    r = pandoc_convert_filters(o, strlen(o), input, input ? strlen(input) : 0, fs, 1);
    if (output_file)
        read_file(output_file, got, sizeof got);
    else
        snprintf(got, sizeof got, "%.*s", (int)r->output_len, r->output);
    read_file("names-told.json", told, sizeof told);
    snprintf(detail, sizeof detail, "status %d %s\n  callback: %s\n  json: %s\n  lua: %s", r->status,
             r->status ? r->error_message : "", callback_told, told, got);
    check(r->status == 0 && strstr(callback_told, source) && strstr(callback_told, output) && clean(callback_told)
          && strstr(told, source) && strstr(told, output) && clean(told)
          && strncmp(got, lua_says, strlen(lua_says)) == 0 && strcspn(got, "\r\n") == strlen(lua_says),
          what, detail);
    pandoc_result_free(r);
    if (output_file)
        remove(output_file);
}

/* the writer's own, in a template, after the filters ran */
static void template(const char *what, const char *options, const char *input, const char *expected)
{
    static char o[8192], got[4096];
    pandoc_filter fs[] = {{callback, NULL}};
    pandoc_result *r;

    snprintf(o, sizeof o, "{%s\"to\": \"html\", \"standalone\": true, \"template\": \"names.tpl\", "
             "\"filters\": [%s]}", options, filters);
    r = pandoc_convert_filters(o, strlen(o), input, input ? strlen(input) : 0, fs, 1);
    snprintf(got, sizeof got, "%.*s", (int)r->output_len, r->output);
    got[strcspn(got, "\r\n")] = 0;
    check(r->status == 0 && strcmp(got, expected) == 0, what, r->status ? r->error_message : got);
    pandoc_result_free(r);
}

int main(int argc, char **argv)
{
    const char *told = getenv("PANDOC_WRITER_OPTIONS");
    const char *args[] = {"-f", "markdown", "-t", "plain", "--wrap=none", "-V", "sourcefile=mine",
                          "--lua-filter=names.lua"};
    char path[2048], *p;
    static char got[65536];
    pandoc_result *r;

    if (argc == 2 && told)
        return as_json_filter(told);

    snprintf(path, sizeof path, "%s", argv[0]);
    for (p = path; *p; p++)
        if (*p == '\\') *p = '/';
    snprintf(filters, sizeof filters,
             "{\"type\": \"callback\", \"index\": 0}, {\"type\": \"json\", \"path\": \"%s\"}, \"names.lua\"", path);
    write_file("names-a.md", "a\n");
    write_file("names.lua", lua);
    write_file("names.tpl", "S=$for(sourcefile)$$sourcefile$$sep$,$endfor$ O=$outputfile$\n");

    names("input given", "", "x", "\"-\"", "-",
          "sourcefile=- outputfile=- output_file=nil input_files=-", NULL);
    names("\"input-name\"", "\"input-name\": \"posts/a.md\", ", "x", "\"posts/a.md\"", "-",
          "sourcefile=posts/a.md outputfile=- output_file=nil input_files=posts/a.md", NULL);
    names("input-files", "\"input-files\": [\"names-a.md\"], ", NULL, "\"names-a.md\"", "-",
          "sourcefile=names-a.md outputfile=- output_file=nil input_files=names-a.md", NULL);
    names("input-files and input given", "\"input-files\": [\"names-a.md\", \"-\"], ", "x",
          "\"names-a.md\",\"-\"", "-",
          "sourcefile=names-a.md,- outputfile=- output_file=nil input_files=names-a.md,-", NULL);
    names("input-files and \"input-name\"",
          "\"input-files\": [\"names-a.md\", \"-\"], \"input-name\": \"posts/a.md\", ", "x",
          "\"names-a.md\",\"posts/a.md\"", "-",
          "sourcefile=names-a.md,posts/a.md outputfile=- output_file=nil input_files=names-a.md,posts/a.md", NULL);
    names("output-file", "\"output-file\": \"names-out.txt\", ", "x", "\"-\"", "names-out.txt",
          "sourcefile=- outputfile=names-out.txt output_file=names-out.txt input_files=-", "names-out.txt");
    names("output-file \"-\"", "\"output-file\": \"-\", ", "x", "\"-\"", "-",
          "sourcefile=- outputfile=- output_file=- input_files=-", NULL);
    names("the caller's variables",
          "\"input-files\": [\"names-a.md\"], \"variables\": {\"sourcefile\": \"mine\", \"outputfile\": \"theirs\"}, ",
          NULL, "\"mine\",\"names-a.md\"", "theirs",
          "sourcefile=mine,names-a.md outputfile=theirs output_file=nil input_files=names-a.md", NULL);
    names("the caller's sourcefile, input given", "\"variables\": {\"sourcefile\": \"mine\"}, ", "x",
          "\"mine\",\"-\"", "-", "sourcefile=mine,- outputfile=- output_file=nil input_files=-", NULL);

    r = pandoc_convert_args(8, args, "x", 1);
    snprintf(got, sizeof got, "%.*s", (int)r->output_len, r->output);
    got[strcspn(got, "\r\n")] = 0;
    check(r->status == 0
          && strcmp(got, "sourcefile=mine,- outputfile=- output_file=nil input_files=-") == 0,
          "the arguments", r->status ? r->error_message : got);
    pandoc_result_free(r);

    template("template: input-files", "\"input-files\": [\"names-a.md\"], ", NULL, "S=names-a.md O=-");
    template("template: output-file \"-\"", "\"input-files\": [\"names-a.md\"], \"output-file\": \"-\", ",
             NULL, "S=names-a.md O=-");
    template("template: the caller's variables",
             "\"input-files\": [\"names-a.md\"], \"variables\": {\"outputfile\": \"theirs\"}, ",
             NULL, "S=names-a.md O=theirs");

    remove("names-a.md");
    remove("names.lua");
    remove("names.tpl");
    remove("names-told.json");
    printf(failures ? "%d failed\n" : "all passed\n", failures);
    return failures != 0;
}

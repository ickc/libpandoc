"""panclude's two implementations on random documents: its Lua filter and
the step built into libpandoc, run by the same pandoc, must give the same
document and the same warnings.

    python3 test/panclude-compare.py COMMAND PANCLUDE [COUNT [SEED]]

COMMAND is test/command.c's program, PANCLUDE a checkout of panclude. The
fixed cases are test/panclude.mjs's; this looks for the combinations nobody
wrote down. Left out: what SPEC.md lets differ (the roots, which only the
built-in has: a document that reaches outside them is not compared; a
format's own includes, such as LaTeX's \\input; symbolic links). A document
that differs is kept, with both results, in the folder named at the end.
"""
import collections
import concurrent.futures
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile

command, checkout = (os.path.abspath(p) for p in sys.argv[1:3])
count = int(sys.argv[3]) if len(sys.argv) > 3 else 2000
first = int(sys.argv[4]) if len(sys.argv) > 4 else 1
work = tempfile.mkdtemp(prefix="panclude-compare-")

# None: a random document
FILES = {
    "main/a.md": "# A\n\nText ![x](img.png) [l](b.md#x) <i>r</i>[^1]\n\n[^1]: note ![n](./n.png)\n",
    "main/sub/b.md": None,
    "main/sub/deep/c.md": None,
    "other/d.md": None,
    "main/t.txt": "one\n  two\n\tthree\n\n    four\nfive",
    "main/crlf.txt": "\ufeffa\r\nb\rc\r\n",
    "main/empty.md": "",
    "main/nl.txt": "\n",
    "main/e.rst": "Title\n=====\n\n.. image:: r.png\n",
    "main/f.org": "* H\n[[file:o.png]]\n",
    "main/g.html": "<h2>g</h2><p><img src='h.png'><a href='../q'>q</a></p>",
    "main/h.tex": "\\section{S}\n\\includegraphics{t.png}\n",
    "main/sp ace.md": "spaced ![s](s p.png)\n",
    "main/é.md": "accent\n",
    "main/k.csv": "a,b\n1,2\n",
    "main/tabs.md": "```\n\tone\né\ttwo\t\tx\n```\n\n`a\tb` $x\ty$\n\nab\tcd\n---\t---\na\tb\n\n-\tc\n\n\t\td",
    "main/tabs.tsv": "a\tb\n1\t2\n",
    "main/bad.json": "{",
}
PATHS = """a.md a.md b.md sub/b.md ./sub/b.md sub/./b.md sub/../a.md sub/deep/c.md
    deep/c.md ../a.md ../sub/b.md ../../other/d.md ../other/d.md t.txt crlf.txt empty.md
    nl.txt tabs.md tabs.md tabs.tsv e.rst f.org g.html h.tex é.md k.csv bad.json none.md sub sub/ a.md/ a.md/. .
    http://x/y.md file:a.md c:x raw.bin doc.md ~/a.md *.md""".split() + ["", "sp ace.md"]
NUMBERS = """1 2 3 07 0 -1 -2 5 99 x 1.0 0x2 +1 000000001 999999999 -999999999 1234567890
    9223372036854775807""".split() + ["", " 1"]
FORMATS = """markdown org gfm html native json nope markdown-smart markdown+nope
    commonmark_x rst csv man t2t tsv docx""".split() + [""]
CODE = "startLine endLine start-line end-line dedent startFrom raw format".split()
DIV = "format shift-heading-level-by startLine raw".split()


def attributes(r, names):
    out = [("include", r.choice(PATHS))]
    if r.random() < 0.1:
        out.append(("include", r.choice(["a.md", "t.txt"])))
    for name in names:
        if r.random() < 0.22:
            values = {"raw": ["latex", "html", "", "x+y"], "format": FORMATS}.get(name, NUMBERS)
            out += [(name, r.choice(values)) for _ in range(1 + (r.random() < 0.1))]
    r.shuffle(out)
    return " ".join(f'{k}="{v}"' for k, v in out)


def indented(text, mark):
    return "\n".join(mark + line if line else line for line in text.split("\n"))


def block(r, depth=0):
    kind = r.random()
    if kind < 0.3:
        own = r.choice(["", "own\n", "own\n\n", "---\na: b\n---\n"])
        return f"``` {{{r.choice(['', '#i ', '.x ', '.numberLines '])}{attributes(r, CODE)}}}\n{own}```"
    if kind < 0.55:
        own = "\n\n".join(block(r, depth + 1) for _ in range(r.randint(0, 2))) if depth < 2 else ""
        fence = ":" * (8 - 2 * depth)
        return f"{fence} {{{r.choice(['', '#d ', '.c '])}{attributes(r, DIV)}}}\n{own}\n{fence}"
    if kind < 0.67:
        alt = r.choice(["", "cap", "c^[n ![z](z.png)]"])
        target = r.choice(["#f", "p.png", "/abs.png", ""])
        return f"![{alt}]({target}){{{attributes(r, DIV)}}}{r.choice(['', chr(92), ' tail'])}"
    if kind < 0.75 and depth < 2:
        return "- " + indented(block(r, depth + 1), "  ")[2:]
    if kind < 0.8 and depth < 2:
        return indented(block(r, depth + 1), "> ")
    if kind < 0.84:
        return '[s]{include="a.md"} `c`{include="a.md"}\n\n# h {include="a.md"}'
    return r.choice(["text ![i](img/x.png) [l](../y.md) [m](m:x) ![](?q) ![](\\\\z) ![](c:d)",
                     "# Head", "###### Deep", "note^[![q](q.png)]", "<div>raw</div>"])


def document(r):
    return "\n\n".join(block(r) for _ in range(r.randint(1, 4))) + "\n"


def run(r, top, text, builtin, cwd, name, fmt):
    log = f"{top}/{'builtin' if builtin else 'lua'}.log"
    env = {**os.environ, "PANDOC_INPUT_FORMAT": fmt}
    args = [] if builtin else ["-L", os.path.join(checkout, "panclude.lua")]
    if builtin:
        env["LIBPANDOC_TEST_FILTERS"] = json.dumps([{"type": "panclude", "roots": [top]}])
    args += ["-f", fmt, "-s", "-t", "native", f"--log={log}", f"--tab-stop={[2, 4, 8][len(text) % 3]}"] + ([] if name == "-" else [name])
    p = subprocess.run([command, *args], cwd=f"{top}/{cwd}", env=env, timeout=60, capture_output=True,
                       input=text.encode() if name == "-" else b"")
    messages = []
    if os.path.exists(log):
        with open(log, encoding="utf-8") as f:
            messages = [m.get("message") if m["type"] == "ScriptingWarning" else m.get("pretty")
                        for m in json.load(f)]
    return [p.returncode, p.stdout.decode(), messages, p.stderr.decode() if p.returncode else ""]


def compare(seed):
    r = random.Random(seed)
    top = os.path.realpath(tempfile.mkdtemp(dir=work))
    for name, text in FILES.items():
        os.makedirs(os.path.dirname(f"{top}/{name}"), exist_ok=True)
        with open(f"{top}/{name}", "w", newline="", encoding="utf-8") as f:
            f.write(document(r) if text is None else text)
    with open(f"{top}/main/raw.bin", "wb") as f:
        f.write(b"\xff\xfe\x00")
    text = document(r)
    if r.random() < 0.2:
        text = f"---\nabstract: |\n{indented(block(r, 1), '  ')}\n---\n\n{text}"
    with open(f"{top}/main/doc.md", "w", encoding="utf-8") as f:
        f.write(text)
    where = r.choice([("main", "doc.md"), (".", "main/doc.md"), ("other", "../main/doc.md"),
                      ("main", "-"), (".", f"{top}/main/doc.md")])
    fmt = r.choice(["markdown", "markdown", "markdown-smart", "commonmark_x", "gfm",
                    "markdown+hard_line_breaks"])
    lua, builtin = (run(r, top, text, b, *where, fmt) for b in (False, True))
    if any("outside the roots" in (m or "") for m in builtin[2]):
        result = "outside the roots"
    else:
        result = "same" if lua == builtin else "DIFFERENT"
    if result == "DIFFERENT":
        with open(f"{top}/results.json", "w", encoding="utf-8") as f:
            json.dump({"seed": seed, "where": where, "format": fmt, "lua": lua, "builtin": builtin}, f, indent=1)
        print(f"seed {seed}: {top}/results.json")
    else:
        shutil.rmtree(top)
    return result, len(builtin[2])


with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
    results = list(pool.map(compare, range(first, first + count)))
totals = collections.Counter(result for result, _ in results)
print(dict(totals), "with", sum(n for _, n in results), "warnings")
if totals["DIFFERENT"]:
    sys.exit(f"kept in {work}")
shutil.rmtree(work)
# (a generator that stopped reaching the step would pass by comparing nothing)
if totals["same"] < count / 2:
    sys.exit("too few documents compared")

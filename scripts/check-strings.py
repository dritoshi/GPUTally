#!/usr/bin/env python3
"""画面に出す文字が、すべて英語に訳せる状態かを調べる。

使い方: check-strings.py <コンパイラが書き出した .stringsdata のフォルダー>
- 日本語の文字列が、訳す対象（String(localized:) や Text など）になっているか
- 英語の訳がそろっていて、使われなくなった訳が残っていないか
- 訳に入る値（%@ など）の数と型が、元の文字列と合っているか
"""
import glob, json, os, re, subprocess, sys

ENGLISH = "Resources/en.lproj/Localizable.strings"
JAPANESE = re.compile(r"[\u3040-\u30ff\u4e00-\u9fff（）・。]")
VALUE = re.compile(r"%(?:(\d+)\$)?((?:\.\d+)?(?:@|l*[dufg]))")


def literals(src):
    """コメント以外の文字列を (開始位置, 中身) で返す。\\( ) の中の文字列は、別の文字列として数える。"""
    found = []

    def string(i):
        start, quote = i, '"""' if src.startswith('"""', i) else '"'
        i, text = i + len(quote), ""
        while not src.startswith(quote, i):
            if src.startswith("\\(", i):
                i, depth = i + 2, 1
                while depth:
                    if src[i] == '"':
                        i = string(i)
                        continue
                    depth += {"(": 1, ")": -1}.get(src[i], 0)
                    i += 1
            elif src[i] == "\\":
                i += 2
            else:
                text += src[i]
                i += 1
        found.append((start, text))
        return i + len(quote)

    i = 0
    while i < len(src):
        if src.startswith("//", i):
            i = (src.find("\n", i) + 1) or len(src)
        elif src.startswith('#"', i):
            i = src.index('"#', i + 2) + 2
        else:
            i = string(i) if src[i] == '"' else i + 1
    return found


def values(text):
    """入る値を、順番 → 型 で返す。"""
    found = VALUE.findall(text.replace("%%", ""))
    return {int(n or i): kind for i, (n, kind) in enumerate(found, 1)}


problems, keys, places = [], set(), set()
for path in glob.glob(sys.argv[1] + "/*.stringsdata"):
    data = json.load(open(path, encoding="utf-8"))
    if "/Sources/" not in data["source"] or not os.path.exists(data["source"]):
        continue
    name = data["source"].split("/Sources/")[-1]
    for entry in data.get("tables", {}).get("Localizable", []):
        keys.add(entry["key"])
        places.add((name, entry["location"]["startingLine"], entry["location"]["startingColumn"]))
if not keys:
    sys.exit("訳す文字列の一覧がありません: " + sys.argv[1])

for path in sorted(glob.glob("Sources/*/*.swift")):
    src, name = open(path, encoding="utf-8").read(), path.split("/", 1)[1]
    for start, text in literals(src):
        text = "\n".join(line for line in text.split("\n") if not line.lstrip().startswith("#"))
        head = src.rfind("\n", 0, start) + 1
        line, column = src.count("\n", 0, start) + 1, len(src[head:start].encode()) + 1
        if JAPANESE.search(text) and (name, line, column) not in places and "// 訳さない" not in src[head:].split("\n", 1)[0]:
            problems.append(f"{path}:{line}: 訳す対象になっていません: {text!r}")

english = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", ENGLISH]))
needed = {k for k in keys if JAPANESE.search(k)}
problems += [f"英語の訳がありません: {k!r}" for k in sorted(needed - english.keys())]
problems += [f"使われていない訳です: {k!r}" for k in sorted(english.keys() - keys)]
problems += [f"入る値が合っていません: {k!r} → {v!r}" for k, v in english.items() if values(k) != values(v)]
problems += [f"訳に日本語が残っています: {k!r} → {v!r}" for k, v in english.items() if JAPANESE.search(v)]
lines = [m[1] for m in re.finditer(r'^("(?:[^"\\]|\\.)*") = ', open(ENGLISH, encoding="utf-8").read(), re.M)]
problems += [f"訳が重なっています: {k}" for k in sorted({k for k in lines if lines.count(k) > 1})]
print("\n".join(problems) or f"訳はそろっています（{len(english)}件）")
sys.exit(bool(problems))

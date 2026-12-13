"""Check Rust index coverage or find a declaration, test or CLI case by name."""
import argparse
import collections
import functools
import json
from pathlib import Path
import re
import subprocess

INDEX = Path(__file__).resolve().parents[1]
ROOT = INDEX.parents[1]
META = INDEX / ".semantic-index"
REV = "8bbae0de60278b6d6d04f7ed143f19548d0dbe63"
CORE = ["crates", "consumers", "tools/catalog-export"]
SUPPORT = ["Cargo.toml", "Cargo.lock", "Justfile", "rust-toolchain.toml",
           "README.md", "SECURITY.md", "THIRD_PARTY_NOTICES.md",
           ".github/workflows", ".pre-commit-config.yaml", "third_party/pi-rust"]
CASES = "crates/agent-cli/tests/fixtures/cli/cases.json"
REF = re.compile(r"([\w./+-]+):L(\d+)(?:-L?(\d+))?")
LINK = re.compile(r"\]\(([^)#?]+)(?:#[^)]*)?\)")


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).splitlines()


@functools.lru_cache(None)
def lines(path):
    return (ROOT / path).read_text().splitlines()


def inventory(paths):
    for path in paths:
        if path == CASES:
            for i, line in enumerate(lines(path), 1):
                if line.startswith('    "name":'):
                    yield "case", json.loads(line.split(":", 1)[1].rstrip(",")), path, i
        if not path.endswith(".rs"):
            continue
        test = False
        for i, line in enumerate(lines(path), 1):
            if re.match(r"\s*#\[(?:tokio::)?test\]", line):
                test = True
            match = re.match(r"\s*pub (?:async )?(fn|struct|enum|const|mod|type|trait|static|use) (.+)", line)
            if match:
                yield match[1], match[2].partition("(")[0].strip(" {;"), path, i
            if test and (match := re.match(r"\s*(?:async )?fn (\w+)\(", line)):
                yield "test", match[1], path, i
                test = False
    in_flags = False
    for i, line in enumerate(lines("crates/agent-cli/src/help.txt"), 1):
        if line == "Flags:":
            in_flags = True
        if in_flags and (match := re.match(r"\s*(?:-\w, )?(--[\w-]+)", line)):
            yield "flag", match[1], "crates/agent-cli/src/help.txt", i


def check(paths, items):
    problems = []
    changed = git("diff", "--name-only", REV, "--", *CORE, *SUPPORT)
    changed += git("ls-files", "--others", "--exclude-standard", "--", *CORE, *SUPPORT)
    problems.extend(f"Review change since {REV[:7]} in {p}" for p in changed)
    pages = {p.relative_to(INDEX).as_posix(): p.read_text() for p in INDEX.rglob("*.md")}
    links = collections.defaultdict(set)
    cited = collections.defaultdict(set)
    total = 0
    for page, body in pages.items():
        for target in LINK.findall(body):
            if "://" in target or not target.endswith(".md"):
                continue
            linked = (INDEX / page).parent.joinpath(target).resolve()
            if not linked.is_relative_to(INDEX):
                if not linked.is_relative_to(ROOT) or not linked.is_file():
                    problems.append(f"{page} missing external page {target}")
                continue
            dest = linked.relative_to(INDEX).as_posix()
            if dest not in pages:
                problems.append(f"{page} missing link target {dest}")
            links[page].add(dest)
        for source, start, end in REF.findall(body):
            total += 1
            if not (ROOT / source).is_file() or not 1 <= int(start) <= int(end or start) <= len(lines(source)):
                problems.append(f"{page} invalid citation {source}:{start}-{end}")
            elif page.startswith("sources/"):
                cited[source].add(page)
    for source in sorted(set(paths + git("ls-files", "--", *SUPPORT[:-1])) - cited.keys()):
        problems.append(f"Missing source {source}")
    leaf_words = set(re.findall(r"\w+", "\n".join(
        body for page, body in pages.items() if page.startswith("sources/")
    )))
    for kind, name, source, _ in items:
        if kind == "flag" and name not in pages["topics.md"]:
            problems.append(f"Missing CLI flag in feature list {name}")
        if source.startswith("crates/agent-harness/src/") and kind in {"struct", "enum", "const", "fn", "mod"}:
            symbol = name.split("<")[0].split(":")[0].strip()
            if symbol not in leaf_words:
                problems.append(f"Missing declaration name {symbol} from {source}")
    seen, todo = set(), ["README.md"]
    while todo:
        page = todo.pop()
        if page not in seen:
            seen.add(page)
            todo.extend(links[page])
    problems.extend(f"Unreachable {p}" for p in sorted(pages.keys() - seen))
    queries = [json.loads(line) for line in (META / "evals.jsonl").read_text().splitlines()]
    for q in queries:
        route = "README.md"
        for step in q["expected_routes"]:
            if step not in links[route]:
                problems.append(f"{q['id']} no link from {route} to {step}")
            route = step
        for leaf in q["expected_citations"]:
            if leaf not in links[route] or not REF.search(pages.get(leaf, "")):
                problems.append(f"{q['id']} missing linked evidence in {leaf}")
            for term in q.get("anchors", {}).get(leaf, []):
                if term.lower() not in pages.get(leaf, "").lower():
                    problems.append(f"{q['id']} missing {term!r} in {leaf}")
    cases = json.loads((ROOT / CASES).read_text())
    if [name for kind, name, *_ in items if kind == "case"] != [c["name"] for c in cases]:
        problems.append("CLI case extraction differs from fixture")
    print(f"{len(set(paths) & cited.keys())}/{len(paths)} application files cited, "
          f"{len(cited)} distinct leaf sources, {total} line references, "
          f"{len(seen)} pages reached, {len(queries)} query paths checked")
    print(dict(collections.Counter(item[0] for item in items)))
    if problems:
        raise SystemExit("\n".join(problems))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--find", metavar="REGEX", help="list matching lexical bookmarks")
    args = parser.parse_args()
    files = git("ls-files", "--", *CORE)
    inventory_items = list(inventory(files))
    if args.find is None:
        check(files, inventory_items)
    else:
        pattern = re.compile(args.find, re.I)
        for kind, name, source, number in inventory_items:
            if pattern.search(f"{kind} {name} {source}"):
                print(f"{source}:L{number}\t{kind}\t{name}")

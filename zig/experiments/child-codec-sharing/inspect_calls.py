"""Verify static workspace dispatch and count Employee bodies on x86-64 Linux."""
from collections import Counter
import itertools
import pathlib
import re
import subprocess
import tempfile

# Verify that a missing operation fails at the actual call in the visitor.
here = pathlib.Path(__file__).parent
bad = subprocess.run(
    ["zig", "test", "reject.zig", "-fno-emit-bin", "-freference-trace=0"],
    cwd=here, capture_output=True, text=True,
)
errors = [line for line in bad.stderr.splitlines() if "error:" in line]
expected = {"resolve": "Incomplete", "read": "Observer"}
seen = set()
for line in errors:
    match = re.search(r"codec.zig:\d+:\d+: error: no field or member function named '([a-z]+)' in '([^']+)'", line)
    if not match or expected.get(match[1]) != match[2].split(".")[-1]:
        raise SystemExit(bad.stderr)
    seen.add(match[1])
if not bad.returncode or seen != expected.keys():
    raise SystemExit(f"Expected missing resolve and read diagnostics, got {bad.stderr}")
print("Zig rejected both incomplete workspaces at the expected calls.")

with tempfile.TemporaryDirectory() as folder:
    obj = pathlib.Path(folder) / "probe.o"
    subprocess.run([
        "zig", "build-obj", "-OReleaseFast", "-fllvm", "--dep", "fixtures",
        "-Mroot=probe.zig", "-Mfixtures=../fixtures/root.zig", f"-femit-bin={obj}",
    ], cwd=here, check=True)
    symbols = subprocess.check_output(["nm", "-S", "--defined-only", obj], text=True)
    assembly = subprocess.check_output(
        ["objdump", "-drw", "--no-show-raw-insn", obj], text=True
    )

    # Even a statically selected ArrayList uses the caller's std.mem.Allocator
    # when it grows. Check every indirect transfer against the inlined source.
    indirect = Counter()
    for pc in re.findall(r"^\s*([0-9a-f]+):\s+(?:callq?|jmpq?)\s+\*", assembly, re.M):
        trace = subprocess.check_output(["addr2line", "-fie", obj, pc], text=True)
        fn = trace.splitlines()[0]
        if fn not in ("mem.Allocator.rawRemap", "mem.Allocator.rawAlloc", "mem.Allocator.rawFree") or (
            "ensureTotalCapacityPrecise" not in trace or "workspace.Expandable" not in trace
        ):
            raise SystemExit(f"Unexpected indirect transfer at {pc}:\n{trace}")
        indirect[fn] += 1
    print("Indirect sites (ArrayList growth only):", dict(indirect))

addresses = {}
employees = {}
for line in symbols.splitlines():
    parts = line.split(maxsplit=3)
    if len(parts) == 4 and parts[2] in ("T", "t"):
        address, size, _, name = parts
        addresses[name] = int(address, 16)
        if name.startswith("codec.Codec(types.Employee).visit"):
            employees[addresses[name]] = int(size, 16)

edges = {}
for line in assembly.splitlines():
    if label := re.match(r"^([0-9a-f]+) <", line):
        calls = edges.setdefault(int(label[1], 16), [])
    # Skip local branches and unlinked library relocations.
    if target := re.search(r"\b(?:call|jmp)\s+([0-9a-f]+) <[^+]+>$", line):
        calls.append(int(target[1], 16))


def targets(address):
    if address in employees:
        return [address]
    return [dest for child in edges[address] for dest in targets(child)]


# Check actual call sites, including both chair and member in Committee.
for mode in ("projected", "parent_layout"):
    for phase in ("measure", "construct"):
        groups = {}
        for root, width, placement, policy in itertools.product(
            ("company", "committee", "employee"), ("u16", "u32"),
            ("frame", "suffix"), ("fixed", "expandable")
        ):
            name = f"{mode}_{root}_{width}_{placement}_{policy}_{phase}"
            found = targets(addresses[name])
            if len(found) != (2 if root == "committee" else 1) or len(set(found)) != 1:
                raise SystemExit(f"Reinspect {name}: expected distinct call sites, got {found}")
            key = (width,)
            if phase == "measure":
                key += (placement, policy)
            if mode == "parent_layout":
                key += (root == "committee",)
            if groups.setdefault(key, found[0]) != found[0]:
                raise SystemExit(f"Unexpected split for {name}")
        if len(set(groups.values())) != len(groups):
            raise SystemExit(f"Unexpected merge for {mode} {phase}")
        size = sum(employees[addr] for addr in groups.values())
        print(mode, phase, len(groups), "Employee bodies,", size, "bytes")

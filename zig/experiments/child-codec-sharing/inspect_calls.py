"""Check the optimized x86-64 call targets, including merged export aliases."""
import itertools
import pathlib
import re
import subprocess
import tempfile

with tempfile.TemporaryDirectory() as folder:
    obj = pathlib.Path(folder) / "probe.o"
    subprocess.run([
        "zig", "build-obj", "-OReleaseFast", "-fllvm", "--dep", "fixtures",
        "-Mroot=probe.zig", "-Mfixtures=../fixtures/root.zig", f"-femit-bin={obj}",
    ], cwd=pathlib.Path(__file__).parent, check=True)
    symbols = subprocess.check_output(["nm", "--defined-only", obj], text=True)
    assembly = subprocess.check_output(
        ["objdump", "-drw", "--no-show-raw-insn", obj], text=True
    )

addresses = {}
for line in symbols.splitlines():
    address, kind, name = line.split(maxsplit=2)
    if kind in ("T", "t"):
        addresses[name] = int(address, 16)
employees = {v for k, v in addresses.items() if k.startswith("codec.Codec(types.Employee).visit")}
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
for mode in ("shared", "concrete_storage", "parent_layout"):
    for phase in ("measure", "construct"):
        groups = {}
        for root, width, placement in itertools.product(
            ("company", "committee", "employee"), ("u16", "u32"), ("frame", "suffix")
        ):
            name = f"{mode}_{root}_{width}_{placement}_{phase}"
            found = targets(addresses[name])
            if len(found) != (2 if root == "committee" else 1) or len(set(found)) != 1:
                raise SystemExit(f"Reinspect {name}: expected distinct call sites, got {found}")
            key = "all"
            if mode == "concrete_storage":
                key = (width, placement) if phase == "measure" else width
            if mode == "parent_layout":
                key = "8/4/2" if root == "committee" else "8/2"
            if groups.setdefault(key, found[0]) != found[0]:
                raise SystemExit(f"Unexpected split for {name}")
        if len(set(groups.values())) != len(groups):
            raise SystemExit(f"Unexpected merge for {mode} {phase}")
        print(mode, phase, {k: hex(v) for k, v in groups.items()})

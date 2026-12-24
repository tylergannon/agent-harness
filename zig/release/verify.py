"""Read back a staged or published GitHub release. Verify before updating the tap."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tarfile


def output(*args):
    return subprocess.check_output(args, text=True).strip()


tag, sha = sys.argv[1:]
version = tag.removeprefix('zig/v')
if not tag.startswith('zig/v') or output('git', 'rev-parse', '--verify', sha + '^{commit}') != sha:
    sys.exit('Supply an exact release commit with a zig/v tag')
subprocess.run(['git', 'merge-base', '--is-ancestor', sha, 'origin/main'], check=True)
record = Path(output('git', 'rev-parse', '--path-format=absolute', '--git-common-dir')) / 'qualification' / 'zig' / sha
release = json.loads(output('gh', 'release', 'view', tag, '--json', 'assets,targetCommitish,isDraft'))
if release['targetCommitish'] != sha:
    sys.exit('Release target changed')
platforms = ('darwin_arm64', 'linux_arm64', 'linux_x86_64')
archives = [f'agent_{version}_{platform}.tar.gz' for platform in platforms]
assets = {a['name']: a['digest'] for a in release['assets']}
if sorted(assets) not in (sorted(archives), sorted(archives + ['SHA256SUMS'])):
    sys.exit('Unexpected or incomplete asset set')
out = Path('zig/zig-out/downloads') / sha
out.mkdir(parents=True, exist_ok=True)
subprocess.run(['gh', 'release', 'download', tag, '--dir', out, '--clobber'], check=True)
checksums = ''
for name in archives:
    path = out / name
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if assets[name] != 'sha256:' + digest:
        sys.exit(f'GitHub digest mismatch for {name}')
    with tarfile.open(path) as archive:
        if sorted(archive.getnames()) != ['LICENSE-codec', 'agent']:
            sys.exit(f'Unexpected contents in {name}')
        info = archive.getmember('agent')
        if not info.isfile() or not info.mode & 0o111:
            sys.exit(f'Missing executable in {name}')
        print(name, 'agent SHA-256', hashlib.sha256(archive.extractfile(info).read()).hexdigest())
    checksums += f'{digest}  {name}\n'
if (record / 'SHA256SUMS').read_text() != checksums:
    sys.exit('Release assets differ from the qualified archives')
manifest = out / 'SHA256SUMS'
if 'SHA256SUMS' in assets:
    if manifest.read_text() != checksums:
        sys.exit('Published checksum file does not match downloads')
elif release['isDraft']:
    manifest.write_text(checksums)
else:
    sys.exit('Missing published checksums')
print(checksums, manifest)

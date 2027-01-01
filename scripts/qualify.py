"""Resume one trusted Actions run per (implementation, main commit). Never publish."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import zipfile

REPO = 'tylergannon/agent-harness'
PLATFORMS = ('darwin_arm64', 'linux_arm64', 'linux_x86_64')


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def api(endpoint, *args):
    return json.loads(output('gh', 'api', f'repos/{REPO}/{endpoint}', *args))


def locate(title):
    runs = api('actions/workflows/qualify.yml/runs?event=repository_dispatch&per_page=100',
               '--paginate', '--slurp')
    for page in runs:
        for run in page['workflow_runs']:
            if (run['display_title'] == title and run['head_branch'] == 'main'
                    and run['actor']['login'] == REPO.split('/')[0]):
                return run


def require_checks(run_id, sha, lang):
    jobs = api(f'actions/runs/{run_id}/jobs?per_page=100')['jobs']
    required = {'candidate', 'security / Gitleaks (Git history)', 'security / zizmor (Actions workflows)',
                'codeql / Analyze (actions)'}
    required.update(f'{job} ({p})' for p in PLATFORMS for job in ('check', 'archive', 'smoke'))
    languages = {'actions'}
    if lang == 'zig':
        required.remove('smoke (darwin_arm64)')
        required.update({'Sign and notarize (darwin_arm64)', 'Homebrew cask install (darwin_arm64)'})
    if lang == 'rust':
        languages.add('rust')
        required.update({'security / RustSec (Cargo.lock)', 'security / RustSec (third_party/pi-rust/Cargo.lock)',
                         'codeql / Analyze (rust)'})
    if lang == 'go':
        required.add('security / Go vulnerability check')
    missing = required - {j['name'] for j in jobs if j['conclusion'] == 'success'}
    if missing:
        sys.exit(f'Missing successful jobs: {sorted(missing)}')
    # Bind review to the selected commit. New findings on later commits have
    # their own scheduled reports and cannot change an older result.
    analyses = api('code-scanning/analyses?ref=refs/heads/main&tool_name=CodeQL&per_page=100',
                   '--paginate', '--slurp')
    for language in languages:
        analysis = next((a for page in analyses for a in page if a['commit_sha'] == sha
                         and a['category'] == '/language:' + language), None)
        if not analysis or analysis['error']:
            sys.exit('Waiting for candidate CodeQL results. Repeat the same command.')
        if analysis['results_count']:
            sys.exit('Review CodeQL findings for this candidate: ' + analysis['url'])
    return {j['name']: j['html_url'] for j in jobs if j['name'] in required}


def collect(run, sha, lang, jobs):
    run_id = run['id']
    root = Path(output('git', 'rev-parse', '--path-format=absolute', '--git-common-dir'))
    out = root / 'qualification' / lang / sha
    out.mkdir(parents=True, exist_ok=True)
    artifacts = api(f'actions/runs/{run_id}/artifacts?per_page=100')['artifacts']
    rows = []
    version = None
    receipts = {}
    for platform in PLATFORMS:
        name = f'{lang}-{sha}-{platform}'
        matches = [a for a in artifacts if a['name'] == name and not a['expired']]
        if len(matches) != 1:
            sys.exit(f'Missing or ambiguous artifact {name}. Do not substitute a new build.')
        asset = matches[0]
        with tempfile.TemporaryDirectory(dir=out) as tmp:
            bundle = Path(tmp) / 'artifact.zip'
            with bundle.open('wb') as stream:
                subprocess.run(['gh', 'api', f"repos/{REPO}/actions/artifacts/{asset['id']}/zip"],
                               stdout=stream, check=True)
            if asset['digest'] != 'sha256:' + hashlib.sha256(bundle.read_bytes()).hexdigest():
                sys.exit('Actions artifact digest mismatch')
            with zipfile.ZipFile(bundle) as z:
                archive, = [n for n in z.namelist() if n != 'SHA256SUMS']
                if Path(archive).name != archive:
                    sys.exit('Unexpected archive path')
                path = Path(z.extract(archive, tmp))
                z.extract('SHA256SUMS', tmp)
            match = re.fullmatch(r'agent_(\d+\.\d+\.\d+)_' + platform + r'\.tar\.gz', path.name)
            if not match or version not in (None, match[1]):
                sys.exit('Archive names or versions disagree')
            version = match[1]
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            row = f'{digest}  {path.name}\n'
            if (Path(tmp) / 'SHA256SUMS').read_text() != row:
                sys.exit('Archive checksum mismatch')
            dest = out / path.name
            if dest.exists() and hashlib.sha256(dest.read_bytes()).hexdigest() != digest:
                sys.exit(f'Refusing to replace different bytes in {dest}')
            path.replace(dest)
            rows.append(row)
            receipts[name] = dict(id=asset['id'], digest=asset['digest'], sha256=digest)
    (out / 'SHA256SUMS').write_text(''.join(rows))
    record = dict(sha=sha, implementation=lang, tag=f'{lang}/v{version}', run=run['html_url'],
                  workflow_sha=run['head_sha'], jobs=jobs, artifacts=receipts)
    (out / 'checks.json').write_text(json.dumps(record, indent=2) + '\n')
    print(f'Automated checks passed. Use the retained archives for live verification in {out}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('commit')
    parser.add_argument('language', choices=('zig', 'rust', 'go'))
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    lang = args.language
    subprocess.run(['git', 'fetch', 'origin', 'main'], check=True)
    sha = output('git', 'rev-parse', '--verify', '--end-of-options', args.commit + '^{commit}')
    if subprocess.run(['git', 'merge-base', '--is-ancestor', sha, 'origin/main']).returncode:
        sys.exit(f'{sha} is outside main')
    title = f'Qualify {lang} {sha}'
    run = locate(title)
    if args.verify_only and (not run or run['conclusion'] != 'success'):
        sys.exit('No successful qualification for this candidate')
    if not run:
        subprocess.run(['gh', 'api', f'repos/{REPO}/dispatches', '-f', 'event_type=qualify',
                        '-f', f'client_payload[implementation]={lang}', '-f', f'client_payload[candidate]={sha}'], check=True)
        for _ in range(30):
            time.sleep(3)
            run = locate(title)
            if run:
                break
        if not run:
            sys.exit('Dispatch not visible yet. Inspect the Actions queue before retrying.')
    print(run['html_url'], flush=True)
    if run['status'] != 'completed':
        print('In progress. Repeat this command to collect results.')
        return
    if run['conclusion'] != 'success':
        subprocess.run(['gh', 'run', 'rerun', str(run['id']), '-R', REPO, '--failed'], check=True)
        print('Requested a retry of failed jobs only. Repeat this command to collect results.')
        return
    collect(run, sha, lang, require_checks(run['id'], sha, lang))


if __name__ == '__main__':
    main()

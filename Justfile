set positional-arguments

default:
    @just --list

# Fast feedback in the active checkout.
check:
    cargo fmt --all --check
    cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
    cargo test --workspace --locked

[private]
zig-pin:
    @set -e; expected=$(cat zig/.zigversion); actual=$(zig version); \
    if [ "$actual" != "$expected" ]; then \
        echo "Expected Zig $expected, found $actual" >&2; exit 1; \
    fi

# Keep the incremental compiler and Debug tests running while editing.
zig-watch: zig-pin
    cd zig && exec zig build -fincremental --watch --debounce 5

# Run the offline Zig suite in Debug and ReleaseSafe.
zig-check: zig-pin
    cd zig && exec zig build check --summary all

# Run a longer stream of Zig JSON cases and mutations.
zig-fuzz: zig-pin
    cd zig && exec zig build fuzz --summary all

# Measure prepared Zig JSON answers in ReleaseFast.
zig-bench: zig-pin
    cd zig && exec zig build bench -Doptimize=ReleaseFast

# Compare our Zig codec head-to-head against lalinsky/json.zig (if cached) and std.json.
zig-bench-compare: zig-pin
    #!/usr/bin/env bash
    set -euo pipefail
    lalinsky="${LALINSKY_JSON_ZIG:-}"
    if [ -z "$lalinsky" ]; then
        common_root="$(cd "$(git rev-parse --git-common-dir)/.." && pwd)"
        for cfg in ".agents/token-cache.local.json" "$common_root/.agents/token-cache.local.json"; do
            if [ -f "$cfg" ]; then
                cache_root="$(jq -r '.cache_root // empty' "$cfg")"
                candidate="$(ls -dt "$cache_root"/repos/cdc32698f93174822d745019/*/src/json.zig 2>/dev/null | head -n 1 || true)"
                if [ -n "$candidate" ] && [ -f "$candidate" ]; then
                    lalinsky="$candidate"
                    break
                fi
            fi
        done
    fi
    cd zig
    if [ -n "$lalinsky" ]; then
        exec zig build bench-compare -Doptimize=ReleaseFast "-Dlalinsky=$lalinsky"
    else
        exec zig build bench-compare -Doptimize=ReleaseFast
    fi

# Build and exercise the same optimized executable a user would install.
dist-smoke: (smoke "fixture")

[private]
release-bin:
    #!/usr/bin/env bash
    set -euo pipefail
    cargo build --release --locked -p agent-cli --bin agent --message-format=json-render-diagnostics |
        jq -ers '[.[] | select(.reason=="compiler-artifact" and .target.name=="agent" and .executable!=null) | .executable] | if length==1 then .[0] else error("missing optimized agent") end'

# 'live' uses the operator's provider logins. 'fixture' uses only the scripted Codex CLI.
smoke mode:
    #!/usr/bin/env python3
    import json, os, pathlib, re, secrets, shutil, subprocess, sys, tempfile
    mode = sys.argv[1]
    if mode not in ('live', 'fixture'):
        sys.exit("expected live or fixture")
    root = pathlib.Path.cwd()
    agent = pathlib.Path(subprocess.check_output(['just', 'release-bin'], text=True).strip())
    with tempfile.TemporaryDirectory(prefix='agent-rc-') as tmp:
        base = pathlib.Path(tmp).resolve()
        work = base / 'work'
        work.mkdir()
        env = os.environ.copy()
        if mode == 'fixture':
            for name in ('home', 'bin', 'codex'):
                (base / name).mkdir()
            env = dict(HOME=str(base/'home'), CODEX_HOME=str(base/'codex'),
                       PATH=f"{base}/bin:/usr/bin:/bin", PLANTED_SECRET='fixture-only')
            shutil.copy2(root/'crates/agent-cli/tests/fixtures/codex', base/'bin/codex')
        def run(*args):
            p = subprocess.run([agent, *args], cwd=work, env=env, text=True, capture_output=True, timeout=210)
            if p.returncode:
                sys.exit(f"{route} failed (exit {p.returncode}): {p.stderr[-1500:]}")
            return p.stdout.strip(), p.stderr
        # Keep native logins in the real home. Read the shipped defaults from
        # a disposable config if this operator has never configured the CLI.
        defaults = {}
        if mode == 'live' and not (pathlib.Path.home()/'.agent/config.json').exists():
            scratch = base/'config-home'
            scratch.mkdir()
            subprocess.run([agent, '--create-config'], env={**env, 'HOME':str(scratch)}, check=True, stdout=subprocess.DEVNULL)
            defaults = json.loads((scratch/'.agent/config.json').read_text())['providers']
        routes = ('codex', 'codex-app-server', 'claude', 'agy', 'pi') if mode == 'live' else ('codex',)
        for route in routes:
            state = base / route / 'state'
            env['AGENT_STATE_DIR'] = str(state)
            if mode == 'fixture':
                run('--create-config')
            args = ['--provider', route]
            if route in defaults:
                args += ['--model', defaults[route]]
            selection, _ = run('--explain', *args)
            transport = json.loads(selection)['transport']
            if transport != ('codex-exec' if route == 'codex' else route):
                sys.exit(f"{route}: unexpected selection {transport}")
            marker = secrets.token_hex(12)
            note = work/'value.txt'
            note.write_text(marker)
            if mode == 'fixture':
                (base/'codex/answer').write_text(json.dumps(marker))
            first, diag = run(*args, '--workdir', str(work), '--timeout', '3m',
                              'Read value.txt and reply with just its exact contents.')
            match = re.search(r'--resume (session_[a-z0-9]+) ', diag)
            if not match:
                sys.exit(f"{route}: missing continuation")
            sid = match[1]
            try:
                native = state/'sessions'/sid/'native.json'
                def identity():
                    data = json.loads(native.read_text())
                    key = {'agy':'ConversationID','codex':'NativeID','pi':'NativeID'}.get(route, 'ID')
                    if not data.get(key):
                        sys.exit(f"{route}: missing native session identity")
                    return data[key]
                before = identity()
                note.unlink()
                if marker not in first:
                    sys.exit(f"{route}: first turn missed the marker")
                second, _ = run('--resume', sid, '--timeout', '3m',
                                'Repeat the value you just read from value.txt. Use conversation memory only.')
                if marker not in second or identity() != before:
                    sys.exit(f"{route}: retained recall or native identity failed")
            finally:
                _, diag = run('--close', sid, '--timeout', '1m')
                if 'release unconfirmed' in diag.lower():
                    sys.exit(f"{route}: native release unconfirmed")
            if mode == 'fixture' and (base/'codex/leaks').exists():
                sys.exit("fixture received unrelated credentials")
            print(f"{route}: start, retained recall, and close passed", flush=True)
    import hashlib
    print(f"{agent.name} SHA-256 {hashlib.sha256(agent.read_bytes()).hexdigest()}")

# Measure startup and run repeated Pi sessions in one process under the allocator checker.
resources:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ $(uname -s) == Darwin ]] || { echo 'Run the resource gate on macOS.' >&2; exit 1; }
    agent=$(just release-bin)
    for sample in 1 2 3; do
        /usr/bin/time -l "$agent" --explain --provider codex --model sol 2>&1 >/dev/null | awk '/maximum resident set size/{print "Startup peak RSS (bytes):", $1; seen=1} END{exit !seen}'
    done
    test_bin=$(cargo test --locked --release -p downstream --test pi --no-run --message-format=json | jq -ers '[.[] | select(.reason=="compiler-artifact" and .executable!=null and .target.name=="pi") | .executable] | if length==1 then .[0] else error("missing Pi test executable") end')
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    env -i PATH=/usr/bin:/bin PI_SPRINT_FIXTURE_KEY=synthetic-pi-sprint-key-0006 /usr/bin/leaks --noContent --atExit -- "$test_bin" --ignored --exact retained_pi_resources --nocapture | tee "$log"
    grep -Eq 'test result: ok\. 1 passed' "$log"
    grep -Eq '0 leaks for 0 total leaked bytes' "$log"

# Fast-forward the root dev checkout and install its Rust executables on PATH.
install-dev:
    #!/bin/sh
    set -eu

    if [ "$(git branch --show-current)" != dev ] || [ -n "$(git status --porcelain)" ]; then
        echo "Run this from the clean root checkout on dev." >&2
        exit 1
    fi

    git fetch origin dev
    git merge --ff-only origin/dev
    if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/dev)" ]; then
        echo "Local dev does not match origin/dev." >&2
        exit 1
    fi

    revision=$(git rev-parse --short=12 HEAD)
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    build="$stamp+g$revision"
    AGENT_DEV_BUILD="$build" cargo install --locked --force --path crates/agent-cli --bin agent --bin codex-supervisor --root "$HOME/.local"
    if [ "$(command -v agent)" != "$HOME/.local/bin/agent" ]; then
        echo 'Put $HOME/.local/bin on PATH ahead of other agent installs.' >&2
        exit 1
    fi
    version=$(agent --version)
    case "$version" in
        "agent "*"-dev.$build") echo "$version" ;;
        *) echo "Expected dev build $build, got $version" >&2; exit 1 ;;
    esac
    version=$("$HOME/.local/bin/codex-supervisor" --version)
    case "$version" in
        "codex-supervisor "*"-dev.$build") echo "$version" ;;
        *) echo "Expected codex-supervisor dev build $build, got $version" >&2; exit 1 ;;
    esac

# Realign dev after a reviewed squash promotion.
sync-dev:
    #!/bin/sh
    set -eu

    if [ "$(git branch --show-current)" != dev ] || [ -n "$(git status --porcelain)" ]; then
        echo "Run this from a clean dev worktree." >&2
        exit 1
    fi

    git fetch origin refs/heads/main:refs/remotes/origin/main refs/heads/dev:refs/remotes/origin/dev
    main=$(git rev-parse refs/remotes/origin/main)
    remote_dev=$(git rev-parse refs/remotes/origin/dev)
    local_dev=$(git rev-parse HEAD)
    main_tree=$(git rev-parse "$main^{tree}")

    for dev in "$local_dev" "$remote_dev"; do
        if ! git merge-base --is-ancestor "$dev" "$main" &&
            [ "$(git rev-parse "$dev^{tree}")" != "$main_tree" ]; then
            echo "dev has changes outside main. Integrate main while preserving pending work." >&2
            exit 1
        fi
    done

    git push --force-with-lease="refs/heads/dev:$remote_dev" origin "$main:refs/heads/dev"
    git reset --keep "$main"
    git fetch origin refs/heads/main:refs/remotes/origin/main refs/heads/dev:refs/remotes/origin/dev
    for ref in HEAD origin/main origin/dev; do
        test "$(git rev-parse "$ref")" = "$main" || { echo "$ref moved during sync." >&2; exit 1; }
    done

# Qualify the exact dev head using protected workflows and trusted local provider logins.
qualify sha:
    #!/usr/bin/env bash
    set -euo pipefail
    repo=tylergannon/agent-harness
    candidate=$(git rev-parse --verify --end-of-options "$1^{commit}")
    verify_candidate() {
        [[ $(git rev-parse HEAD) == "$candidate" && -z $(git status --porcelain) ]] ||
            { echo 'Run from a clean checkout of the named candidate.' >&2; return 1; }
        [[ $(gh api "repos/$repo/git/ref/heads/dev" --jq .object.sha) == "$candidate" ]] ||
            { echo 'Candidate is no longer the dev head.' >&2; return 1; }
    }
    verify_candidate
    base=$(gh api "repos/$repo/git/ref/heads/main" --jq .object.sha)
    git merge-base --is-ancestor "$base" "$candidate" ||
        { echo 'Candidate must include the current main commit.' >&2; exit 1; }
    command -v leaks >/dev/null || { echo 'Run on the trusted macOS provider host.' >&2; exit 1; }
    gh api "repos/$repo/contents/.github/workflows/qualify.yml?ref=$base" --silent ||
        { echo 'Install the qualification workflow on main before the first dispatch.' >&2; exit 1; }
    request=$(uuidgen)
    title="Qualify $candidate ($request)"
    gh api "repos/$repo/dispatches" -f event_type=qualify -f "client_payload[candidate]=$candidate" -f "client_payload[request]=$request"
    run_id=
    for ((i=0; i<60; i++)); do
        run_id=$(gh run list -R "$repo" -w qualify.yml -e repository_dispatch --limit 40 --json databaseId,displayTitle |
            jq -r --arg title "$title" '.[] | select(.displayTitle==$title) | .databaseId')
        [[ -z $run_id ]] || break
        sleep 5
    done
    [[ -n $run_id ]] || { echo "No hosted run found for $request." >&2; exit 1; }
    url="https://github.com/$repo/actions/runs/$run_id"
    echo "Hosted qualification: $url"
    records="$(git rev-parse --path-format=absolute --git-common-dir)/qualification"
    mkdir -p "$records"
    report=$(mktemp "$records/.pending.XXXXXX")
    trap 'rm -f "$report"' EXIT
    printf 'Candidate %s\nMain baseline %s\nHosted checks %s\n' "$candidate" "$base" "$url" > "$report"

    just dist-smoke | tee -a "$report"
    just smoke live | tee -a "$report"
    just resources | tee /dev/stderr | awk '/^(Startup peak RSS|Pi post-close RSS)|0 leaks for 0 total leaked bytes/{print}' >> "$report"
    gh run watch -R "$repo" "$run_id" --exit-status --compact --interval 15
    [[ $(gh run view -R "$repo" "$run_id" --json headSha --jq .headSha) == "$base" ]] ||
        { echo 'Hosted workflow ran from a different main revision.' >&2; exit 1; }
    # Admission, three native CI targets, four security jobs and both CodeQL analyses.
    # A successful workflow can contain skipped jobs.
    gh api --paginate --slurp "repos/$repo/actions/runs/$run_id/jobs?per_page=100" |
        jq -e '[.[].jobs[]] | length == 10 and all(.conclusion == "success")' >/dev/null
    scans="repos/$repo/code-scanning"
    gh api --paginate --slurp "$scans/analyses?ref=refs/heads/dev&tool_name=CodeQL&per_page=100" |
        jq -e --arg sha "$candidate" '[.[][] | select(.commit_sha==$sha and (.error==null or .error=="")) | .category] | contains(["/language:rust","/language:actions"])' >/dev/null
    alerts() {
        gh api --paginate --slurp "$scans/alerts?ref=refs/heads/$1&tool_name=CodeQL&state=open&per_page=100" |
            jq -c 'add // []'
    }
    prior=$(alerts main)
    open=$(alerts dev)
    blockers=$(jq -nr --argjson prior "$prior" --argjson open "$open" '
        ($prior | map(.number)) as $known | $open[] |
        select(.rule.security_severity_level == "critical" or .rule.security_severity_level == "high" or
               (.number as $n | $known | index($n) == null)) | .html_url')
    [[ -z $blockers ]] || { printf 'CodeQL alerts requiring disposition:\n%s\n' "$blockers" >&2; exit 1; }

    verify_candidate
    [[ $(gh api "repos/$repo/git/ref/heads/main" --jq .object.sha) == "$base" ]] ||
        { echo 'Main changed during qualification.' >&2; exit 1; }
    tree=$(git rev-parse "$candidate^{tree}")
    prior_report="$records/$(git rev-parse "$base^{tree}").txt"
    if [[ -f $prior_report ]]; then
        echo "Last qualified main on this host ($base):" | tee -a "$report"
        grep -E '^(Startup peak RSS|Pi post-close RSS)' "$prior_report" | sed 's/^/Previous: /' | tee -a "$report"
    else
        echo 'First measurement for this main tree on this host. Review against the documented resource baseline.' | tee -a "$report"
    fi
    mv "$report" "$records/$tree.txt"
    echo "Qualification checks passed. Promotion PR evidence: $records/$tree.txt"

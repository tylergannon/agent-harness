set positional-arguments

default:
    @just --list

# Default checks also run from the protected workflow during the first Zig promotion.
check:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ ${GITHUB_ACTIONS:-} == true && $(zig version 2>/dev/null || true) != "$(cat zig/.zigversion)" ]]; then
        toolchain=$(zig/release/toolchain.sh)
        export PATH="$toolchain:$PATH"
    fi
    just zig-check

rust-check:
    cargo fmt --all --check
    cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
    cargo test --workspace --locked

[private]
zig-pin:
    @set -e; expected=$(cat zig/.zigversion); actual=$(zig version); \
    if [ "$actual" != "$expected" ]; then \
        echo "Expected Zig $expected, found $actual" >&2; exit 1; \
    fi

# Build the Zig CLI and run Debug tests on save.
zig-watch: zig-pin
    cd zig && exec zig build check -fincremental --watch --debounce 5

# Build and test Zig in Debug and ReleaseSafe.
zig-check: zig-pin
    cd zig && zig fmt --check build.zig build.zig.zon src examples
    cd zig && zig build check --summary all && zig build check -Doptimize=safe --summary all

# Rewrite the committed skills from the CLI's own guidance.
zig-skills: zig-pin
    cd zig && zig build && for name in agent-boards-peer agent-orchestrator; do \
        zig-out/bin/agent skill show "$name" > "skills/$name/SKILL.md"; \
    done

# Build and exercise the same optimized executable a user would install.
dist-smoke: zig-pin
    zig/release/package.sh

rust-dist-smoke: (rust-smoke "fixture")

[private]
rust-release-bin:
    #!/usr/bin/env bash
    set -euo pipefail
    cargo build --release --locked -p agent-cli --bin agent --message-format=json-render-diagnostics |
        jq -ers '[.[] | select(.reason=="compiler-artifact" and .target.name=="agent" and .executable!=null) | .executable] | if length==1 then .[0] else error("missing optimized agent") end'

# 'live' uses the operator's provider logins. 'fixture' uses only the scripted Codex CLI.
rust-smoke mode:
    #!/usr/bin/env python3
    import json, os, pathlib, re, secrets, shutil, subprocess, sys, tempfile
    mode = sys.argv[1]
    if mode not in ('live', 'fixture'):
        sys.exit("expected live or fixture")
    root = pathlib.Path.cwd()
    agent = pathlib.Path(subprocess.check_output(['just', 'rust-release-bin'], text=True).strip())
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
rust-resources:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ $(uname -s) == Darwin ]] || { echo 'Run the resource gate on macOS.' >&2; exit 1; }
    agent=$(just rust-release-bin)
    for sample in 1 2 3; do
        /usr/bin/time -l "$agent" --explain --provider codex --model sol 2>&1 >/dev/null | awk '/maximum resident set size/{print "Startup peak RSS (bytes):", $1; seen=1} END{exit !seen}'
    done
    test_bin=$(cargo test --locked --release -p downstream --test pi --no-run --message-format=json | jq -ers '[.[] | select(.reason=="compiler-artifact" and .executable!=null and .target.name=="pi") | .executable] | if length==1 then .[0] else error("missing Pi test executable") end')
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    env -i PATH=/usr/bin:/bin PI_SPRINT_FIXTURE_KEY=synthetic-pi-sprint-key-0006 /usr/bin/leaks --noContent --atExit -- "$test_bin" --ignored --exact retained_pi_resources --nocapture | tee "$log"
    grep -Eq 'test result: ok\. 1 passed' "$log"
    grep -Eq '0 leaks for 0 total leaked bytes' "$log"

[private]
verify-hooks:
    #!/bin/sh
    set -eu
    common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
    case "$common_dir" in
        */.git) expected="${common_dir%/.git}/.githooks" ;;
        *) echo "Unexpected git-common-dir: $common_dir" >&2; exit 1 ;;
    esac
    actual=$(git config --get core.hooksPath 2>/dev/null || true)
    if [ "$actual" != "$expected" ]; then
        echo "Git hooks are not configured (expected core.hooksPath=$expected, got '${actual:-<unset>}')." >&2
        echo "Run 'just install-hooks' first." >&2
        exit 1
    fi
    for hook in pre-push pre-commit pre-merge-commit pre-rebase post-merge; do
        if [ ! -x "$expected/$hook" ]; then
            echo "Missing executable hook: $expected/$hook" >&2
            exit 1
        fi
    done

# Configure tracked Git hooks across the main checkout and all linked worktrees.
install-hooks:
    #!/bin/sh
    set -eu
    common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
    case "$common_dir" in
        */.git) expected="${common_dir%/.git}/.githooks" ;;
        *) echo "Unexpected git-common-dir: $common_dir" >&2; exit 1 ;;
    esac
    if [ ! -d "$expected" ]; then
        echo "Missing hooks directory: $expected" >&2
        echo "Ensure .githooks/ is present in the main checkout before running install-hooks." >&2
        exit 1
    fi
    for hook in pre-push pre-commit pre-merge-commit pre-rebase post-merge; do
        if [ ! -x "$expected/$hook" ]; then
            echo "Missing executable hook: $expected/$hook" >&2
            exit 1
        fi
    done
    git config --local core.hooksPath "$expected"
    git config --local branch.autoSetupMerge false

    override_found=0
    while IFS= read -r line; do
        case "$line" in
            "worktree "*)
                wt="${line#worktree }"
                wt_git_dir=$(git -C "$wt" rev-parse --path-format=absolute --git-dir 2>/dev/null || true)
                if [ -n "$wt_git_dir" ] && [ -f "$wt_git_dir/config.worktree" ]; then
                    wt_override=$(git config --file "$wt_git_dir/config.worktree" --get core.hooksPath 2>/dev/null || true)
                    if [ -n "$wt_override" ] && [ "$wt_override" != "$expected" ]; then
                        echo "Worktree override conflicts with $expected: $wt ($wt_git_dir/config.worktree -> core.hooksPath=$wt_override)" >&2
                        override_found=1
                    fi
                fi
                ;;
        esac
    done <<EOF
    $(git worktree list --porcelain)
    EOF
    if [ "$override_found" -ne 0 ]; then
        exit 1
    fi
    echo "Configured core.hooksPath=$expected and branch.autoSetupMerge=false."

# Create a fresh task worktree branched off origin/dev without tracking dev.
worktree-new branch path="":
    #!/bin/sh
    set -eu
    branch="$1"
    path="${2:-}"
    case "$branch" in
        ""|dev|main)
            echo "Provide a topic branch name (not dev or main)." >&2
            exit 1
            ;;
    esac
    git fetch origin dev --prune
    echo "Open PRs targeting dev:"
    gh pr list --state open --base dev || true
    common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
    case "$common_dir" in
        */.git) main_root="${common_dir%/.git}" ;;
        *) echo "Unexpected git-common-dir: $common_dir" >&2; exit 1 ;;
    esac
    if [ -n "$path" ]; then
        target_path="$path"
    else
        slug=$(printf '%s' "$branch" | tr '/' '-')
        target_path="$(dirname "$main_root")/$(basename "$main_root")-$slug"
    fi
    git worktree add --no-track -b "$branch" "$target_path" origin/dev
    echo "Created worktree $target_path on branch $branch at origin/dev ($(git rev-parse --short origin/dev))."

# Push the current topic branch and open (or show) its PR targeting dev.
pr-open title body_file="": verify-hooks
    #!/bin/sh
    set -eu
    title="$1"
    body_file="${2:-}"
    branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    case "$branch" in
        ""|dev|main)
            echo "Run pr-open from a committed topic branch (not dev, main, or detached HEAD)." >&2
            exit 1
            ;;
    esac
    if [ -n "$(git status --porcelain)" ]; then
        echo "Working tree has uncommitted changes. Commit or clean them before opening a PR." >&2
        exit 1
    fi
    git fetch origin dev --prune
    ahead=$(git rev-list --count origin/dev..HEAD)
    if [ "$ahead" -eq 0 ]; then
        echo "Branch '$branch' has no commits ahead of origin/dev." >&2
        exit 1
    fi
    git push -u origin "HEAD:refs/heads/$branch"
    existing=$(gh pr list --head "$branch" --base dev --state open --json number,url --jq '.[0] | if . then "\(.number) \(.url)" else "" end')
    if [ -n "$existing" ]; then
        echo "Open PR already exists for $branch -> dev: #$existing"
    else
        if [ -n "$body_file" ]; then
            if [ ! -f "$body_file" ]; then
                echo "Body file not found: $body_file" >&2
                exit 1
            fi
            gh pr create --base dev --head "$branch" --title "$title" --body-file "$body_file"
        else
            gh pr create --base dev --head "$branch" --title "$title" --fill
        fi
    fi
    echo "Open PRs targeting dev:"
    gh pr list --state open --base dev

# Squash-merge a PR into dev (worktree-safe) and verify the single-parent squash commit on origin/dev.
pr-merge pr="": verify-hooks
    #!/bin/sh
    set -eu
    repo=tylergannon/agent-harness
    pr="${1:-}"
    if [ -z "$pr" ]; then
        branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)
        case "$branch" in
            ""|dev|main)
                echo "Pass a PR number or run pr-merge from the PR's topic branch." >&2
                exit 1
                ;;
        esac
        pr=$(gh pr list --head "$branch" --base dev --state open --json number --jq '.[0].number // empty')
        if [ -z "$pr" ]; then
            echo "No open PR targeting dev found for branch '$branch'." >&2
            exit 1
        fi
    fi

    meta=$(gh pr view "$pr" --json number,url,state,isDraft,baseRefName,headRefName,headRefOid)
    pr_num=$(printf '%s' "$meta" | jq -r '.number')
    pr_url=$(printf '%s' "$meta" | jq -r '.url')
    pr_state=$(printf '%s' "$meta" | jq -r '.state')
    pr_draft=$(printf '%s' "$meta" | jq -r '.isDraft')
    base_ref=$(printf '%s' "$meta" | jq -r '.baseRefName')
    head_ref=$(printf '%s' "$meta" | jq -r '.headRefName')
    head_oid=$(printf '%s' "$meta" | jq -r '.headRefOid')

    if [ "$pr_state" != "OPEN" ]; then
        echo "PR #$pr_num is not OPEN (state: $pr_state)." >&2
        exit 1
    fi
    if [ "$pr_draft" != "false" ]; then
        echo "PR #$pr_num is still a draft. Mark it ready before merging." >&2
        exit 1
    fi
    if [ "$base_ref" != "dev" ]; then
        echo "PR #$pr_num targets '$base_ref', not 'dev'. Use the reviewed promotion flow for main." >&2
        exit 1
    fi
    if [ -z "$head_oid" ] || [ "$head_oid" = "null" ]; then
        echo "Could not resolve headRefOid for PR #$pr_num." >&2
        exit 1
    fi

    gh pr merge "$pr_num" --squash --match-head-commit "$head_oid"

    gh api -X DELETE "repos/$repo/git/refs/heads/$head_ref" >/dev/null 2>&1 || true
    if gh api "repos/$repo/git/ref/heads/$head_ref" --silent 2>/dev/null; then
        echo "Warning: remote branch '$head_ref' still exists on origin; delete it manually if needed." >&2
    fi

    after=$(gh pr view "$pr_num" --json number,url,state,baseRefName,headRefName,mergedAt,mergeCommit)
    after_state=$(printf '%s' "$after" | jq -r '.state')
    after_base=$(printf '%s' "$after" | jq -r '.baseRefName')
    merged_at=$(printf '%s' "$after" | jq -r '.mergedAt')
    merge_oid=$(printf '%s' "$after" | jq -r '.mergeCommit.oid // empty')

    if [ "$after_state" != "MERGED" ] || [ "$after_base" != "dev" ] || [ -z "$merge_oid" ]; then
        echo "Post-merge verification failed for PR #$pr_num (state=$after_state, base=$after_base, mergeCommit=$merge_oid)." >&2
        exit 1
    fi

    git fetch origin dev --prune
    origin_dev=$(git rev-parse origin/dev)
    if ! git merge-base --is-ancestor "$merge_oid" origin/dev; then
        echo "Verified merge commit $merge_oid is not an ancestor of origin/dev ($origin_dev)." >&2
        exit 1
    fi
    parent_count=$(git rev-list --parents -n 1 "$merge_oid" | awk '{print NF - 1}')
    if [ "$parent_count" -ne 1 ]; then
        echo "Expected 1-parent squash commit for $merge_oid, found $parent_count parents." >&2
        exit 1
    fi

    zig_changed=0
    while IFS= read -r changed_path; do
        case "$changed_path" in
            zig/*|catalog/*)
                zig_changed=1
                break
                ;;
        esac
    done <<EOF
    $(git diff-tree --no-commit-id --name-only -r "$merge_oid")
    EOF
    if [ "$zig_changed" -eq 1 ]; then
        next_sync="just install-dev"
    else
        next_sync="just sync-dev-ff"
    fi

    common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
    main_root="${common_dir%/.git}"
    top_dir=$(git rev-parse --path-format=absolute --show-toplevel)

    echo "Merged PR #$pr_num: $pr_url"
    echo "State:       MERGED ($merged_at)"
    echo "Base <- Head: dev <- $head_ref"
    echo "Squash SHA:  $merge_oid (1 parent, verified on origin/dev $origin_dev)"
    echo "Next (root): cd $main_root && $next_sync"
    if [ "$top_dir" != "$main_root" ]; then
        echo "Cleanup:     cd $main_root && git worktree remove $top_dir && git branch -D $head_ref"
    else
        echo "Cleanup:     git branch -D $head_ref"
    fi

# Fast-forward the clean root dev checkout to origin/dev without rebuilding.
sync-dev-ff: verify-hooks
    #!/bin/sh
    set -eu
    if [ "$(git branch --show-current)" != dev ] || [ -n "$(git status --porcelain)" ]; then
        echo "Run this from the clean root checkout on dev." >&2
        exit 1
    fi
    git fetch origin dev --prune
    ahead=$(git rev-list --count origin/dev..HEAD)
    if [ "$ahead" -ne 0 ]; then
        echo "Local dev has $ahead commit(s) not on origin/dev. Move them to a topic branch and open a PR." >&2
        exit 1
    fi
    git merge --ff-only origin/dev
    if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/dev)" ]; then
        echo "Local dev does not match origin/dev." >&2
        exit 1
    fi
    echo "Local dev fast-forwarded to origin/dev ($(git rev-parse --short HEAD))."

# Install the exact clean dev tip atomically. Keep provider hooks and the Rust supervisor intact.
install-dev: sync-dev-ff
    just zig-install

zig-install: zig-pin
    #!/usr/bin/env bash
    set -euo pipefail
    [[ -z $(git status --porcelain) ]] || { echo "Commit your changes before installing." >&2; exit 1; }
    revision=$(git rev-parse --short=12 HEAD)
    (cd zig && zig build -Doptimize=debug -Drevision="$revision")
    bin="$HOME/.local/bin"
    mkdir -p "$bin"
    tmp=$(mktemp "$bin/.agent.XXXXXXXX")
    trap 'rm -f "$tmp"' EXIT
    install -m755 zig/zig-out/bin/agent "$tmp"
    "$tmp" --version | grep -F -- "-dev+g$revision (zig debug)"
    mv -f "$tmp" "$bin/agent"
    [[ $(command -v agent) == "$bin/agent" ]] || { echo "$bin/agent is shadowed on PATH." >&2; exit 1; }
    cmp zig/zig-out/bin/agent "$(command -v agent)"
    agent --version

# Explicitly switch back to the Rust CLI and matching supervisor.
rust-install-dev: sync-dev-ff
    #!/bin/sh
    set -eu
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

# Realign dev after a reviewed squash promotion via the protected sync-dev workflow on main.
sync-dev: verify-hooks
    #!/usr/bin/env bash
    set -euo pipefail
    repo=tylergannon/agent-harness

    if [[ $(git branch --show-current) != dev || -n $(git status --porcelain) ]]; then
        echo "Run this from a clean dev worktree." >&2
        exit 1
    fi

    git fetch origin +refs/heads/main:refs/remotes/origin/main +refs/heads/dev:refs/remotes/origin/dev
    main=$(git rev-parse refs/remotes/origin/main)
    remote_dev=$(git rev-parse refs/remotes/origin/dev)
    local_dev=$(git rev-parse HEAD)
    main_tree=$(git rev-parse "$main^{tree}")

    for dev in "$local_dev" "$remote_dev"; do
        if ! git merge-base --is-ancestor "$dev" "$main" &&
            [[ $(git rev-parse "$dev^{tree}") != "$main_tree" ]]; then
            echo "dev has changes outside main. Integrate main while preserving pending work." >&2
            exit 1
        fi
    done

    if [[ $remote_dev != "$main" ]]; then
        gh api "repos/$repo/contents/.github/workflows/sync-dev.yml?ref=$main" --silent || {
            echo "Install .github/workflows/sync-dev.yml on main before dispatching sync-dev." >&2
            exit 1
        }
        request=$(uuidgen 2>/dev/null || python3 -c 'import uuid; print(uuid.uuid4())')
        title="Sync dev to main ($request)"
        gh api "repos/$repo/dispatches" \
            -f event_type=sync-dev \
            -f "client_payload[request]=$request" \
            -f "client_payload[main]=$main" \
            -f "client_payload[dev]=$remote_dev"
        run_id=
        for ((i=0; i<60; i++)); do
            run_id=$(gh run list -R "$repo" -w sync-dev.yml -e repository_dispatch --limit 40 --json databaseId,displayTitle |
                jq -r --arg title "$title" '.[] | select(.displayTitle==$title) | .databaseId')
            [[ -z $run_id ]] || break
            sleep 3
        done
        [[ -n $run_id ]] || { echo "No hosted sync-dev run found for $request." >&2; exit 1; }
        url="https://github.com/$repo/actions/runs/$run_id"
        echo "Hosted dev sync: $url"
        if ! gh run watch -R "$repo" "$run_id" --exit-status --compact --interval 5; then
            echo "Hosted sync-dev workflow failed: $url" >&2
            exit 1
        fi
        [[ $(gh run view -R "$repo" "$run_id" --json headSha --jq .headSha) == "$main" ]] || {
            echo "Hosted sync-dev workflow ran from a different main revision ($url)." >&2
            exit 1
        }
    fi

    git fetch origin +refs/heads/main:refs/remotes/origin/main +refs/heads/dev:refs/remotes/origin/dev
    if [[ $(git rev-parse refs/remotes/origin/dev) != "$main" ]]; then
        echo "origin/dev does not match origin/main ($main) after sync-dev." >&2
        exit 1
    fi
    git reset --keep "$main"
    for ref in HEAD origin/main origin/dev; do
        test "$(git rev-parse "$ref")" = "$main" || { echo "$ref moved during sync." >&2; exit 1; }
    done
    echo "Synced HEAD, origin/dev, and origin/main to $main."

# Qualify the exact dev head using protected workflows and trusted local provider logins.
qualify sha implementation="zig":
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
    implementation="$2"
    case "$implementation" in
        zig) just zig-pin ;;
        rust) command -v leaks >/dev/null || { echo 'Run on the trusted macOS provider host.' >&2; exit 1; } ;;
        *) echo 'Expected zig or rust.' >&2; exit 1 ;;
    esac
    gh api "repos/$repo/contents/.github/workflows/qualify.yml?ref=$base" --silent ||
        { echo 'Install the qualification workflow on main before the first dispatch.' >&2; exit 1; }
    request=$(uuidgen)
    title="Qualify $candidate ($request)"
    gh api "repos/$repo/dispatches" -f event_type=qualify -f "client_payload[implementation]=$implementation" -f "client_payload[candidate]=$candidate" -f "client_payload[request]=$request"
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

    echo "Implementation $implementation" >> "$report"
    if [[ $implementation == zig ]]; then
        just dist-smoke | tee -a "$report"
        echo "Record live provider evidence separately before promotion." | tee -a "$report"
    else
        just rust-dist-smoke | tee -a "$report"
        just rust-smoke live | tee -a "$report"
        just rust-resources | tee /dev/stderr | awk '/^(Startup peak RSS|Pi post-close RSS)|0 leaks for 0 total leaked bytes/{print}' >> "$report"
    fi
    gh run watch -R "$repo" "$run_id" --exit-status --compact --interval 15
    [[ $(gh run view -R "$repo" "$run_id" --json headSha --jq .headSha) == "$base" ]] ||
        { echo 'Hosted workflow ran from a different main revision.' >&2; exit 1; }
    # Admission, three native CI targets, four security jobs and both CodeQL analyses.
    # A successful workflow can contain skipped jobs.
    # The initial main revision invokes the same Just targets through ci / rust.
    prefix="ci / rust"
    if [[ $implementation == zig ]] && gh api "repos/$repo/contents/.github/workflows/zig-ci.yml?ref=$base" --silent 2>/dev/null; then
        prefix="zig / zig"
    fi
    gh api --paginate --slurp "repos/$repo/actions/runs/$run_id/jobs?per_page=100" |
        jq -e --arg prefix "$prefix" '[.[].jobs[] | select(.conclusion=="success") | .name] as $jobs |
          ($jobs | length == 10) and (["ubuntu-latest","ubuntu-24.04-arm","macos-latest"] |
          all(. as $os | $jobs | index($prefix + " (" + $os + ")") != null))' >/dev/null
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
    if [[ $implementation == zig ]]; then
        mv "$report" "$records/zig-$tree.txt"
        echo "Zig automated qualification passed. Attach live evidence and $records/zig-$tree.txt before promotion."
        exit 0
    fi
    prior_report="$records/$(git rev-parse "$base^{tree}").txt"
    if [[ -f $prior_report ]]; then
        echo "Last qualified main on this host ($base):" | tee -a "$report"
        grep -E '^(Startup peak RSS|Pi post-close RSS)' "$prior_report" | sed 's/^/Previous: /' | tee -a "$report"
    else
        echo 'First measurement for this main tree on this host. Review against the documented resource baseline.' | tee -a "$report"
    fi
    mv "$report" "$records/$tree.txt"
    echo "Qualification checks passed. Promotion PR evidence: $records/$tree.txt"

# Reproduce catalog artifacts using only the checked-in snapshot.
catalog-generate:
    cd go && GOWORK=off go run ./internal/modelcataloggen generate ..

catalog-check:
    cd go && GOWORK=off go run ./internal/modelcataloggen check ..

# Refresh the shared snapshot and all its consumers together.
catalog-refresh:
    cd go && GOWORK=off go run ./internal/modelcataloggen refresh ..

# Prepare an unpublished release on an already qualified and promoted main tree.
zig-stage:
    #!/usr/bin/env bash
    set -euo pipefail
    sha=$(git rev-parse HEAD)
    tree=$(git rev-parse 'HEAD^{tree}')
    [[ -z $(git status --porcelain) ]]
    [[ $(gh api repos/tylergannon/agent-harness/git/ref/heads/main --jq .object.sha) == "$sha" ]]
    record="$(git rev-parse --path-format=absolute --git-common-dir)/qualification/zig-$tree.txt"
    test -s "$record" || { echo "Missing qualification record $record" >&2; exit 1; }
    version=$(sed -n 's/^    \.version = "\([^"]*\)",$/\1/p' zig/build.zig.zon)
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    gh release create "zig/v$version" --target "$sha" --draft --title "Agent Harness Zig $version" --notes-file zig/CHANGELOG.md
    gh api repos/tylergannon/agent-harness/dispatches -f event_type=zig-stage -f "client_payload[sha]=$sha"

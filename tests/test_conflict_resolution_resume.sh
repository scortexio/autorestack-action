#!/bin/bash
#
# Tests for the conflict-resolved continuation path (continue_after_resolution).
#
# Focus: the run that resumes after a user pushes a conflict resolution must
# recover its state from the marker left in the conflict comment, and must NOT
# mutate the PR when the recorded state no longer applies (no marker, or the user
# manually retargeted the base). A previous version re-derived the base pull
# request from the target branch, which made it sensitive to humans doing
# unexpected things such as changing the base branch manually.

set -ueo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
fail() { echo "❌ $1"; exit 1; }
ok() { echo "✅ $1"; PASS=$((PASS+1)); }

# Build a configurable gh mock in a temp dir. It records every invocation to
# $CALLS and is driven by env vars set per scenario:
#   MOCK_LABELS         newline-separated labels returned by `pr view --json labels`
#   MOCK_COMMENTS_FILE  file served as the body of our own PR comments
#   MOCK_LABELS_FAIL    set to 1 to make `pr view --json labels` fail
#   MOCK_PR_LIST_FAIL   set to 1 to make the `gh api` PR listing fail
#   MOCK_OTHER_PRS      JSON array of the open PRs based on the old base
# The PR's base branch is not mocked: the script must take it from PR_BASE
# (event payload), so a baseRefName query is an unhandled call and fails.
make_mock_gh() {
    local dir="$1"
    cat > "$dir/mock_gh.sh" <<'EOF'
#!/bin/bash
set -ueo pipefail
echo "gh $*" >> "$CALLS"
if [[ "$1 $2" == "pr view" ]]; then
    case "$*" in
        *--json\ labels*)
            [[ "${MOCK_LABELS_FAIL:-}" == 1 ]] && { echo "mock gh: labels API down" >&2; exit 1; }
            printf '%s\n' "${MOCK_LABELS:-}";;
        *) echo "unhandled pr view: $*" >&2; exit 1;;
    esac
elif [[ "$1 $2" == "api graphql" ]]; then
    # The comments file stands for our own comments only, so the query must
    # restrict itself to those.
    [[ "$*" == *viewerDidAuthor* ]] || { echo "comments query must filter by viewerDidAuthor" >&2; exit 1; }
    cat "${MOCK_COMMENTS_FILE:-/dev/null}"
elif [[ "$1 $2" == "pr comment" ]]; then
    cat >/dev/null  # consume the -F - body
elif [[ "$1 $2" == "pr edit" ]]; then
    :
elif [[ "$1" == "api" && "$2" == */pulls/[0-9]* ]]; then
    jq -r "$4" <<<"{\"stack\": ${MOCK_STACK:-null}}"
elif [[ "$1" == "api" ]]; then
    [[ "${MOCK_PR_LIST_FAIL:-}" == 1 ]] && { echo "mock gh: pr list API down" >&2; exit 1; }
    while [[ "$1" != --jq ]]; do shift; done
    jq -r "$2" <<<"${MOCK_OTHER_PRS:-[]}"
elif [[ "$1 $2" == "label create" ]]; then
    :
else
    echo "unhandled gh: $*" >&2; exit 1
fi
EOF
    chmod +x "$dir/mock_gh.sh"
}

make_mock_git() {
    local dir="$1"
    cat > "$dir/mock_git.sh" <<'EOF'
#!/bin/bash
set -ueo pipefail
echo "git $*" >> "$CALLS"
exec git "$@"
EOF
    chmod +x "$dir/mock_git.sh"
}

# Set up a fresh repo with a bare origin so real pushes are observable.
setup_repo() {
    WORK=$(mktemp -d)
    ORIGIN=$(mktemp -d)
    git init -q --bare "$ORIGIN"
    git init -q -b main "$WORK"
    cd "$WORK"
    git config user.email t@e.com && git config user.name t
    git remote add origin "$ORIGIN"

    echo base > f.txt && git add f.txt && git commit -qm initial
    SQUASH=$(git rev-parse HEAD)            # the squash commit lives on main/target
    git push -q origin main

    git checkout -q -b parent && git push -q origin parent   # merged parent branch
    git checkout -q -b child                                  # the PR under resolution
    echo child >> f.txt && git add f.txt && git commit -qm child
    git push -q origin child
    CHILD_BEFORE=$(git rev-parse child)
    CALLS="$WORK/calls.log"; : > "$CALLS"
    MOCK_DIR=$(mktemp -d)
    make_mock_gh "$MOCK_DIR"
    make_mock_git "$MOCK_DIR"
}

run_resume() {
    env ACTION_MODE=conflict-resolved PR_BRANCH=child PR_NUMBER=5 PR_BASE="$PR_BASE" \
        GITHUB_REPOSITORY=tester/repo \
        GH="$MOCK_DIR/mock_gh.sh" GIT="$MOCK_DIR/mock_git.sh" \
        MOCK_LABELS="$MOCK_LABELS" MOCK_LABELS_FAIL="${MOCK_LABELS_FAIL:-}" \
        MOCK_COMMENTS_FILE="$MOCK_COMMENTS_FILE" CALLS="$CALLS" \
        MOCK_PR_LIST_FAIL="${MOCK_PR_LIST_FAIL:-}" MOCK_OTHER_PRS="${MOCK_OTHER_PRS:-}" \
        MOCK_STACK="${MOCK_STACK:-}" \
        bash "$ROOT_DIR/update-pr-stack.sh" >"$WORK/out.log" 2>&1 || echo "EXIT=$?" >>"$WORK/out.log"
}

marker() { # base target squash
    printf '<!-- autorestack-state: base=%s target=%s squash=%s -->' "$1" "$2" "$3"
}

# ---------------------------------------------------------------------------
echo "### Scenario A: user manually retargeted the base -> no mutation"
setup_repo
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="spark"   # human changed it; marker says parent
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "remove-label autorestack-needs-conflict-resolution" "$CALLS" || fail "A: label not removed"
grep -q "gh pr comment" "$CALLS" || fail "A: no explanatory comment posted"
grep -q -- "--base" "$CALLS" && fail "A: base must NOT be edited"
[[ "$(git -C "$WORK" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "A: child branch was mutated"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "A: child was pushed"
ok "A: manual retarget detected, no branch mutation, label removed"

# ---------------------------------------------------------------------------
echo "### Scenario A2: PR is in a GitHub native stack -> left alone"
setup_repo
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH"; } > "$MOCK_COMMENTS_FILE"
MOCK_STACK='{"number": 7}'
run_resume
unset MOCK_STACK

grep -q "gh pr \|git push" "$CALLS" && fail "A2: a stacked PR must not be touched"
ok "A2: stacked PR left alone"

# ---------------------------------------------------------------------------
echo "### Scenario B: no state marker -> no mutation"
setup_repo
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### some old conflict comment with no marker"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "remove-label autorestack-needs-conflict-resolution" "$CALLS" || fail "B: label not removed"
grep -q -- "--base" "$CALLS" && fail "B: base must NOT be edited"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "B: child was pushed"
ok "B: missing marker handled, no branch mutation, label removed"

# ---------------------------------------------------------------------------
echo "### Scenario C: base matches and target exists -> resume, push before base before label"
setup_repo
# Make child already contain target(main) + squash so update_direct_target is a
# no-op and we exercise the push/retarget/label ordering directly.
git -C "$WORK" merge -q --no-edit main
git -C "$WORK" push -q origin child
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"   # matches marker -> not a manual retarget
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q -- "git push origin child" "$CALLS" || fail "C: child not pushed"
grep -q -- "pr edit 5 --base main" "$CALLS" || fail "C: base not retargeted to main"
grep -q "remove-label autorestack-needs-conflict-resolution" "$CALLS" || fail "C: label not removed"
push_line=$(grep -n -- "git push origin child" "$CALLS" | head -1 | cut -d: -f1)
base_line=$(grep -n -- "--base main" "$CALLS" | head -1 | cut -d: -f1)
label_line=$(grep -n "remove-label" "$CALLS" | head -1 | cut -d: -f1)
[[ "$push_line" -lt "$base_line" ]] || fail "C: push must come before base edit"
[[ "$base_line" -lt "$label_line" ]] || fail "C: base edit must come before label removal"
ok "C: resume pushes, retargets base, then removes label"

# ---------------------------------------------------------------------------
echo "### Scenario D: recorded target branch is gone -> give up cleanly"
setup_repo
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"   # matches marker -> not a manual retarget
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent ghost-target "$SQUASH"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "remove-label autorestack-needs-conflict-resolution" "$CALLS" || fail "D: label not removed"
grep -q "gh pr comment" "$CALLS" || fail "D: no explanatory comment posted"
grep -q -- "--base" "$CALLS" && fail "D: base must NOT be edited"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "D: child was pushed"
ok "D: missing target detected, no branch mutation, label removed"

# ---------------------------------------------------------------------------
echo "### Scenario E: malformed state marker -> internal error, die without touching the PR"
setup_repo
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; echo '<!-- autorestack-state: base=parent target=main -->'; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "EXIT=1" "$WORK/out.log" || fail "E: run must die on a malformed marker"
grep -q "remove-label" "$CALLS" && fail "E: label must stay on"
grep -q "gh pr comment" "$CALLS" && fail "E: no PR comment for an internal error"
grep -q -- "--base" "$CALLS" && fail "E: base must NOT be edited"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "E: child was pushed"
ok "E: malformed marker dies, PR untouched, label kept"

# ---------------------------------------------------------------------------
echo "### Scenario F: recorded base branch is gone -> give up cleanly, no crash"
setup_repo
# Advance main with the squash commit so the child is not already up to date and
# the resume would actually reach the merge step.
git checkout -q main
echo squash > s.txt && git add s.txt && git commit -qm squash
SQUASH2=$(git rev-parse main)
git push -q origin main
git checkout -q child
# The kept parent branch was deleted (auto-delete head branches left enabled, or
# manual deletion). Before the up-front check, the resume tried to merge the
# missing ref, failed `git merge --abort` because no merge was in progress, and
# exited nonzero after re-posting a misleading conflict comment and the label,
# repeating on every push.
git push -q origin ":parent"
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"   # matches marker -> not a manual retarget
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH2"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "EXIT=" "$WORK/out.log" && fail "F: script exited nonzero: $(cat "$WORK/out.log")"
grep -q "remove-label autorestack-needs-conflict-resolution" "$CALLS" || fail "F: label not removed"
grep -q -- "add-label" "$CALLS" && fail "F: conflict label must NOT be re-added"
grep -q "gh pr comment" "$CALLS" || fail "F: no explanatory comment posted"
grep -q -- "--base" "$CALLS" && fail "F: base must NOT be edited"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "F: child was pushed"
ok "F: missing base branch detected, no crash, label removed"

# ---------------------------------------------------------------------------
echo "### Scenario G: reading the PR comments fails -> fail the run, keep the label"
setup_repo
# An API failure must not pass for "no state marker": that path removes the
# conflict label and permanently cancels the auto-resume. Fail loudly instead,
# so the label stays on and the next push retries.
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"
MOCK_COMMENTS_FILE="$WORK/does-not-exist"   # makes the mock gh fail on the comments query
run_resume

grep -q "EXIT=" "$WORK/out.log" || fail "G: run should have failed"
grep -q "remove-label" "$CALLS" && fail "G: label must NOT be removed on an API failure"
grep -q "gh pr comment" "$CALLS" && fail "G: no comment must be posted on an API failure"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "G: child was pushed"
ok "G: comments API failure fails the run and keeps the resume armed"

# ---------------------------------------------------------------------------
echo "### Scenario H: reading the labels fails -> fail the run, do nothing"
setup_repo
# An API failure must not pass for "no conflict label": that ends the run
# green without resuming anything.
MOCK_LABELS=""
MOCK_LABELS_FAIL=1
PR_BASE="parent"
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH"; } > "$MOCK_COMMENTS_FILE"
run_resume
MOCK_LABELS_FAIL=""

grep -q "EXIT=" "$WORK/out.log" || fail "H: run should have failed, not ended green"
grep -q "remove-label" "$CALLS" && fail "H: label must NOT be touched on an API failure"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "H: child was pushed"
ok "H: labels API failure fails the run instead of skipping the resume"

# ---------------------------------------------------------------------------
echo "### Scenario I: listing the other PRs fails -> keep the old base branch"
setup_repo
# Same successful-resume setup as scenario C, but the PR listing that decides
# whether the old base branch can be deleted fails. Answering "no other PRs"
# there would delete the branch under them.
git -C "$WORK" merge -q --no-edit main
git -C "$WORK" push -q origin child
MOCK_LABELS="autorestack-needs-conflict-resolution"
MOCK_LABELS_FAIL=""
PR_BASE="parent"
MOCK_PR_LIST_FAIL=1
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH"; } > "$MOCK_COMMENTS_FILE"
run_resume
MOCK_PR_LIST_FAIL=""

grep -q "EXIT=" "$WORK/out.log" || fail "I: run should have failed"
git -C "$ORIGIN" rev-parse --verify -q parent >/dev/null || fail "I: old base branch was deleted on an API failure"
grep -q -- "push origin :parent" "$CALLS" && fail "I: deletion must not be attempted"
ok "I: PR-listing API failure keeps the old base branch"

# ---------------------------------------------------------------------------
echo "### Scenario J: head lacks the squash commit -> re-post the comment, keep the label"
setup_repo
# The pushed resolution does not contain the squash commit: the user pushed
# early, or followed an old-format comment (a prior action version) whose
# resolution never folds it in. Advance main with a commit the child lacks so
# the ancestry check fails.
git checkout -q main
echo squash > s.txt && git add s.txt && git commit -qm squash
SQUASH2=$(git rev-parse main)
git push -q origin main
git checkout -q child
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"   # matches marker -> not a manual retarget
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH2"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "EXIT=1" "$WORK/out.log" || fail "J: run must fail while the PR is unresolved"
grep -q "gh pr comment" "$CALLS" || fail "J: conflict comment not re-posted"
grep -q -- "add-label autorestack-needs-conflict-resolution" "$CALLS" || fail "J: conflict label not kept"
grep -q "remove-label" "$CALLS" && fail "J: label must NOT be removed"
grep -q -- "--base" "$CALLS" && fail "J: base must NOT be edited"
[[ "$(git -C "$ORIGIN" rev-parse child)" == "$CHILD_BEFORE" ]] || fail "J: child was pushed"
ok "J: unresolved head re-posts the conflict comment and keeps the label armed"

# ---------------------------------------------------------------------------
echo "### Scenario K: head merged the target but not the old base's tip -> re-post, keep the label"
setup_repo
# The parent got a review commit after the child forked, removing a line. The
# user resolved with a plain merge of main: the head contains the squash commit
# but not the parent's tip, and the removed line is back in the child.
git checkout -q parent
echo kept > p.txt && echo removed-in-review > r.txt && git add p.txt r.txt && git commit -qm "parent"
git push -q origin parent
git checkout -q child
git merge -q --no-edit parent
git checkout -q parent
git rm -q r.txt && git commit -qm "review: remove line"
git push -q origin parent
git checkout -q main
git merge -q --squash parent && git commit -qm "Squash merge parent"
SQUASH2=$(git rev-parse main)
git push -q origin main
git checkout -q child
git merge -q --no-edit main
git cat-file -e child:r.txt || fail "K: setup must bring the removed line back"
git push -q origin child
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH2"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "EXIT=1" "$WORK/out.log" || fail "K: run must fail while the PR is unresolved"
grep -q "gh pr comment" "$CALLS" || fail "K: conflict comment not re-posted"
grep -q "remove-label" "$CALLS" && fail "K: label must NOT be removed"
grep -q -- "--base" "$CALLS" && fail "K: base must NOT be edited"
ok "K: plain merge of the target is not accepted as a resolution"

# ---------------------------------------------------------------------------
echo "### Scenario L: another open PR still based on the old base -> keep it"
setup_repo
# The other PR has no conflict label: the squash-merge run updated its head
# but died before retargeting it. Deleting the old base would close it.
git -C "$WORK" merge -q --no-edit main
git -C "$WORK" push -q origin child
MOCK_LABELS="autorestack-needs-conflict-resolution"
PR_BASE="parent"
MOCK_OTHER_PRS='[{"number": 6}]'
MOCK_COMMENTS_FILE="$WORK/comments.txt"
{ echo "### conflict"; echo; marker parent main "$SQUASH"; } > "$MOCK_COMMENTS_FILE"
run_resume

grep -q "EXIT=" "$WORK/out.log" && fail "L: run should succeed"
git -C "$ORIGIN" rev-parse --verify -q parent >/dev/null || fail "L: old base branch was deleted under an open PR"
grep -q "still the base of #6" "$WORK/out.log" || fail "L: log does not name the PR keeping the branch"
ok "L: old base branch kept while an unlabeled PR still targets it"

echo
echo "All conflict-resume tests passed 🎉 ($PASS scenarios)"

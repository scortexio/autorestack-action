#!/bin/bash
#
# When GitHub refuses to retarget one child PR, the action must still retarget
# the other children, fail the run, and keep the merged branch: deleting it
# would close the child that is still based on it.

set -ueo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

fail() { echo "❌ $1"; exit 1; }
ok() { echo "✅ $1"; }

WORK=$(mktemp -d)
ORIGIN=$(mktemp -d)
MOCK_DIR=$(mktemp -d)
git init -q --bare "$ORIGIN"
git init -q -b main "$WORK"
cd "$WORK"
git config user.email t@e.com && git config user.name t
git remote add origin "$ORIGIN"

echo base > f.txt && git add f.txt && git commit -qm initial
git checkout -q -b parent
echo parent > p.txt && git add p.txt && git commit -qm parent
MERGED_TIP=$(git rev-parse parent)
for CHILD in child1 child2; do
    git checkout -q -b "$CHILD" parent
    echo "$CHILD" > "$CHILD.txt" && git add "$CHILD.txt" && git commit -qm "$CHILD"
done
git checkout -q main
git merge -q --squash parent && git commit -qm "Squash merge parent"
SQUASH_COMMIT=$(git rev-parse main)
git push -q origin main parent child1 child2

cat > "$MOCK_DIR/gh" <<'EOF'
#!/bin/bash
echo "gh $*" >> "$CALLS"
if [[ "$1" == "api" ]]; then printf '2 child1\n3 child2\n'; fi
if [[ "$1 $2 $3" == "pr edit 2" ]]; then echo "GraphQL:  (updatePullRequest)" >&2; exit 1; fi
EOF
chmod +x "$MOCK_DIR/gh"

RC=0
env SQUASH_COMMIT="$SQUASH_COMMIT" MERGED_BRANCH=parent MERGED_TIP="$MERGED_TIP" \
    TARGET_BRANCH=main PR_NUMBER=1 GH="$MOCK_DIR/gh" CALLS="$MOCK_DIR/calls.log" \
    bash "$ROOT_DIR/update-pr-stack.sh" >"$MOCK_DIR/out.log" 2>&1 || RC=$?

grep -q "pr edit 3 --base main" "$MOCK_DIR/calls.log" || fail "child2 must be retargeted after child1 is refused"
[[ "$RC" -ne 0 ]] || fail "the run must fail when a retarget is refused"
git -C "$ORIGIN" rev-parse --verify -q parent >/dev/null || fail "parent branch must be kept"
ok "refused retarget: other child retargeted, run failed, parent branch kept"

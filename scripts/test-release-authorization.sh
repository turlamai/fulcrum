#!/usr/bin/env bash
# Offline authorization tests: real temporary Git commits and mocked gh API.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
check="$ROOT/scripts/check-release-authorization.sh"
bash -n "$check"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/repo"
cat > "$tmp/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  */commits/*/pulls*) printf '%s\n' "$TEST_PRS";;
  */pulls/*/files*) printf '%s\n' "$TEST_FILES";;
  *) exit 2;;
esac
MOCK
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_REPO=example/project
cd "$tmp/repo"
git init -q
git config user.name test
git config user.email test@example.invalid
printf '0.1.0\n' > VERSION
git add VERSION
git commit -qm initial
printf '0.1.1\n' > VERSION
git commit -qam version
export GITHUB_SHA="$(git rev-parse HEAD)"
export TEST_FILES=VERSION
row() { printf '%s\t%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4" "$5"; }
export TEST_PRS="$(row 1 "$GITHUB_SHA" main release/v0.1.1 "$GH_REPO")"
good="$TEST_PRS"
pass() { bash "$check" VERSION >/dev/null 2>&1 || { echo "authorization: expected pass: $1"; exit 1; }; }
fail() { if bash "$check" VERSION >/dev/null 2>&1; then echo "authorization: expected refusal: $1"; exit 1; fi; }
pass version-bump
TEST_PRS='' fail direct-push
TEST_PRS="$(row 1 "$GITHUB_SHA" main feature/example "$GH_REPO")" fail ordinary-pr
TEST_PRS="$(row 1 "$GITHUB_SHA" main release/v0.1.2 "$GH_REPO")" fail wrong-version
TEST_PRS="$(row 1 "$(git rev-parse HEAD^)" main release/v0.1.1 "$GH_REPO")" fail wrong-sha
TEST_PRS="$(row 1 "$GITHUB_SHA" dev release/v0.1.1 "$GH_REPO")" fail wrong-base
TEST_PRS="$(row 1 "$GITHUB_SHA" main release/v0.1.1 fork/project)" fail fork
TEST_PRS="$(printf '%s\n%s' "$good" "$good")" fail ambiguous-pr
TEST_FILES=README.md fail missing-version-file
mkdir -p .github
printf '0.1.1\n' > .github/release-recovery
git add .github/release-recovery
git commit -qm recovery
export GITHUB_SHA="$(git rev-parse HEAD)"
export TEST_PRS="$(row 2 "$GITHUB_SHA" main release/v0.1.1-recovery "$GH_REPO")"
export TEST_FILES=.github/release-recovery
pass recovery
TEST_FILES=README.md fail missing-marker
TEST_PRS="$(row 2 "$GITHUB_SHA" main release/v0.1.1 "$GH_REPO")" fail unchanged-version
git commit --allow-empty -qm replay
export GITHUB_SHA="$(git rev-parse HEAD)"
export TEST_PRS="$(row 3 "$GITHUB_SHA" main release/v0.1.1-recovery "$GH_REPO")"
fail replay-marker
echo 'release authorization: version bump, recovery and refusal tests passed'

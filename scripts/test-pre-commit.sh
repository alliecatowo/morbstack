#!/usr/bin/env bash
# Regression tests for scripts/git-hooks/pre-commit staged-file checks.
# Runs entirely in an isolated temporary git repository without installing or
# modifying local git hooks.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRE_COMMIT="${SCRIPT_DIR}/git-hooks/pre-commit"

if [ ! -f "$PRE_COMMIT" ]; then
	echo "FAIL: missing pre-commit hook at ${PRE_COMMIT}" >&2
	exit 1
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
	rm -rf "$TMP_DIR"
}
trap cleanup EXIT

REPO_DIR="${TMP_DIR}/repo"
BIN_DIR="${TMP_DIR}/bin"
LOG_FILE="${TMP_DIR}/calls.log"
Z_PAD_INDEX="${TMP_DIR}/z_pad.index"
A_PAD_INDEX="${TMP_DIR}/a_pad.index"
STAGE_INDEX="${TMP_DIR}/stage.index"

mkdir -p "${REPO_DIR}/mac" "${REPO_DIR}/guest/morbinit" "$BIN_DIR"
git -C "$REPO_DIR" init -q
git -C "$REPO_DIR" -c user.name="Test" -c user.email="test@example.com" \
	-c commit.gpgsign=false commit --allow-empty --no-verify -q -m "init"
EMPTY_BLOB="$(git -C "$REPO_DIR" hash-object -w --stdin </dev/null)"

cat > "${BIN_DIR}/swift" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'swift %s\n' "$*" >> "$PRE_COMMIT_TEST_LOG"
EOF

cat > "${BIN_DIR}/cargo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'cargo %s\n' "$*" >> "$PRE_COMMIT_TEST_LOG"
EOF

chmod +x "${BIN_DIR}/swift" "${BIN_DIR}/cargo"

generate_pad_index() {
	local out_file="$1"
	local prefix="$2"
	local i
	: > "$out_file"
	for ((i = 1; i <= 3000; i++)); do
		printf '100644 blob %s\t%s/dir_%04d/filler_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx_%04d.txt\n' \
			"$EMPTY_BLOB" "$prefix" "$i" "$i" >> "$out_file"
	done
}

generate_pad_index "$Z_PAD_INDEX" "z_pad"
generate_pad_index "$A_PAD_INDEX" "a_pad"

CURRENT_TEST=""
tests_run=0

begin_test() {
	CURRENT_TEST="$1"
	tests_run=$((tests_run + 1))
	git -C "$REPO_DIR" read-tree HEAD
	: > "$LOG_FILE"
	: > "$STAGE_INDEX"
}

append_index_entries() {
	local relpath
	for relpath in "$@"; do
		printf '100644 blob %s\t%s\n' "$EMPTY_BLOB" "$relpath" >> "$STAGE_INDEX"
	done
}

apply_stage_index() {
	if [ -s "$STAGE_INDEX" ]; then
		git -C "$REPO_DIR" update-index --index-info < "$STAGE_INDEX"
	fi
}

run_hook() {
	local expected_exit="$1"
	local actual_exit=0
	(
		cd "$REPO_DIR"
		PATH="${BIN_DIR}:${PATH}" PRE_COMMIT_TEST_LOG="$LOG_FILE" bash "$PRE_COMMIT" >/dev/null
	) || actual_exit=$?
	if [ "$actual_exit" -ne "$expected_exit" ]; then
		echo "FAIL (${CURRENT_TEST}): expected exit ${expected_exit}, got ${actual_exit}" >&2
		exit 1
	fi
}

assert_called() {
	local pattern="$1"
	if ! grep -Fqx "$pattern" "$LOG_FILE"; then
		echo "FAIL (${CURRENT_TEST}): expected command not recorded: ${pattern}" >&2
		cat "$LOG_FILE" >&2
		exit 1
	fi
}

assert_not_called() {
	local prefix="$1"
	if grep -Fq "$prefix" "$LOG_FILE"; then
		echo "FAIL (${CURRENT_TEST}): unexpected command matching '${prefix}' was recorded" >&2
		cat "$LOG_FILE" >&2
		exit 1
	fi
}

assert_staged_bytes_gt() {
	local min_bytes="$1"
	local staged_file="${TMP_DIR}/staged.txt"
	local raw_bytes
	local staged_bytes
	git -C "$REPO_DIR" diff --cached --name-only --diff-filter=ACMR > "$staged_file"
	raw_bytes="$(wc -c < "$staged_file")"
	staged_bytes="${raw_bytes//[[:space:]]/}"
	if [ "$staged_bytes" -le "$min_bytes" ]; then
		echo "FAIL (${CURRENT_TEST}): expected >${min_bytes} staged bytes, got ${staged_bytes}" >&2
		exit 1
	fi
}

# 1. Empty staged-file list
begin_test "empty staged-file list"
run_hook 0
assert_not_called "swift "
assert_not_called "cargo "

# 2. Nonmatching staged-file list
begin_test "nonmatching staged-file list"
append_index_entries \
	"README.md" \
	"docs/design/README.md" \
	"dist/CROSS_COMPILE.md" \
	"mac/Sources/MorbstackAppCore/App.swift.bak" \
	"mac/Package.resolved" \
	"other/mac/File.swift" \
	"other/guest/morbinit/src/main.rs" \
	"guest/morbinit-extra/src/main.rs"
apply_stage_index
run_hook 0
assert_not_called "swift "
assert_not_called "cargo "

# 3. Matching Swift staged file
begin_test "matching Swift staged file"
append_index_entries "mac/Sources/MorbstackAppCore/App.swift" "README.md"
apply_stage_index
run_hook 0
assert_called "swift build --package-path mac --build-tests"
assert_not_called "cargo "

# 4. Matching Swift staged file with spaces
begin_test "matching Swift staged file with spaces"
append_index_entries "mac/Sources/My Dir/App View.swift"
apply_stage_index
run_hook 0
assert_called "swift build --package-path mac --build-tests"
assert_not_called "cargo "

# 5. Matching Rust staged file
begin_test "matching Rust staged file"
append_index_entries "guest/morbinit/src/main.rs"
apply_stage_index
run_hook 0
assert_called "cargo build --quiet"
assert_called "cargo fmt -- --check"
assert_not_called "swift "

# 6. Matching both Swift and Rust staged files
begin_test "matching both Swift and Rust"
append_index_entries "mac/Package.swift" "guest/morbinit/Cargo.toml"
apply_stage_index
run_hook 0
assert_called "swift build --package-path mac --build-tests"
assert_called "cargo build --quiet"
assert_called "cargo fmt -- --check"

# 7. Large (>128KB) nonmatching staged-file list
begin_test "large nonmatching staged-file list"
cp "$Z_PAD_INDEX" "$STAGE_INDEX"
apply_stage_index
assert_staged_bytes_gt 131072
run_hook 0
assert_not_called "swift "
assert_not_called "cargo "

# 8. Large (>128KB) early-matching Swift staged-file list (SIGPIPE hazard under pipefail)
begin_test "large early-matching Swift staged-file list"
cp "$Z_PAD_INDEX" "$STAGE_INDEX"
append_index_entries "mac/a.swift"
apply_stage_index
assert_staged_bytes_gt 131072
run_hook 0
assert_called "swift build --package-path mac --build-tests"
assert_not_called "cargo "

# 9. Large (>128KB) early-matching Rust staged-file list (SIGPIPE hazard under pipefail)
begin_test "large early-matching Rust staged-file list"
cp "$Z_PAD_INDEX" "$STAGE_INDEX"
append_index_entries "guest/morbinit/a.rs"
apply_stage_index
assert_staged_bytes_gt 131072
run_hook 0
assert_called "cargo build --quiet"
assert_called "cargo fmt -- --check"
assert_not_called "swift "

# 10. Large (>128KB) early-matching Swift + Rust staged-file list
begin_test "large early-matching Swift and Rust staged-file list"
cp "$Z_PAD_INDEX" "$STAGE_INDEX"
append_index_entries "mac/a.swift" "guest/morbinit/a.rs"
apply_stage_index
assert_staged_bytes_gt 131072
run_hook 0
assert_called "swift build --package-path mac --build-tests"
assert_called "cargo build --quiet"
assert_called "cargo fmt -- --check"

# 11. Large (>128KB) late-matching Swift + Rust staged-file list
begin_test "large late-matching Swift and Rust staged-file list"
cp "$A_PAD_INDEX" "$STAGE_INDEX"
append_index_entries "mac/z.swift" "guest/morbinit/z.rs"
apply_stage_index
assert_staged_bytes_gt 131072
run_hook 0
assert_called "swift build --package-path mac --build-tests"
assert_called "cargo build --quiet"
assert_called "cargo fmt -- --check"

echo "PASS: all ${tests_run} pre-commit staged-file tests passed"

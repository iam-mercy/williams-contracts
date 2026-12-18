#!/usr/bin/env bash
# check-markdown-links.sh
#
# Offline relative-file and heading-anchor checker for maintained Markdown.
#
# Scans maintained Markdown documents for relative file links and heading
# fragments, resolving them against the containing document. Fails with a
# non-zero exit code and a clear report when a local file or anchor is missing.
#
# Usage:
#   .github/scripts/check-markdown-links.sh            # check maintained docs
#   .github/scripts/check-markdown-links.sh --self-test # run fixture self-tests
#
# Exit codes:
#   0  all links valid (or self-tests passed)
#   1  broken links/anchors found (or self-tests failed)
#   2  usage / environment error

set -euo pipefail

# ---------------------------------------------------------------------------
# Maintained Markdown documents to check.
# ---------------------------------------------------------------------------
MAINTAINED_DOCS=(
  "README.md"
  "CONTRIBUTING.md"
  "CHANGELOG.md"
  "SECURITY.md"
  "spec/README.md"
  "drips wave backlog.md"
)

# ---------------------------------------------------------------------------
# Exemptions: narrow, documented list for HISTORICAL EXTERNAL references only.
#
# Each entry is a literal substring of a link target that is intentionally
# allowed to be broken. These must only cover historical external references
# (e.g. links to artifacts that no longer exist upstream) and must NOT be used
# to silence broken local files or anchors. Keep this list as small as possible
# and add a comment explaining each entry.
# ---------------------------------------------------------------------------
EXEMPTIONS=(
  # Historical external reference to a removed upstream workflow artifact.
  # (Add entries here only with a documented justification.)
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# URL-decode a percent-encoded string (e.g. %20 -> space).
url_decode() {
  local input="$1"
  local out=""
  local i=0
  local len=${#input}
  while (( i < len )); do
    local ch="${input:i:1}"
    if [[ "$ch" == "%" ]] && (( i + 2 < len )); then
      local hex="${input:i+1:2}"
      if [[ "$hex" =~ ^[0-9A-Fa-f]{2}$ ]]; then
        local decoded
        decoded=$(printf "\\x$hex")
        out+="$decoded"
        i=$(( i + 3 ))
        continue
      fi
    fi
    out+="$ch"
    i=$(( i + 1 ))
  done
  printf '%s' "$out"
}

# GitHub-style slugify for a single heading line.
# Lowercase, strip punctuation (keep Unicode letters/digits, spaces, hyphens,
# underscores), spaces -> hyphens. Retains accented and non-Latin characters so
# Unicode heading fragments resolve correctly.
slugify() {
  local text="$1"
  # Trim leading/trailing whitespace.
  text="${text#"${text%%[![:space:]]*}"}"
  text="${text%"${text##*[![:space:]]}"}"
  # Lowercase.
  text="${text,,}"
  # Remove characters that are not Unicode letters/digits, space, hyphen, or
  # underscore. Uses a UTF-8 aware locale so accented and non-Latin letters are
  # preserved.
  text=$(LC_ALL=C.UTF-8 printf '%s' "$text" | LC_ALL=C.UTF-8 sed -E 's/[^[:alnum:] _-]//g')
  # Spaces -> hyphens.
  text="${text// /-}"
  printf '%s' "$text"
}

# Cache of collected anchor sets keyed by resolved target path, valid for the
# duration of a single script run. Repeated links to the same document reuse
# the cached anchor set instead of re-parsing the file.
declare -A ANCHOR_CACHE=()

# Build the set of valid anchors for a Markdown file, one per line.
# Accounts for duplicate headings by appending -1, -2, etc.
# Also recognizes explicit HTML anchors: <a name="..."> and id="...".
collect_anchors() {
  local file="$1"
  local -A seen=()
  local line heading slug count

  # Heading anchors.
  while IFS= read -r line; do
    # ATX headings: 1-6 leading #, then a space.
    if [[ "$line" =~ ^(#{1,6})[[:space:]]+(.*)$ ]]; then
      heading="${BASH_REMATCH[2]}"
      # Strip trailing closing hashes.
      heading=$(printf '%s' "$heading" | sed -E 's/[[:space:]]+#+[[:space:]]*$//')
      slug=$(slugify "$heading")
      if [[ -n "${seen[$slug]:-}" ]]; then
        count="${seen[$slug]}"
        seen[$slug]=$(( count + 1 ))
        printf '%s-%s\n' "$slug" "$count"
      else
        seen[$slug]=1
        printf '%s\n' "$slug"
      fi
    fi
  done < "$file"

  # Explicit HTML anchors: <a name="..."> and id="...".
  grep -oE '<a[[:space:]]+name="[^"]+"' "$file" 2>/dev/null \
    | sed -E 's/.*name="([^"]+)"/\1/' || true
  grep -oE 'id="[^"]+"' "$file" 2>/dev/null \
    | sed -E 's/id="([^"]+)"/\1/' || true
}

# Return the anchor set for a file, collecting it at most once per run.
get_anchors() {
  local file="$1"
  if [[ -z "${ANCHOR_CACHE[$file]+x}" ]]; then
    ANCHOR_CACHE[$file]=$(collect_anchors "$file")
  fi
  printf '%s\n' "${ANCHOR_CACHE[$file]}"
}

# Check whether a target is exempt.
is_exempt() {
  local target="$1"
  local entry
  for entry in "${EXEMPTIONS[@]}"; do
    if [[ -n "$entry" && "$target" == *"$entry"* ]]; then
      return 0
    fi
  done
  return 1
}

# Extract link targets from a Markdown file.
# Emits one target per line: inline links [text](target) and reference-style
# definitions [id]: target. Skips images and bare autolinks.
extract_links() {
  local file="$1"
  # Inline links: [text](target) — capture the target inside parentheses.
  # Use grep -oE to find all occurrences.
  grep -oE '\]\([^)]+\)' "$file" 2>/dev/null \
    | sed -E 's/^\]\(//; s/\)$//' || true
  # Reference-style definitions: [id]: target
  grep -oE '^[[:space:]]*\[[^]]+\]:[[:space:]]+[^[:space:]]+' "$file" 2>/dev/null \
    | sed -E 's/^[[:space:]]*\[[^]]+\]:[[:space:]]+//' || true
}

# Check a single Markdown file. Returns 0 if all links valid, 1 otherwise.
check_file() {
  local file="$1"
  local dir
  dir=$(dirname "$file")
  local failed=0
  local target path fragment decoded_path resolved

  while IFS= read -r target; do
    [[ -z "$target" ]] && continue

    # Skip external URLs and mailto.
    case "$target" in
      http://*|https://*|mailto:*|tel:*|ftp://*)
        continue
        ;;
    esac

    # Skip pure in-page anchors handled below.
    # Split target into path and fragment.
    path="$target"
    fragment=""
    if [[ "$target" == *"#"* ]]; then
      path="${target%%#*}"
      fragment="${target#*#}"
    fi

    # Decode percent-encoding in the path.
    decoded_path=$(url_decode "$path")

    # Resolve relative path against the containing document's directory.
    if [[ -z "$decoded_path" ]]; then
      resolved="$file"
    elif [[ "$decoded_path" == /* ]]; then
      resolved="$decoded_path"
    else
      resolved="$dir/$decoded_path"
    fi

    # Check file existence (only if a path was given).
    if [[ -n "$decoded_path" ]]; then
      if [[ ! -e "$resolved" ]]; then
        if is_exempt "$target"; then
          continue
        fi
        printf 'BROKEN FILE: %s -> %s (resolved: %s)\n' "$file" "$target" "$resolved" >&2
        failed=1
        continue
      fi
    fi

    # Check fragment anchor if present.
    if [[ -n "$fragment" ]]; then
      # Only check anchors in Markdown files.
      if [[ "$resolved" == *.md ]]; then
        local decoded_fragment
        decoded_fragment=$(url_decode "$fragment")
        if ! get_anchors "$resolved" | grep -qxF "$decoded_fragment"; then
          if is_exempt "$target"; then
            continue
          fi
          printf 'BROKEN ANCHOR: %s -> %s (missing #%s in %s)\n' \
            "$file" "$target" "$decoded_fragment" "$resolved" >&2
          failed=1
        fi
      fi
    fi
  done < <(extract_links "$file")

  return "$failed"
}

# ---------------------------------------------------------------------------
# Main check mode
# ---------------------------------------------------------------------------
run_check() {
  local overall=0
  local doc

  for doc in "${MAINTAINED_DOCS[@]}"; do
    if [[ ! -f "$doc" ]]; then
      printf 'MISSING DOCUMENT: %s\n' "$doc" >&2
      overall=1
      continue
    fi
    if ! check_file "$doc"; then
      overall=1
    fi
  done

  # Also check docs/**/*.md if present.
  if [[ -d "docs" ]]; then
    while IFS= read -r doc; do
      [[ -z "$doc" ]] && continue
      if ! check_file "$doc"; then
        overall=1
      fi
    done < <(find docs -type f -name '*.md' | sort)
  fi

  return "$overall"
}

# ---------------------------------------------------------------------------
# Self-test mode: verify slugify and fragment resolution against fixtures,
# including accented and non-Latin headings with percent-encoded fragments.
# ---------------------------------------------------------------------------
run_self_test() {
  local failed=0
  local tmpdir
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN

  # Fixture document with accented and non-Latin headings.
  cat > "$tmpdir/fixture.md" <<'EOF'
# Café Résumé

# 日本語の見出し

# Über Straße

See [cafe](#caf%C3%A9-r%C3%A9sum%C3%A9) and [jp](#%E6%97%A5%E6%9C%AC%E8%AA%9E%E3%81%AE%E8%A6%8B%E5%87%BA%E3%81%97) and [uber](#%C3%BCber-stra%C3%9Fe).
EOF

  if ! check_file "$tmpdir/fixture.md"; then
    printf 'SELF-TEST FAILED: Unicode heading fragments did not resolve\n' >&2
    failed=1
  fi

  # Negative fixture: a fragment that should not resolve.
  cat > "$tmpdir/broken.md" <<'EOF'
# Café

See [missing](#caf%C3%A9-missing).
EOF

  if check_file "$tmpdir/broken.md" 2>/dev/null; then
    printf 'SELF-TEST FAILED: broken Unicode fragment unexpectedly resolved\n' >&2
    failed=1
  fi

  if (( failed == 0 )); then
    printf 'Self-tests passed.\n'
  fi
  return "$failed"
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
case "${1:-}" in
  --self-test)
    run_self_test
    ;;
  "")
    run_check
    ;;
  *)
    printf 'Usage: %s [--self-test]\n' "$0" >&2
    exit 2
    ;;
esac

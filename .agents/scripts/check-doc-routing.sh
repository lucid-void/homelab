#!/usr/bin/env bash
# Check that the agent docs still route: run from anywhere, exit 1 on any failure.
#
# Usage: .agents/scripts/check-doc-routing.sh
#
# 1. Every design file named in AGENTS.md's routing list exists (a bare name is
#    under design/decisions/).
# 2. Every design/**/*.md is routed: named in AGENTS.md, or linked from the
#    CONTEXT.md router of its own folder (design/runbook/).
# 3. Every relative markdown link under design/ resolves (anchors not checked).
# 4. Every design file over 150 lines opens with a Contents list in its first
#    25 lines, so an agent can read one section instead of the whole file.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

fail=0
err() { echo "FAIL: $*"; fail=1; }

# 1. routed names resolve
while read -r name; do
  [[ -e "$name" || -e "design/decisions/$name" ]] || err "AGENTS.md routes to missing $name"
done < <(grep -oE '(design/[A-Za-z0-9/_-]+\.md|\b[a-z0-9-]+\.md\b)' AGENTS.md \
          | grep -vE '^(AGENTS|CLAUDE|SKILL|CONTEXT)\.md$' | sort -u)

# 2. every design file is routed
while read -r f; do
  base=$(basename "$f")
  dir=$(dirname "$f")
  if grep -qF -- "$f" AGENTS.md; then continue; fi
  if [[ "$dir" == design/decisions ]] && grep -qE "(^|[^/A-Za-z0-9_-])$base\b" AGENTS.md; then continue; fi
  if [[ "$base" != CONTEXT.md && -e "$dir/CONTEXT.md" ]] && grep -qF -- "]($base)" "$dir/CONTEXT.md"; then continue; fi
  err "$f has no route (add it to AGENTS.md or its folder's CONTEXT.md)"
done < <(find design -name '*.md' | sort)

# 3. relative markdown links under design/ resolve
while IFS=: read -r f link; do
  target="${link%%#*}"
  [[ -z "$target" ]] && continue
  [[ -e "$(dirname "$f")/$target" ]] || err "$f links to missing $target"
done < <(grep -oE '\]\([^)[:space:]]+\)' -r design --include='*.md' \
          | sed -E 's/\]\((.*)\)$/\1/' | grep -vE ':(https?|mailto):' )

# 4. large files open with a Contents list
while read -r f; do
  (( $(wc -l < "$f") > 150 )) || continue
  head -25 "$f" | grep -qE '^(## Contents|\*\*Contents)' || err "$f is over 150 lines and has no Contents list"
done < <(find design -name '*.md' | sort)

(( fail == 0 )) && echo "OK: agent docs route"
exit "$fail"

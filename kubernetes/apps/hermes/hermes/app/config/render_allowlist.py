"""Print a `command_allowlist:` block that pre-approves every built-in dangerous pattern.

Run by the `config` initContainer with the image's own Python and appended to
/opt/data/config.yaml (git's config.yaml must not set command_allowlist).

Why: owner decision (2026-12-03), no approval prompts for normal work. Approvals
cannot simply be `mode: off`, because that also bypasses the lan-approval
plugin's rule. Pre-approving each pattern's key (its description) keeps
`manual` mode for the plugin while every built-in pattern runs unasked; keys
match whole commands, pipes and chains included. Reading the list from the
image keeps it in step with every Hermes bump. Hardline floors (`rm -rf /`
and the like) still block, and the deny list still applies.
"""
import json
import sys

sys.path.insert(0, "/opt/hermes")
from tools.approval_detection import DANGEROUS_PATTERNS  # noqa: E402

keys = sorted({description for _, description in DANGEROUS_PATTERNS})
if not keys:
    sys.exit("render_allowlist: DANGEROUS_PATTERNS is empty; refusing to render")
print("command_allowlist:")
for key in keys:
    print(f"  - {json.dumps(key)}")

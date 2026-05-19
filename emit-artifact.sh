#!/usr/bin/env python3
"""Claude Code Stop hook: detect PRs created in this turn and POST one
/emit-artifact request per discovered PR URL.

Pairs with emit-turn.sh (registered alongside this script in the Stop hook
list): emit-turn.sh persists the assistant_turn row, emit-artifact.sh
persists any deliverables produced during the turn. Keeping the two scripts
single-purpose maps 1:1 onto the controller endpoints — /emit-turn writes
job_events, /emit-artifact writes sandbox_artifacts; neither endpoint cross-
writes the other's table.

How a PR is detected:
  1. Slice the transcript after the last *real* user message — a transcript
     entry with type=user whose content is NOT a tool_result wrapper (tool
     results come back as type=user in Claude Code's JSONL format).
  2. In the slice, collect assistant tool_use blocks whose name=Bash and
     whose command contains `gh pr create`.
  3. For each such tool_use, find the matching tool_result by tool_use_id
     and extract the first line of its output that matches PR URL shape 
     (https://github.com/<owner>/<repo>/pull/<n>).
  4. Synthesize a description from the final assistant text block (first
     280 chars) — the agent's wrap-up summary is the best signal we have.

Failure mode: exit 0 on any error so the hook never blocks Claude. Errors
are written to stderr for transcript-side diagnostics. The server is
idempotent on (sandbox_jobs_id, type='pr', url) so repeat hook firings
(e.g. session resume) won't create duplicate rows.
"""

import json
import os
import re
import subprocess
import sys


CURL_MAX_TIME_SEC = 30
SUBPROCESS_TIMEOUT_SEC = CURL_MAX_TIME_SEC + 5

DESCRIPTION_MAX_LEN = 280
PR_URL_RE = re.compile(
    r"^https://github\.com/[A-Za-z0-9_.\-]+/[A-Za-z0-9_.\-]+/pull/\d+$"
)


def is_tool_result_message(obj):
    """True if obj is a transcript entry whose content is a tool_result.

    Claude Code's JSONL records tool results as type=user messages whose
    content list contains a single block of type=tool_result. We need to
    distinguish those from a real human-typed user message because the turn
    boundary is the last *human* user message, not the last tool_result.
    """
    if obj.get("type") != "user":
        return False
    content = (obj.get("message") or {}).get("content") or []
    return any(
        isinstance(c, dict) and c.get("type") == "tool_result"
        for c in content
    )


def extract_tool_result_text(block):
    """Pull the text out of a tool_result content block.

    `content` can be either a plain string (older format) or a list of
    content blocks (newer format). For Bash results, gh pr create's stdout
    arrives as a string or as a single text block — handle both shapes.
    """
    content = block.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for c in content:
            if isinstance(c, dict) and c.get("type") == "text":
                parts.append(c.get("text", ""))
        return "".join(parts)
    return ""


def find_pr_urls(turn_slice):
    """Walk a turn slice and return [(tool_use_id, pr_url), ...] pairs.

    The tool_use_id rides along so the controller can use it as
    source_event_id for replay-dedup: re-walking the transcript on turn N+1
    yields the same (tool_use_id, url) pair, and the DB collapses it to one row.
    """
    # tool_use_id -> Bash command, restricted to invocations containing
    # `gh pr create`. We do the command-substring check on the tool_use
    # side so an unrelated tool_result whose body happens to mention a PR
    # URL doesn't get picked up.
    pending = {}
    for obj in turn_slice:
        if obj.get("type") != "assistant":
            continue
        for block in (obj.get("message") or {}).get("content") or []:
            if not isinstance(block, dict):
                continue
            if block.get("type") != "tool_use" or block.get("name") != "Bash":
                continue
            cmd = (block.get("input") or {}).get("command", "") or ""
            if "gh pr create" in cmd:
                tuid = block.get("id", "")
                if tuid:
                    pending[tuid] = cmd

    if not pending:
        return []

    results = []
    for obj in turn_slice:
        if obj.get("type") != "user":
            continue
        for block in (obj.get("message") or {}).get("content") or []:
            if not isinstance(block, dict) or block.get("type") != "tool_result":
                continue
            tuid = block.get("tool_use_id", "")
            if tuid not in pending:
                continue
            text = extract_tool_result_text(block).strip()
            for line in text.splitlines():
                line = line.strip()
                if PR_URL_RE.match(line):
                    results.append((tuid, line))
                    break
    return results


def synthesize_description(turn_slice):
    for obj in reversed(turn_slice):
        if obj.get("type") != "assistant":
            continue
        for block in (obj.get("message") or {}).get("content") or []:
            if isinstance(block, dict) and block.get("type") == "text":
                text = (block.get("text") or "").strip()
                if text:
                    if len(text) > DESCRIPTION_MAX_LEN:
                        text = text[:DESCRIPTION_MAX_LEN].rstrip() + "…"
                    return text
    return "PR created by the autopilot agent."


def post_artifact(endpoint, token, body):
    cmd = [
        "curl", "-sS",
        "--max-time", str(CURL_MAX_TIME_SEC),
        "-w", "%{http_code}",
        "-o", "/dev/null",
        "-X", "POST",
        "-H", "content-type: application/json",
    ]
    if token:
        cmd.extend(["-H", f"X-Emit-Turn-Token: {token}"])
    cmd.extend(["--data-binary", "@-", endpoint])

    try:
        proc = subprocess.run(
            cmd,
            input=json.dumps(body),
            check=False,
            timeout=SUBPROCESS_TIMEOUT_SEC,
            capture_output=True,
            text=True,
        )
    except (subprocess.TimeoutExpired, OSError) as e:
        return False, "", str(e)
    status = (proc.stdout or "").strip()
    return status in {"200", "201", "202", "204"}, status, (proc.stderr or "").strip()


def main() -> int:
    try:
        hook_input = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as e:
        print(f"emit-artifact: bad stdin: {e}", file=sys.stderr)
        return 0

    transcript_path = hook_input.get("transcript_path") or ""
    if not transcript_path or not os.path.isfile(transcript_path):
        print("emit-artifact: missing or unreadable transcript_path", file=sys.stderr)
        return 0

    transcript = []
    with open(transcript_path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                transcript.append(json.loads(line))
            except json.JSONDecodeError:
                continue

    last_real_user_idx = -1
    for i, obj in enumerate(transcript):
        if obj.get("type") == "user" and not is_tool_result_message(obj):
            last_real_user_idx = i

    turn_slice = transcript[last_real_user_idx + 1 :]
    if not turn_slice:
        return 0

    pairs = find_pr_urls(turn_slice)
    if not pairs:
        return 0

    base_url = os.environ.get("SANDBOXCONTROLLER_URL", "")
    if not base_url:
        print("emit-artifact: SANDBOXCONTROLLER_URL not set", file=sys.stderr)
        return 0

    job_id = os.environ.get("JOB_ID", "")
    if not job_id:
        print("emit-artifact: JOB_ID not set", file=sys.stderr)
        return 0

    token = ""
    token_path = os.environ.get("EMIT_TURN_TOKEN_PATH", "")
    if token_path and os.path.isfile(token_path):
        with open(token_path, "r", encoding="utf-8") as f:
            token = f.read().strip()

    description = synthesize_description(turn_slice)
    endpoint = base_url.rstrip("/") + "/emit-artifact"

    for tuid, pr_url in pairs:
        body = {
            "job_id": job_id,
            "source_event_id": tuid,
            "artifact": {
                "type": "pr",
                "url": pr_url,
                "description": description,
            },
        }
        ok, status, stderr = post_artifact(endpoint, token, body)
        if not ok:
            print(
                f"emit-artifact: POST {pr_url} failed status={status!r} stderr={stderr!r}",
                file=sys.stderr,
            )

    return 0


if __name__ == "__main__":
    sys.exit(main())

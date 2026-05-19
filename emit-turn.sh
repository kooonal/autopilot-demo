#!/usr/bin/env python3
"""Claude Code Stop hook: POST the just-completed turn to sandboxcontroller.

Body fields:
  - result_line: the JSON payload stored as job_events.event_json for the
    assistant_turn row. Read by arizeweb's SandboxJobDetailPage, which only
    cares about {type, result, is_error}.

This script is one of two Stop hooks; emit-artifact.sh runs alongside it
and handles deliverables (PRs) discovered in the turn's transcript. The
two are deliberately single-purpose — /emit-turn writes job_events and
/emit-artifact writes sandbox_artifacts, with no cross-table writes from
either endpoint.

Any failure exits 0 so this hook never blocks Claude.
"""

import json
import os
import sys
import urllib.error
import urllib.request


# KEEP IN SYNC with SandboxLogPath in go/pkg/sandboxcontroller/reconciler/exec.go.
LOG_PATH = "/home/sandbox/sandbox.log"
LOG_PREFIX = "[emit-turn] "

# PID 1 in the sandbox container is `sleep infinity`. Tee'ing prefixed lines to
# its stdout/stderr fds surfaces them in `kubectl logs <sandbox-pod>` without
# needing a sidecar or `kubectl exec ... cat`.
POD_STDOUT = "/proc/1/fd/1"
POD_STDERR = "/proc/1/fd/2"


class _PrefixTee:
    """Line-buffered tee that prepends ``prefix`` to each newline-terminated
    line, then fans the line out to every stream. Partial writes (no trailing
    newline) accumulate in an internal buffer and are flushed on flush().
    Per-stream write failures are swallowed so a closed pod fd can't break
    log emission to the file."""

    def __init__(self, prefix, *streams):
        self._prefix = prefix
        self._streams = [s for s in streams if s is not None]
        self._buf = ""

    def write(self, data):
        if not data:
            return 0
        self._buf += data
        while "\n" in self._buf:
            line, self._buf = self._buf.split("\n", 1)
            self._emit(self._prefix + line + "\n")
        return len(data)

    def flush(self):
        if self._buf:
            self._emit(self._prefix + self._buf)
            self._buf = ""
        for s in self._streams:
            try:
                s.flush()
            except Exception:
                pass

    def _emit(self, line):
        for s in self._streams:
            try:
                s.write(line)
            except Exception:
                pass


def _try_open(path, mode):
    try:
        return open(path, mode, encoding="utf-8", buffering=1)
    except OSError:
        return None


def _setup_combined_log() -> None:
    logf = _try_open(LOG_PATH, "a")
    pod_out = _try_open(POD_STDOUT, "w")
    pod_err = _try_open(POD_STDERR, "w")
    sys.stdout = _PrefixTee(LOG_PREFIX, sys.stdout, logf, pod_out)
    sys.stderr = _PrefixTee(LOG_PREFIX, sys.stderr, logf, pod_err)


def main() -> int:
    url = os.environ.get("SANDBOXCONTROLLER_URL")
    if not url:
        print("[ERROR] emit-turn: SANDBOXCONTROLLER_URL not set")
        return 0

    token_path = os.environ.get("EMIT_TURN_TOKEN_PATH")

    if token_path and os.path.isfile(token_path):
        with open(token_path, "r", encoding="utf-8") as f:
            token = f.read().strip()
    else:
        print(
            "[ERROR] emit-turn: EMIT_TURN_TOKEN_PATH not set or file is empty", 
        )
        return 0

    try:
        hook_input = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as e:
        print(f"[ERROR] emit-turn: bad stdin: {e}")
        return 0

    transcript_path = hook_input.get("transcript_path") or ""
    session_id = hook_input.get("session_id") or ""
    if not transcript_path or not os.path.isfile(transcript_path):
        print("[ERROR] emit-turn: missing or unreadable transcript_path")
        return 0

    # Walk the transcript; collect the assistant messages that came after the
    # most recent user message — that's "this turn".
    transcript = []
    try:
        with open(transcript_path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    transcript.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
    except Exception as e:
        print(f"[ERROR] emit-turn: failed reading transcript: {e}")
        return 0

    last_user_idx = -1
    for i, obj in enumerate(transcript):
        if obj.get("type") == "user":
            last_user_idx = i

    turn_assistants = [
        obj for obj in transcript[last_user_idx + 1 :] if obj.get("type") == "assistant"
    ]
    if not turn_assistants:
        return 0

    # result_line: the payload SandboxJobDetailPage.getEventContent() reads.
    # It consumes {type, uuid, result, is_error}; join `result` text across
    # every assistant in the turn so a trailing tool-use-only message doesn't
    # blank the UI summary.
    text_parts = []
    for a in turn_assistants:
        for c in (a.get("message") or {}).get("content") or []:
            if isinstance(c, dict) and c.get("type") == "text":
                text_parts.append(c.get("text", ""))
    last_msg = turn_assistants[-1].get("message") or {}
    payload_uuid = turn_assistants[-1].get("uuid", "")
    result_payload = {
        "type": "result",
        "uuid": payload_uuid,
        "result": "\n\n".join(text_parts),
        "is_error": last_msg.get("stop_reason") == "error",
    }

    body = {
        "session_id": session_id,
        "job_id": os.environ.get("JOB_ID", ""),
        "sandbox_id": os.environ.get("SANDBOX_ID", ""),
        "result_line": json.dumps(result_payload),
    }

    endpoint = url.rstrip("/") + "/emit-turn"
    headers = {
        "content-type": "application/json",
        "X-Emit-Turn-Token": token,
    }

    try:
        req = urllib.request.Request(
            endpoint,
            data=json.dumps(body).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=10):
            pass
    except urllib.error.HTTPError as e:
        print(f"[ERROR] emit-turn: http error: {e.code} {e.reason}")
    except urllib.error.URLError as e:
        print(f"[ERROR] emit-turn: url error: {e.reason}")
    except Exception as e:
        print(f"[ERROR] emit-turn: request failed: {e}")

    print(f"[SUCCESS] emit-turn: writing payload: {payload_uuid}")
    return 0


if __name__ == "__main__":
    _setup_combined_log()
    sys.exit(main())

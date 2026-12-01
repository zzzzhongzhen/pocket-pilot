#!/usr/bin/env python3
"""PreToolUse hook: 拦截破坏性 Git 命令并强制人工确认 (force_ask)。"""

import json
import re
import sys

# 允许 git 与子命令之间出现全局参数（如 -C <dir> / -c key=val / --no-pager）
GIT_PREFIX = r"\bgit\b(?:\s+(?:-[A-Za-z]\s+\S+|--[a-z-]+(?:=\S+)?))*\s+"

DESTRUCTIVE_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("git reset", re.compile(GIT_PREFIX + r"reset\b")),
    ("git clean", re.compile(GIT_PREFIX + r"clean\b")),
    ("git restore", re.compile(GIT_PREFIX + r"restore\b")),
    ("git checkout -- / .", re.compile(GIT_PREFIX + r"checkout\b[^\n;|&]*(?:\s--\s|\s\.(?:\s|$))")),
    ("git push --force / -f", re.compile(GIT_PREFIX + r"push\b[^\n;|&]*(?:\s-f\b|\s--force(?:-with-lease)?\b)")),
    ("git branch -D", re.compile(GIT_PREFIX + r"branch\b[^\n;|&]*\s-D\b")),
    ("git rebase", re.compile(GIT_PREFIX + r"rebase\b")),
    ("git stash drop / clear", re.compile(GIT_PREFIX + r"stash\s+(?:drop|clear)\b")),
    ("git filter-branch / filter-repo", re.compile(GIT_PREFIX + r"filter-(?:branch|repo)\b")),
]


def main() -> None:
    try:
        payload = json.load(sys.stdin)
    except Exception:
        # 解析失败时采取 fail-safe：要求人工确认而非静默放行
        print(json.dumps({"decision": "force_ask", "reason": "Hook 解析输入失败，需人工确认。"}, ensure_ascii=False))
        return

    args = payload.get("toolCall", {}).get("args", {})
    command = args.get("CommandLine") or args.get("command") or ""

    for label, pattern in DESTRUCTIVE_PATTERNS:
        if pattern.search(command):
            print(
                json.dumps(
                    {
                        "decision": "force_ask",
                        "reason": f"检测到破坏性 Git 操作（{label}），需要人工确认后才可执行。",
                    },
                    ensure_ascii=False,
                )
            )
            return

    print(json.dumps({"decision": "allow"}))


if __name__ == "__main__":
    main()

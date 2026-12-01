---
name: m-verify
description: >-
  Use this skill when finishing a module or milestone in PocketPilot to run automated checks
  (pytest, flutter analyze, flutter test) and produce a concise verification checklist.
---

# Milestone & Module Verification

Run the appropriate verification commands before declaring any PocketPilot task complete.

## Steps

1. **Backend Verification** (when `backend/` was modified):
   ```bash
   cd /Users/zhongzhen/Desktop/pocket-pilot/backend
   uv run pytest -v
   ```
   - Confirm 0 failures and verify no secrets leaked into tracked files (`git status` / `git diff`).
2. **Flutter Verification** (when `app/` was modified):
   ```bash
   export PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
   cd /Users/zhongzhen/Desktop/pocket-pilot/app
   flutter analyze && flutter test
   ```
   - Confirm 0 analyzer errors and all unit tests pass.
3. **Manual Smoke Reminder**:
   - If SSE or LangGraph changed, provide the exact `curl -N` command to test streaming output live.
   - If native bridge / on-device AI / permissions changed, remind the user to verify on physical iPhone `Zz` (not just simulator).
4. **Pitfall Check**:
   - If any unexpected failure occurred during verification and was fixed, activate the `log-pitfall` skill to record it.

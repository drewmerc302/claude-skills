#!/bin/bash
# stall-watcher: LaunchAgent, runs every 5 min.
# Alerts via iMessage when an ARMED overnight run goes quiet — i.e. likely
# stalled on a permission prompt — and REVIVES a run whose lead process died
# hard (crash, kill, OOM: armed, quiet, pid gone, no live park).
#
# v2: multi-session. Armed state is per-session: ~/.claude/overnight-armed-<sid>
# (written by the /overnight kickoff skill, removed on completion/stop). Loops
# every armed session independently — one session parked/stalled doesn't mask
# or false-positive another session running in a different project/terminal.
# A live park for that session (park-state-<sid>.json within reset+grace)
# suppresses alerts for it: parked-quiet is fine, stalled-quiet is not.
#
# v3: hard-death watchdog. The kickoff skill now writes 3 lines to the armed
# file: <epoch> / <lead claude pid> / <run cwd>. If a quiet session's lead pid
# is dead, the watcher resumes the session non-interactively with a
# reconcile-the-ledger prompt instead of just alerting. Old 1-line armed files
# degrade to alert-only. ONE auto-revive per armed session per run — the
# .revive-attempted flag is only cleared by the skill's disarm step, never by
# activity, so a crash-revive-crash loop can't ping-pong all night.
#
# v4: no more hourly false alarms from an idle session that was never
# disarmed (a run that turned into an interactive session, a Remote Control
# session left open). Two changes:
#  - Activity is the timestamp of the last real user/assistant turn in the
#    transcript, not the file's mtime. An idle session keeps appending
#    untimestamped bookkeeping lines (title, mode, bridge state) and idle
#    compactions; under mtime each one reset the alert flag, so the same idle
#    session re-alerted every time it went quiet again.
#  - Expiry. A session armed for more than MAX_ARMED_H hours that has gone
#    quiet is disarmed with one final text instead of a stall alert or a
#    revive. A live run that keeps working is never expired.

CLAUDE_DIR="${STALL_WATCHER_CLAUDE_DIR:-$HOME/.claude}"   # test seam
QUIET_MIN=25     # minutes without a real turn that count as a stall
PARK_GRACE=900   # seconds past park reset before quiet counts as stall again
MAX_ARMED_H=24   # quiet sessions armed longer than this are disarmed, not alerted
CLAUDE_BIN="${STALL_WATCHER_CLAUDE_BIN:-claude}"   # test seam
NOW=$(date +%s)

# Epoch of the last real turn in a transcript, or nothing. Reads only the tail
# (transcripts reach tens of MB); `fromjson?` skips a half-written last line.
# Compaction summaries are user entries too, but not activity.
last_turn_epoch() {
    tail -n 400 "$1" 2>/dev/null | jq -R -r '
        fromjson?
        | select(.type == "user" or .type == "assistant")
        | select((.isCompactSummary // false) | not)
        | .timestamp // empty
        | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601' 2>/dev/null | tail -1
}

REVIVE_PROMPT="REVIVED BY HARD-DEATH WATCHDOG: your previous overnight session process died. Before doing anything else, reconcile docs/overnight-gates/ledger.md against git status and git log per ~/.claude/skills/overnight/SKILL.md — stale IN_FLIGHT or VERIFIED rows must be corrected to match reality first. Then continue the run from the ledger's true state. All overnight rules still apply, including the completion/disarm protocol."

shopt -s nullglob
for ARMED in "$CLAUDE_DIR"/overnight-armed-*; do
    SID="${ARMED##*overnight-armed-}"
    PARK_STATE="$CLAUDE_DIR/park-state-$SID.json"
    ALERT_FLAG="$CLAUDE_DIR/.stall-alerted-$SID"
    REVIVE_FLAG="$CLAUDE_DIR/.revive-attempted-$SID"

    if [ -f "$PARK_STATE" ]; then
        RESET=$(jq -r '.reset_epoch // 0' "$PARK_STATE" 2>/dev/null || echo 0)
        [ "$NOW" -lt "$((RESET + PARK_GRACE))" ] && continue
    fi

    # This session's own transcript file is named <sid>.jsonl somewhere under
    # projects/ — check it, not "any transcript anywhere" (that masked a
    # stalled session behind an active unrelated one pre-v2). If the sid shows
    # up under more than one project, the most recently written copy wins.
    TRANSCRIPT=$(find "$CLAUDE_DIR/projects" -name "${SID}.jsonl" -exec stat -f '%m %N' {} + 2>/dev/null \
        | sort -rn | head -1 | cut -d' ' -f2-)
    LAST_TURN=""
    [ -n "$TRANSCRIPT" ] && LAST_TURN=$(last_turn_epoch "$TRANSCRIPT")
    if [ -n "$LAST_TURN" ] && [ "$((NOW - LAST_TURN))" -lt "$((QUIET_MIN * 60))" ]; then
        rm -f "$ALERT_FLAG"   # NOT the revive flag — one auto-revive per run
        continue
    fi

    # Quiet too long while armed and not (freshly) parked. Armed so long ago
    # that this is no longer an overnight run (it was never disarmed): expire
    # it with one text, instead of alerting or reviving a day-old session.
    ARMED_AT=$(sed -n '1p' "$ARMED" 2>/dev/null)
    case "$ARMED_AT" in
        ''|*[!0-9]*) ARMED_AT=$(stat -f %m "$ARMED" 2>/dev/null || echo "$NOW") ;;
    esac
    if [ "$((NOW - ARMED_AT))" -gt "$((MAX_ARMED_H * 3600))" ]; then
        rm -f "$ARMED" "$ALERT_FLAG" "$REVIVE_FLAG"
        "$CLAUDE_DIR/scripts/imessage-self.sh" "⌛ Claude overnight run (session ${SID:0:8}): armed over ${MAX_ARMED_H} h ago and now quiet, so the stall watcher disarmed it. If it is still a live overnight run, re-arm it from that session with ~/.claude/scripts/arm-overnight.sh." 2>/dev/null
        continue
    fi

    # Decide: dead or stalled?
    LEAD_PID=$(sed -n '2p' "$ARMED" 2>/dev/null)
    RUN_CWD=$(sed -n '3p' "$ARMED" 2>/dev/null)

    LEAD_DEAD=0
    if [ -n "$LEAD_PID" ]; then
        COMM=$(ps -o comm= -p "$LEAD_PID" 2>/dev/null | xargs basename 2>/dev/null)
        # pid gone, or recycled to some unrelated process -> the lead is dead
        if [ "$COMM" != "claude" ] && [ "$COMM" != "node" ]; then
            LEAD_DEAD=1
        fi
    fi

    if [ "$LEAD_DEAD" = "1" ] && [ "$SID" != "main" ] && [ -d "$RUN_CWD" ] && [ ! -f "$REVIVE_FLAG" ]; then
        touch "$REVIVE_FLAG"
        # Mirror park-sleeper's post-reset housekeeping: a leftover park-state
        # would suppress the next watcher pass, and stale cached usage % would
        # make limit-guard re-park the revived session instantly.
        rm -f "$PARK_STATE"
        echo "$((NOW + 900))" > "$CLAUDE_DIR/.limit-guard-snooze"
        (
            cd "$RUN_CWD" || exit 1
            nohup "$CLAUDE_BIN" -p --resume "$SID" --permission-mode acceptEdits \
                "$REVIVE_PROMPT" >> "$CLAUDE_DIR/revive-$SID.log" 2>&1 &
        )
        "$CLAUDE_DIR/scripts/imessage-self.sh" "🩹 Claude overnight run (session ${SID:0:8}): lead process died; watchdog resumed it. Log: ~/.claude/revive-${SID:0:8}*.log" 2>/dev/null
        continue
    fi

    # Alive-but-quiet (or un-revivable): alert once per incident, as before.
    [ -f "$ALERT_FLAG" ] && continue
    touch "$ALERT_FLAG"
    "$CLAUDE_DIR/scripts/imessage-self.sh" "⚠️ Claude overnight run (session ${SID:0:8}): no activity for ${QUIET_MIN}+ min and no active park. Likely stalled on a permission prompt or died at the hard cap."
done

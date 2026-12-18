#!/usr/bin/env python3
"""agy lifecycle hook: Human voice claims and short spoken summaries.

Port of .agents/extensions/voice-notify.ts (Pi). Same gates, same summary
rules, same helper protocol (`voice-notify claim TEXT`, `voice-notify summary
TEXT`). Wired as PreInvocation (claim the Human turn) and Stop (speak the
summary once a turn settles). Silent unless the role is orchestrator or pm, the
platform is macOS, and voice is on. Always answers with a JSON object so a
hook failure never blocks the agent.
"""
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone

MAX_SUMMARY_CHARS = 160
FALLBACK_SUMMARY = "สรุปผลการทำงานอยู่ในแชตค่ะ"
THAI_DIGITS = "๐๑๒๓๔๕๖๗๘๙"
HUMAN_ACTION_START = re.compile(
    r"^(?:กรุณา|โปรด|ขอให้|รบกวน|ช่วย|เลือก|ยืนยัน|ระบุ|ตอบกลับ|ส่ง|อนุมัติ|Human\s*(?:ต้อง|ควร)|คุณ\s*(?:ต้อง|ควร))",
    re.I,
)
STATE_DIR = os.path.join(os.path.expanduser("~"), ".config", "herdr", "voice-agy-state")
LOG_FILE = os.environ.get("HERDR_VOICE_LOG_FILE") or os.path.join(
    os.path.expanduser("~"), ".config", "herdr", "voice-notify.log")


def log(message):
    try:
        os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)
        with open(LOG_FILE, "a", encoding="utf-8") as handle:
            handle.write(f"{datetime.now(timezone.utc).isoformat()} agy {message}\n")
    except OSError:
        pass


def enabled():
    role = os.environ.get("HERDR_AGENT_ROLE", "")
    voice_on = (os.environ.get("HERDR_VOICE_MODE", "off")).lower() == "on"
    notify = (os.environ.get("HERDR_VOICE_NOTIFY", "0")).lower() in ("1", "true", "yes", "on")
    return sys.platform == "darwin" and role in ("orchestrator", "pm") and voice_on and notify


def helper():
    return os.environ.get("HERDR_VOICE_NOTIFY_BIN") or os.path.join(os.path.expanduser("~"), "bin", "voice-notify")


def run_helper(args, detach):
    try:
        if detach:
            subprocess.Popen([helper(), *args], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True)
        else:
            subprocess.run([helper(), *args], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=20)
    except (OSError, subprocess.SubprocessError) as error:
        log(f"helper {args[0]} failed: {error}")


def is_inter_agent(text):
    first = text.lstrip().split("\n", 1)[0]
    return re.match(r"^\[[A-Z_]+\]\s+from:", first, re.I) is not None


def is_human_result(text):
    first = text.lstrip().split("\n", 1)[0]
    return re.match(r"^\[(?:DONE|STUCK|AWAITING_HUMAN_COMMIT)\]\s+from:", first) is not None


def normalize_thai_digits(value):
    return "".join(str(THAI_DIGITS.index(ch)) if ch in THAI_DIGITS else ch for ch in value)


def registry_startup_summary(value):
    match = re.search(
        r"Workspace Registry[\s\S]*?มีทั้งหมด\s+([0-9๐-๙]+)\s+โปรเจกต์[\s\S]*(?:โปรด\s*)?เลือกโปรเจกต์",
        value, re.I)
    if not match:
        return None
    count = normalize_thai_digits(match.group(1))
    return f"ตรวจสอบ Workspace Registry เรียบร้อยแล้วค่ะ พบ {count} โปรเจกต์ กรุณาเลือกโปรเจกต์ที่ต้องการเปิดค่ะ"


def first_sentence(value):
    match = re.match(r"^.*?(?:[.!?。！？]+|$)", value)
    return (match.group(0) if match else value).strip()


def human_action(lines):
    for line in lines[1:]:
        if not HUMAN_ACTION_START.search(line):
            continue
        sentence = first_sentence(line)
        if sentence and len(sentence) <= MAX_SUMMARY_CHARS:
            return sentence
    return None


def summarize(value):
    text = re.sub(r"```[\s\S]*?```", " ", value)
    text = re.sub(r"<think>[\s\S]*?</think>", " ", text, flags=re.I)
    text = re.sub(r"https?://\S+", " ", text)
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"(?m)^[ \t]*#{1,6}[ \t]*", "", text)
    text = re.sub(r"(?m)^[ \t]*[-*+][ \t]+", "", text)
    text = re.sub(r"(?m)^[ \t]*>[ \t]?", "", text)
    text = re.sub(r"[*_~`]+", "", text)
    text = re.sub(r"(?i)^\s*สวัสดี(?:ครับ|ค่ะ|คะ)?[^\n.!?。！？]*(?:[.!?。！？]+|\n|$)", "", text)
    text = text.strip()
    lines = [re.sub(r"\s+", " ", line).strip() for line in re.split(r"\r?\n", text)]
    lines = [line for line in lines if line and not re.match(r"^[-*_]{3,}$", line)]
    startup = registry_startup_summary(text)
    if startup:
        return startup
    candidate = lines[0] if lines else ""
    if not candidate:
        return FALLBACK_SUMMARY
    sentence = first_sentence(candidate)
    action = human_action(lines)
    if action and not re.search(r"(?:กรุณา|โปรด|ขอให้|รบกวน|ช่วย)", sentence):
        combined = f"{sentence} {action}"
        if len(combined) <= MAX_SUMMARY_CHARS:
            return combined
        if len(action) <= MAX_SUMMARY_CHARS:
            return action
    if sentence and len(sentence) <= MAX_SUMMARY_CHARS:
        return sentence
    return FALLBACK_SUMMARY


def last_assistant_text(transcript_path):
    """Latest model answer in agy's transcript (PLANNER_RESPONSE records)."""
    text = ""
    try:
        with open(transcript_path, encoding="utf-8") as handle:
            for line in handle:
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if record.get("type") == "PLANNER_RESPONSE" and str(record.get("content") or "").strip():
                    text = str(record["content"])
    except OSError:
        pass
    return text


def state_path(conversation_id):
    safe = re.sub(r"[^A-Za-z0-9_-]", "", conversation_id or "none")
    return os.path.join(STATE_DIR, safe + ".json")


def load_state(conversation_id):
    try:
        with open(state_path(conversation_id), encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}


def save_state(conversation_id, state):
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(state_path(conversation_id), "w", encoding="utf-8") as handle:
            json.dump(state, handle)
    except OSError:
        pass


def handle(payload):
    if not enabled():
        return {}
    event = payload.get("hookEventName")
    conversation_id = payload.get("conversationId") or ""
    user_text = str(payload.get("lastUserInput") or "")
    role = os.environ.get("HERDR_AGENT_ROLE", "")

    if event == "PreInvocation":
        state = load_state(conversation_id)
        if user_text.strip() and user_text != state.get("claimed") and not is_inter_agent(user_text):
            run_helper(["claim", user_text], detach=False)
            state["claimed"] = user_text
            save_state(conversation_id, state)
        state["capture"] = role == "orchestrator" or not is_inter_agent(user_text) or is_human_result(user_text)
        save_state(conversation_id, state)
        return {}

    if event == "Stop":
        if payload.get("terminationReason") != "NO_TOOL_CALL" or payload.get("continuationActive"):
            return {}
        if not payload.get("fullyIdle", True):
            return {}
        state = load_state(conversation_id)
        if not state.get("capture", True):
            return {}
        text = last_assistant_text(str(payload.get("transcriptPath") or ""))
        if text:
            run_helper(["summary", summarize(text)], detach=True)
        state["capture"] = False
        save_state(conversation_id, state)
        return {"decision": ""}

    return {}


def main():
    try:
        payload = json.load(sys.stdin)
    except (ValueError, OSError):
        print("{}")
        return 0
    try:
        print(json.dumps(handle(payload)))
    except Exception as error:  # a voice failure must never block the agent
        log(f"hook error: {error}")
        print("{}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

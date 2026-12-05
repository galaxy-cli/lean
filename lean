#!/usr/bin/env python3
"""lean - track weight and body fat estimates.

Self-contained SQLite tracker at ~/.local/share/lean/lean.db using a
single append-only `entries` table with partial snapshots per edit.
Latest non-null values per field are resolved by scanning backward.
`--edit --clear` nulls or prunes stored fields for a topic.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timedelta
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from typing import Any, Callable

APP_DIR = os.path.expanduser("~/.local/share/lean")
DB_PATH = os.path.join(APP_DIR, "lean.db")

CM_PER_IN = 2.54
LB_PER_KG = 2.20462

ACTIVITY = ("sedentary", "light", "moderate", "very", "athlete")
PROFILE_FIELDS = ("sex", "height_cm", "age", "activity_level")
BODYFAT_FIELDS = ("waist_cm", "neck_cm", "hip_cm")
ALL_FIELDS = (*PROFILE_FIELDS, "weight_kg", *BODYFAT_FIELDS)
SQL_TYPES = {"sex": "TEXT", "activity_level": "TEXT", "age": "INTEGER"}

BODYFAT_CATEGORIES = {
    "m": [("Essential Fat", 0, 5), ("Athletes", 6, 13), ("Fitness", 14, 17), ("Average", 18, 24), ("Obese", 25, 999)],
    "f": [("Essential Fat", 0, 13), ("Athletes", 14, 20), ("Fitness", 21, 24), ("Average", 25, 31), ("Obese", 32, 999)],
}
TOPIC_FIELDS = {
    "profile": [*PROFILE_FIELDS, "weight_kg"],
    "weight": ["weight_kg"],
    "bodyfat": [*BODYFAT_FIELDS],
}
ALL_VIEWS = ("profile", "weight", "bodyfat", "bodyfat-ranges")

DIET_GUIDE = (
    ("Plate Method", "1/2 vegetables (40% plate), 1/4 protein (20% plate), 1/4 whole grains (20% plate) at 80% fill."),
    ("Hara Hachi Bu", "Stop at ~80% fullness (leaving 20% empty) to moderate intake and account for fullness lag."),
    ("Meal Frequency", "2-3 structured meals/day without constant grazing to keep routine simple and steady."),
)

EXERCISE_GUIDE = (
    ("Focus", "Bodyweight compound movements (push-ups, squats, lunges, rows, pull-ups)."),
    ("Volume", "High sets, low reps (e.g., 5-6 sets of 3-6 clean reps) to maintain strength and quality."),
    ("Tempo", "Slow 3-second lowering (eccentric) phase, brief pause, controlled drive up."),
    ("Progression", "Increase leverage or range of motion (e.g., split squats, decline push-ups) as reps get easy."),
)


class LeanError(LookupError):
    def __init__(self, msg: str, hint: str | None = None):
        super().__init__(msg)
        self.hint = hint


# --- PARSING & FORMATTING ---------------------------------------------

def _dec(raw: str) -> str:
    return re.sub(r"^(\d+)(?![\d.])", r"\1.0", raw.strip())


def parse_length(raw: str, label: str, *, require_unit: bool = False) -> float:
    s = raw.strip().lower()
    if require_unit:
        m = re.match(r"^(\d+(?:\.\d+)?)\s*(cm|in|inch|inches)$", _dec(s))
        if not m or float(m.group(1)) <= 0:
            raise ValueError(f"Enter a positive length with unit for {label} (e.g. 15in or 38.1cm)")
        val = float(m.group(1))
        return val * CM_PER_IN if m.group(2).startswith("in") else val

    ft = re.match(r"^(\d+)'\s*(\d+(?:\.\d+)?)\"?$", s)
    if ft:
        return (float(ft.group(1)) * 12.0 + float(ft.group(2))) * CM_PER_IN

    m = re.match(r"^([\d.]+)\s*(cm|in|inch|inches)?$", _dec(s))
    if m:
        val = float(m.group(1))
        return val * CM_PER_IN if (m.group(2) or "").startswith("in") else val
    raise ValueError(f"Could not parse {label} -- try e.g. 178cm or 5'10\"")


def parse_mass(raw: str, label: str = "weight") -> float:
    m = re.match(r"^([\d.]+)\s*(kg|lb|lbs|pounds?)?$", _dec(raw.strip().lower()))
    if m:
        val = float(m.group(1))
        return val if (m.group(2) or "lb") == "kg" else val / LB_PER_KG
    raise ValueError(f"Could not parse {label} -- try e.g. 160lb or 72kg")


def parse_sex(raw: str) -> str:
    s = raw.strip().lower()
    if s in ("m", "male"):
        return "m"
    if s in ("f", "female"):
        return "f"
    raise ValueError("Enter 'm' or 'f'")


def parse_activity(raw: str) -> str:
    s = raw.strip().lower()
    if s not in ACTIVITY:
        raise ValueError(f"Choose one of: {', '.join(ACTIVITY)}")
    return s


def parse_age(raw: str) -> int:
    try:
        age = int(raw.strip())
    except ValueError as exc:
        raise ValueError("Age must be a whole number") from exc
    if not 1 <= age <= 120:
        raise ValueError("Age must be between 1 and 120")
    return age


def kg_to_lb(kg: float) -> float:
    return kg * LB_PER_KG


def cm_to_ft_in(cm: float) -> str:
    total_in = cm / CM_PER_IN
    nearest = round(total_in)
    feet, inches = divmod(nearest, 12)
    approx = "" if abs(total_in - nearest) < 0.05 else "~"
    return f"{approx}{feet}'{inches}\""


def row(label: str, val: str, w: int = 18) -> str:
    return f"{(label + ':'):<{w}} {val}"


def fmt_ts(ts: str | None) -> str:
    return ts.replace("T", " ") if ts else "unknown time"


# --- CALCULATIONS -----------------------------------------------------

def calc_bodyfat(sex: str, waist_cm: float, neck_cm: float, height_cm: float, hip_cm: float | None = None) -> float:
    if sex == "m":
        diff = waist_cm - neck_cm
        if diff <= 0:
            raise ValueError("waist must be greater than neck")
        denom = 1.0324 - 0.19077 * math.log10(diff) + 0.15456 * math.log10(height_cm)
    else:
        if hip_cm is None:
            raise ValueError("hip measurement is required for female body fat estimate")
        diff = waist_cm + hip_cm - neck_cm
        if diff <= 0:
            raise ValueError("waist + hip must be greater than neck")
        denom = 1.29579 - 0.35004 * math.log10(diff) + 0.22100 * math.log10(height_cm)
    return 495.0 / denom - 450.0


def bf_category(sex: str, pct: float) -> str:
    rounded = round(pct)
    for name, lo, hi in BODYFAT_CATEGORIES[sex]:
        if lo <= rounded <= hi:
            return name
    return "Obese"


def fmt_bf_range(lo: int, hi: int) -> str:
    if lo <= 0:
        return f"{hi}% or less"
    if hi >= 100:
        return f"{lo}% or more"
    return f"{lo}-{hi}%"


# --- DATABASE & SNAPSHOTS ---------------------------------------------

def get_conn() -> sqlite3.Connection:
    os.makedirs(APP_DIR, exist_ok=True)
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    cols = ", ".join(f"{f} {SQL_TYPES.get(f, 'REAL')}" for f in ALL_FIELDS)
    conn.execute(f"CREATE TABLE IF NOT EXISTS entries (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL, {cols})")
    return conn


def insert_entry(conn: sqlite3.Connection, **fields: Any) -> str | None:
    if not fields:
        return None
    now = datetime.now().isoformat(timespec="seconds")
    cols = ["timestamp", *fields.keys()]
    placeholders = ",".join("?" * len(cols))
    conn.execute(f"INSERT INTO entries ({','.join(cols)}) VALUES ({placeholders})", [now, *fields.values()])
    conn.commit()
    return now


def snapshot(conn: sqlite3.Connection, fields: tuple[str, ...] | list[str] = ALL_FIELDS) -> dict[str, Any]:
    wanted = list(dict.fromkeys(fields))
    out: dict[str, Any] = {f: None for f in wanted}
    missing = set(wanted)
    if not missing:
        return out
    for r in conn.execute(f"SELECT {', '.join(wanted)} FROM entries ORDER BY timestamp DESC, id DESC"):
        for col in list(missing):
            if r[col] is not None:
                out[col] = r[col]
                missing.remove(col)
        if not missing:
            break
    return out


def latest_with_ts(conn: sqlite3.Connection, field: str) -> tuple[Any, str | None]:
    r = conn.execute(
        f"SELECT {field} AS v, timestamp FROM entries WHERE {field} IS NOT NULL ORDER BY timestamp DESC, id DESC LIMIT 1"
    ).fetchone()
    return (r["v"], r["timestamp"]) if r else (None, None)


def rolling_avg(conn: sqlite3.Connection, field: str, days: int = 7) -> tuple[float | None, int]:
    cutoff = (datetime.now() - timedelta(days=days)).isoformat(timespec="seconds")
    rows = conn.execute(
        f"SELECT {field} AS v FROM entries WHERE {field} IS NOT NULL AND timestamp >= ? ORDER BY timestamp DESC, id DESC",
        (cutoff,),
    ).fetchall()
    vals = [float(r["v"]) for r in rows]
    if not vals:
        return None, 0
    return sum(vals) / len(vals), len(vals)


def need(snap: dict[str, Any], fields: tuple[str, ...] | list[str], msg: str, hint: str) -> None:
    if any(snap.get(f) is None for f in fields):
        raise LeanError(msg, hint)


# --- PROMPTS & EDITS --------------------------------------------------

def ask(label: str, *, current: Any = None, hint: str | None = None,
        cast: Callable[[str], Any] = str, optional: bool = False) -> Any:
    shown = hint if hint is not None else current
    suffix = f" [{shown}]" if shown is not None else ""
    tail = " (Enter to skip)" if optional else ""
    while True:
        raw = input(f"{label}{suffix}{tail}: ").strip()
        if not raw:
            if optional:
                return None
            print("  A value is required.")
            continue
        try:
            return cast(raw)
        except ValueError as exc:
            print(f"  {exc}")


def ask_opt_field(snap: dict[str, Any], field: str, label: str, fmt_hint: Callable[[Any], str],
                  cast: Callable[[str], Any]) -> dict[str, float]:
    cur = snap.get(field)
    val = ask(label, current=cur, hint=fmt_hint(cur) if cur is not None else None, cast=cast, optional=True)
    return {} if val is None else {field: val}


def edit_profile(conn: sqlite3.Connection) -> None:
    cur = snapshot(conn, (*PROFILE_FIELDS, "weight_kg"))
    print(f"Activity levels: {', '.join(ACTIVITY)}")
    specs = [
        ("sex", "Sex (m/f)", None, parse_sex),
        ("height_cm", "Height (e.g. 5'10\" or 178cm)", lambda v: f"{v:.1f}cm", lambda r: parse_length(r, "height")),
        ("age", "Age", None, parse_age),
        ("activity_level", "Activity level", None, parse_activity),
    ]
    fields: dict[str, Any] = {}
    for k, lbl, hf, fn in specs:
        has_existing = cur[k] is not None
        val = ask(lbl, current=cur[k], hint=hf(cur[k]) if hf and has_existing else None, cast=fn, optional=has_existing)
        if val is not None:
            fields[k] = val
    fields.update(ask_opt_field(cur, "weight_kg", "Weight (e.g. 160lb or 72kg)", lambda v: f"{v:.1f}kg", lambda r: parse_mass(r, "weight")))
    if not fields:
        print("\nNothing changed.")
        return
    insert_entry(conn, **fields)
    print("\n[+] Profile updated.")


def edit_bodyfat(conn: sqlite3.Connection) -> None:
    cur = snapshot(conn, ("sex", "weight_kg", *BODYFAT_FIELDS))
    sex = cur["sex"]
    if not sex:
        raise LeanError("Set your profile first", "lean --profile --edit")
    fields: dict[str, Any] = {
        **ask_opt_field(cur, "weight_kg", "Weight (e.g. 160lb or 72kg)", lambda v: f"{v:.1f}kg", lambda r: parse_mass(r, "weight"))
    }
    bf_specs = [
        ("neck_cm", "neck", "Neck (in or cm, e.g. 15in or 38cm)", True),
        ("waist_cm", "waist", "Waist (in or cm, e.g. 34in or 86cm)", True),
    ]
    if sex == "f":
        bf_specs.append(("hip_cm", "hip", "Hip (in or cm, e.g. 38in or 97cm)", True))
    for col, name, text, req_unit in bf_specs:
        has_existing = cur[col] is not None
        val = ask(
            text,
            current=cur[col],
            hint=f"{cur[col]:.1f}cm" if has_existing else None,
            cast=lambda r, n=name, u=req_unit: parse_length(r, n, require_unit=u),
            optional=has_existing,
        )
        if val is not None:
            fields[col] = val
    if not fields:
        print("\nNothing changed.")
        return
    insert_entry(conn, **fields)
    print("\n[+] Measurements and weight logged." if "weight_kg" in fields else "\n[+] Measurements logged.")


def _coerce_history_field(field: str, raw: Any) -> Any:
    if raw is None:
        return None
    if isinstance(raw, str):
        s = raw.strip()
        if not s or s.lower() == "none":
            return None
        if field == "sex":
            return parse_sex(s)
        if field == "activity_level":
            return parse_activity(s)
        if field == "age":
            return parse_age(s)
        if field == "weight_kg":
            return parse_mass(s, "weight")
        return parse_length(s, field)
    if isinstance(raw, bool):
        raise ValueError(f"{field} cannot be a boolean")
    if field == "age":
        if not isinstance(raw, int) or not 1 <= raw <= 120:
            raise ValueError("Age must be a whole number between 1 and 120")
        return raw
    if isinstance(raw, (int, float)):
        val = float(raw)
        if not math.isfinite(val) or val <= 0:
            raise ValueError(f"{field} must be a positive number")
        return val
    raise ValueError(f"Invalid value for {field}: {raw!r}")


def _render_history_editable(rows: list[sqlite3.Row], error_note: str | None = None) -> str:
    lines = [
        "# Edit recent lean entries in nano and save to apply.",
        "# Each [entry ...] block has: timestamp, optional id, and field=value lines.",
        "# Clear a field by deleting its value or setting it to empty/none. Delete a block to remove it.",
    ]
    if error_note:
        lines.extend(["", f"# ERROR: {error_note}"])
    for r in rows:
        lines.extend(["", f"[entry id={r['id']}]", f"timestamp = {r['timestamp']}"])
        for f in ALL_FIELDS:
            val = r[f]
            rendered = "" if val is None else (str(val) if isinstance(val, (int, str)) else f"{val:.4f}")
            lines.append(f"{f} = {rendered}")
    return "\n".join(lines) + "\n"


def _parse_history_editable(text: str) -> list[dict[str, Any]]:
    blocks: list[dict[str, Any]] = []
    cur: dict[str, Any] | None = None
    for lineno, raw_line in enumerate(text.splitlines(), start=1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        m_hdr = re.match(r"^\[entry(?:\s+id=(\d+))?\]$", line)
        if m_hdr:
            if cur is not None:
                blocks.append(cur)
            cur = {
                "id": int(m_hdr.group(1)) if m_hdr.group(1) else None,
                "timestamp": None,
                "fields": {f: None for f in ALL_FIELDS},
            }
            continue
        if cur is None or "=" not in line:
            raise ValueError(f"Line {lineno}: expected [entry ...] header or key = value")
        key, val = [part.strip() for part in line.split("=", 1)]
        if key == "timestamp":
            if not val:
                raise ValueError(f"Line {lineno}: timestamp cannot be empty")
            datetime.fromisoformat(val)
            cur["timestamp"] = val
        elif key in ALL_FIELDS:
            cur["fields"][key] = _coerce_history_field(key, val)
        else:
            raise ValueError(f"Line {lineno}: unknown field '{key}'")
    if cur is not None:
        blocks.append(cur)
    for idx, b in enumerate(blocks, start=1):
        if not b["timestamp"]:
            raise ValueError(f"Entry #{idx} is missing a timestamp")
    return blocks


def edit_history(conn: sqlite3.Connection, limit: int = 10) -> None:
    editor = shutil.which("nano") or os.environ.get("EDITOR")
    if not editor:
        raise LeanError("nano was not found on PATH", "Install nano or set EDITOR")

    rows = conn.execute(
        f"SELECT id, timestamp, {', '.join(ALL_FIELDS)} FROM entries ORDER BY timestamp DESC, id DESC LIMIT ?",
        (limit,),
    ).fetchall()
    if not rows:
        print("No entries to edit.")
        return

    fd, tmp_path = tempfile.mkstemp(prefix="lean-history-", suffix=".txt")
    os.close(fd)
    error_note: str | None = None
    try:
        content = _render_history_editable(rows)
        while True:
            with open(tmp_path, "w", encoding="utf-8") as fh:
                fh.write(_render_history_editable(rows, error_note) if error_note else content)
            res = subprocess.run([editor, tmp_path], check=False)
            if res.returncode != 0:
                raise LeanError(f"Editor exited with status {res.returncode}")
            with open(tmp_path, "r", encoding="utf-8") as fh:
                content = fh.read()
            try:
                parsed = _parse_history_editable(content)
                break
            except ValueError as exc:
                error_note = str(exc)
                print(f"\n[-] Invalid edit: {exc}")
                if input("Re-open in nano to fix? [Y/n] ").strip().lower() in ("n", "no"):
                    print("[!] Cancelled; database unchanged.")
                    return
    finally:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)

    original_ids = {int(r["id"]) for r in rows}
    kept_ids = {int(b["id"]) for b in parsed if b["id"] is not None}
    removed_ids = sorted(original_ids - kept_ids)

    with conn:
        for row_id in removed_ids:
            conn.execute("DELETE FROM entries WHERE id = ?", (row_id,))
        for b in parsed:
            row_id = b["id"]
            fmap = b["fields"]
            if row_id is not None and row_id in original_ids:
                assignments = ", ".join(f"{f} = ?" for f in ALL_FIELDS)
                conn.execute(
                    f"UPDATE entries SET timestamp = ?, {assignments} WHERE id = ?",
                    [b["timestamp"], *(fmap[f] for f in ALL_FIELDS), row_id],
                )
            else:
                cols = ["timestamp", *ALL_FIELDS]
                placeholders = ",".join("?" * len(cols))
                conn.execute(
                    f"INSERT INTO entries ({','.join(cols)}) VALUES ({placeholders})",
                    [b["timestamp"], *(fmap[f] for f in ALL_FIELDS)],
                )
        conn.execute("DELETE FROM entries WHERE " + " AND ".join(f"{f} IS NULL" for f in ALL_FIELDS))

    print(f"\n[+] History updated ({len(parsed)} entry/entries kept, {len(removed_ids)} removed).")


def log_weight(conn: sqlite3.Connection, raw_val: str) -> None:
    val = parse_mass(raw_val, "weight")
    insert_entry(conn, weight_kg=val)
    print(f"[+] Weight logged: {kg_to_lb(val):.1f} lb ({val:.1f} kg)")


EDIT_HANDLERS: dict[str, Callable[[sqlite3.Connection], None]] = {
    "profile": edit_profile,
    "bodyfat": edit_bodyfat,
}


# --- REPORT BUILDERS --------------------------------------------------

def _measured_bf(snap: dict[str, Any]) -> tuple[str, float]:
    need(snap, PROFILE_FIELDS, "Profile incomplete", "lean --profile --edit")
    sex = snap["sex"]
    bf_req = ["waist_cm", "neck_cm"] + (["hip_cm"] if sex == "f" else [])
    need(snap, bf_req, "Log your measurements first", "lean --bodyfat --edit")
    try:
        return sex, calc_bodyfat(sex, snap["waist_cm"], snap["neck_cm"], snap["height_cm"], snap["hip_cm"])
    except ValueError as exc:
        raise LeanError(f"Measurements don't produce a valid result ({exc})") from exc


def view_profile(conn: sqlite3.Connection) -> None:
    vals = snapshot(conn, (*PROFILE_FIELDS, "weight_kg"))
    h, w = vals["height_cm"], vals["weight_kg"]
    if not any(v is not None for v in vals.values()):
        print("No profile set yet. Run: lean --profile --edit")
        return
    print("----- Profile -----")
    print(row("Sex", vals["sex"] or "not set"))
    print(row("Age", str(vals["age"]) if vals["age"] else "not set"))
    print(row("Height", f"{h:.1f}cm ({cm_to_ft_in(h)})" if h else "not set"))
    print(row("Weight", f"{kg_to_lb(w):.1f} lb ({w:.1f} kg)" if w is not None else "not set"))
    print(row("Activity level", vals["activity_level"] or "not set"))


def view_weight(conn: sqlite3.Connection) -> None:
    w, ts = latest_with_ts(conn, "weight_kg")
    avg, n = rolling_avg(conn, "weight_kg", days=7)
    if w is None:
        print("No weight logged yet. Run: lean --weight 165lb or lean --profile --edit")
        return
    print("----- Weight -----")
    print(row("Latest", f"{kg_to_lb(w):.1f} lb ({w:.1f} kg)"))
    print(row("Logged at", fmt_ts(ts)))
    if avg is not None and n > 1:
        print(row("7-day avg", f"{kg_to_lb(avg):.1f} lb ({avg:.1f} kg, {n} logs)"))


def view_bodyfat(conn: sqlite3.Connection) -> None:
    sex, pct = _measured_bf(snapshot(conn, (*PROFILE_FIELDS, *BODYFAT_FIELDS)))
    cat = bf_category(sex, pct)
    print("----- Body Fat -----")
    print(row("Estimate", f"{pct:.1f}%"))
    print(row("Category", cat))
    print("(Navy method estimate -- accuracy varies at extremes)")


def view_bodyfat_ranges(conn: sqlite3.Connection) -> None:
    snap = snapshot(conn, ("sex", "height_cm", *BODYFAT_FIELDS))
    sex = snap["sex"]
    current = None
    if sex and all(snap.get(f) for f in ("height_cm", "waist_cm", "neck_cm")) and (sex == "m" or snap.get("hip_cm")):
        try:
            pct = calc_bodyfat(sex, snap["waist_cm"], snap["neck_cm"], snap["height_cm"], snap["hip_cm"])
            current = {"category": bf_category(sex, pct), "bodyfat_pct": round(pct, 2)}
        except ValueError:
            pass
    sexes = [sex] if sex else ["m", "f"]
    for idx, sx in enumerate(sexes):
        if idx:
            print()
        print(f"----- Body Fat Ranges ({'male' if sx == 'm' else 'female'}) -----")
        for name, lo, hi in reversed(BODYFAT_CATEGORIES[sx]):
            line = f"{name:<15}{fmt_bf_range(lo, hi)}"
            if current and current["category"] == name:
                line += f"   <- you ({current['bodyfat_pct']:.1f}%)"
            print(line)
    if not sex:
        print("\n(Set your sex with lean --profile --edit to see only your range.)")


def view_diet() -> None:
    print("----- Diet Framework -----")
    for name, summary in DIET_GUIDE:
        print(row(name, summary, w=16))


def view_exercise() -> None:
    print("----- Exercise Framework -----")
    for name, summary in EXERCISE_GUIDE:
        print(row(name, summary, w=16))


def view_history(conn: sqlite3.Connection, limit: int = 10) -> None:
    rows = conn.execute(
        f"SELECT timestamp, {', '.join(ALL_FIELDS)} FROM entries ORDER BY timestamp DESC, id DESC LIMIT ?",
        (limit,),
    ).fetchall()
    print(f"----- Recent Entries (up to {limit}) -----")
    if not rows:
        print("No entries logged yet.")
        return
    for r in rows:
        parts = []
        if r["weight_kg"] is not None:
            parts.append(f"weight={kg_to_lb(r['weight_kg']):.1f}lb ({r['weight_kg']:.1f}kg)")
        bf_bits = [f"{k.replace('_cm', '')}={r[k]:.1f}cm" for k in BODYFAT_FIELDS if r[k] is not None]
        if bf_bits:
            parts.append("bf(" + ", ".join(bf_bits) + ")")
        prof_bits = [f"{k}={r[k]}" for k in PROFILE_FIELDS if r[k] is not None]
        if prof_bits:
            parts.append("profile(" + ", ".join(prof_bits) + ")")
        print(f"  {fmt_ts(r['timestamp'])} | {', '.join(parts) if parts else 'empty'}")


# --- CLEAR & CLI ------------------------------------------------------

def clear_topic(conn: sqlite3.Connection, topic: str) -> None:
    if topic not in TOPIC_FIELDS:
        raise LeanError(f"{topic} is calculated rather than stored", "lean --profile --edit --clear")
    fields = TOPIC_FIELDS[topic]
    count = conn.execute(f"SELECT COUNT(*) FROM entries WHERE {' OR '.join(f + ' IS NOT NULL' for f in fields)}").fetchone()[0]
    if count == 0:
        print(f"Nothing stored for {topic}.")
        return
    label = "profile (including weight)" if topic == "profile" else topic
    print(f"This permanently deletes all {count} stored {label} entr{'y' if count == 1 else 'ies'}.")
    if input("Continue? [y/N] ").strip().lower() not in ("y", "yes"):
        print("[!] Cancelled.")
        return
    with conn:
        conn.execute(f"UPDATE entries SET {', '.join(f + ' = NULL' for f in fields)}")
        conn.execute("DELETE FROM entries WHERE " + " AND ".join(f"{f} IS NULL" for f in ALL_FIELDS))
    print(f"[+] Cleared {topic}.")


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="lean", description="Track weight and body fat estimates.",
        formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False,
        epilog="Examples: lean --profile | lean --profile --edit | lean --weight 165lb | "
               "lean --bodyfat | lean --bodyfat-ranges | lean --diet | lean --exercise | "
               "lean --history --edit | lean --all",
    )
    view_flags = [
        ("--profile", "profile", "profile info"),
        ("--bodyfat", "bodyfat", "estimated body fat % and category"),
        ("--bodyfat-ranges", "bodyfat-ranges", "body fat category ranges"),
        ("--diet", "diet", "dietary habits for getting lean"),
        ("--exercise", "exercise", "exercise habits for getting lean"),
        ("--all", "all", "all reports"),
    ]
    for flag, view_name, help_text in view_flags:
        p.add_argument(flag, dest="views", action="append_const", const=view_name, help=help_text)
    p.add_argument("--body-fat-percentage", dest="views", action="append_const", const="bodyfat", help=argparse.SUPPRESS)
    p.add_argument("--weight", nargs="?", const="", default=None, metavar="VAL", help="view weight, or log inline")
    p.add_argument("--history", nargs="?", const=10, type=int, metavar="N", help="show recent entries (default: 10)")
    p.add_argument("--edit", action="store_true", help="update values")
    p.add_argument("--clear", action="store_true", help="clear topic data (with --edit)")
    return p


def run_step(fn: Callable[[], None]) -> int:
    try:
        fn()
        return 0
    except LeanError as exc:
        print(f"[-] {exc}.")
        if exc.hint:
            print(f"    Run: {exc.hint}")
        return 1
    except SystemExit as exc:
        return 1 if exc.code not in (None, 0) else 0


def main() -> None:
    parser = build_parser()
    args = parser.parse_args()
    raw_views = args.views or []
    weight_arg = args.weight

    if weight_arg == "":
        parser.error("--weight requires a value when logging inline, or omit to view")

    has_inline = weight_arg is not None
    if not (raw_views or has_inline or args.history is not None):
        parser.error("choose what to run: --profile, --weight, --bodyfat, --diet, --exercise, --history, or --all")
    if "all" in raw_views and (len(raw_views) > 1 or has_inline or args.history is not None or args.edit or args.clear):
        parser.error("--all can't be combined with other options")
    if args.clear and not args.edit:
        parser.error("--clear must be combined with --edit")
    if has_inline and (args.edit or args.clear):
        parser.error("inline --weight cannot be combined with --edit or --clear")
    if args.history is not None and args.history <= 0:
        parser.error("--history takes a positive number")
    if args.history is not None and args.clear:
        parser.error("--history cannot be combined with --clear")

    views = list(dict.fromkeys(ALL_VIEWS if "all" in raw_views else raw_views))
    if args.edit:
        unknown = [v for v in views if v not in EDIT_HANDLERS]
        if unknown:
            parser.error(f"cannot edit/clear view(s): {', '.join(unknown)}")

    conn = get_conn()
    reports: dict[str, Callable[[], None]] = {
        "profile": lambda: view_profile(conn),
        "weight": lambda: view_weight(conn),
        "bodyfat": lambda: view_bodyfat(conn),
        "bodyfat-ranges": lambda: view_bodyfat_ranges(conn),
        "diet": view_diet,
        "exercise": view_exercise,
    }

    steps: list[Callable[[], None]] = []
    if args.clear:
        steps = [lambda t=t: clear_topic(conn, t) for t in views]
    elif args.edit:
        if args.history is not None:
            hist_limit = args.history
            steps.append(lambda n=hist_limit: edit_history(conn, n))
        steps.extend(lambda t=t: EDIT_HANDLERS[t](conn) for t in views)
    else:
        if weight_arg is not None:
            steps.append(lambda w=weight_arg: log_weight(conn, w))
        steps.extend(reports[v] for v in views)
        if args.history is not None:
            steps.append(lambda: view_history(conn, args.history))

    status = 0
    try:
        for idx, fn in enumerate(steps):
            if idx:
                print()
            status = max(status, run_step(fn))
    except (KeyboardInterrupt, EOFError):
        print("\n[!] Cancelled.")
        sys.exit(1)
    finally:
        conn.close()

    if status:
        sys.exit(status)


if __name__ == "__main__":
    main()
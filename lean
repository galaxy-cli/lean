#!/usr/bin/env python3
"""lean - track weight and body fat estimates.

Self-contained SQLite tracker at ~/.local/share/lean/lean.db using a
single append-only `entries` table with partial snapshots per edit.
"""
from __future__ import annotations

import argparse
from datetime import datetime
import json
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
FORMAT_PATH = os.path.join(APP_DIR, "format.json")

CM_PER_IN = 2.54
LB_PER_KG = 2.20462
DEFAULT_FORMAT: dict[str, str] = {"length": "in", "mass": "lb"}
FORMAT_CHOICES = ("in", "cm", "lb", "kg")

ACTIVITY = ("sedentary", "light", "moderate", "very", "athlete")
PROFILE_FIELDS = ("sex", "height_cm", "age", "activity_level")
BODYFAT_FIELDS = ("waist_cm", "neck_cm", "hip_cm")
ALL_FIELDS = (*PROFILE_FIELDS, "weight_kg", *BODYFAT_FIELDS)
SQL_TYPES = {"sex": "TEXT", "activity_level": "TEXT", "age": "INTEGER"}

BODYFAT_CATEGORIES = {
    "m": [("Essential Fat", 0, 5), ("Athletes", 6, 13), ("Fitness", 14, 17), ("Average", 18, 24), ("Obese", 25, 999)],
    "f": [("Essential Fat", 0, 13), ("Athletes", 14, 20), ("Fitness", 21, 24), ("Average", 25, 31), ("Obese", 32, 999)],
}
ALL_VIEWS = ("method", "profile", "bodyfat", "history", "format")

DIET_GUIDE = (
    ("Plate Method", "3/10 vegetables (30%), 1/10 protein (10%), and 1/10 whole grains (10%) on the plate."),
    ("Hara Hachi Bu", "Modified 80% fullness approach built around 3/10 veg, 1/10 protein, and 1/10 whole grains."),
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


# --- FORMAT & PARSING -------------------------------------------------

def load_format() -> dict[str, str]:
    fmt = dict(DEFAULT_FORMAT)
    if not os.path.exists(FORMAT_PATH):
        return fmt
    try:
        data = json.load(open(FORMAT_PATH, encoding="utf-8"))
        if isinstance(data, dict):
            if data.get("length") in ("in", "cm"):
                fmt["length"] = data["length"]
            if data.get("mass") in ("lb", "kg"):
                fmt["mass"] = data["mass"]
    except (OSError, ValueError):
        pass
    return fmt


def set_format_unit(unit: str) -> None:
    fmt = load_format()
    fmt["length" if unit in ("in", "cm") else "mass"] = unit
    os.makedirs(APP_DIR, exist_ok=True)
    with open(FORMAT_PATH, "w", encoding="utf-8") as fh:
        json.dump(fmt, fh, indent=2)
        fh.write("\n")
    print(f"[+] Format updated: length={fmt['length']}, mass={fmt['mass']}")


def view_format() -> None:
    fmt = load_format()
    print("----- Format -----")
    print(row("Length", "inches (in)" if fmt["length"] == "in" else "centimeters (cm)"))
    print(row("Mass", "pounds (lb)" if fmt["mass"] == "lb" else "kilograms (kg)"))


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
        unit = "in" if (m.group(2) or load_format()["length"]).startswith("in") else "cm"
        return val * CM_PER_IN if unit == "in" else val
    raise ValueError(f"Could not parse {label} -- try e.g. 5'10\" or 178cm")


def parse_mass(raw: str, label: str = "weight") -> float:
    m = re.match(r"^([\d.]+)\s*(kg|lb|lbs|pounds?)?$", _dec(raw.strip().lower()))
    if m:
        val = float(m.group(1))
        unit = m.group(2) or load_format()["mass"]
        return val if unit == "kg" else val / LB_PER_KG
    raise ValueError(f"Could not parse {label} -- try e.g. 160lb or 72kg")


def parse_sex(raw: str) -> str:
    s = raw.strip().lower()
    if s in ("m", "male", "f", "female"):
        return s[0]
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


def fmt_mass(kg: float, fmt: dict[str, str] | None = None) -> str:
    return f"{kg:.1f} kg" if (fmt or load_format())["mass"] == "kg" else f"{kg * LB_PER_KG:.1f} lb"


def fmt_length(cm: float, fmt: dict[str, str] | None = None) -> str:
    return f"{cm:.1f} cm" if (fmt or load_format())["length"] == "cm" else f"{cm / CM_PER_IN:.1f} in"


def fmt_height(cm: float, fmt: dict[str, str] | None = None) -> str:
    if (fmt or load_format())["length"] == "cm":
        return f"{cm:.1f} cm"
    total_in = cm / CM_PER_IN
    nearest = round(total_in)
    feet, inches = divmod(nearest, 12)
    return f"{'' if abs(total_in - nearest) < 0.05 else '~'}{feet}'{inches}\""


def row(label: str, val: str, w: int = 18) -> str:
    return f"{(label + ':'):<{w}} {val}"


def fmt_ts(ts: str | None) -> str:
    return ts.replace("T", " ") if ts else "unknown time"


# --- CALCULATIONS & DB ------------------------------------------------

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
    return f"{hi}-{lo}%"


def bf_delta_bounds(sexes: list[str]) -> tuple[float, float]:
    floors = [float(next(hi for name, _, hi in BODYFAT_CATEGORIES[sx] if name == "Essential Fat") + 1) for sx in sexes]
    obese = [float(next(lo for name, lo, _ in BODYFAT_CATEGORIES[sx] if name == "Obese")) for sx in sexes]
    return max(floors), min(obese)


def _query(conn: sqlite3.Connection, sql: str, params: tuple[Any, ...] = ()) -> list[sqlite3.Row]:
    return conn.execute(sql, params).fetchall()


def get_conn() -> sqlite3.Connection:
    os.makedirs(APP_DIR, exist_ok=True)
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    cols = ", ".join(f"{f} {SQL_TYPES.get(f, 'REAL')}" for f in ALL_FIELDS)
    conn.execute(f"CREATE TABLE IF NOT EXISTS entries (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL, {cols})")
    return conn


def _values_equal(a: Any, b: Any) -> bool:
    if a is None or b is None:
        return a is b
    if isinstance(a, (int, float)) and not isinstance(a, bool) and isinstance(b, (int, float)) and not isinstance(b, bool):
        return math.isclose(float(a), float(b), rel_tol=1e-9, abs_tol=1e-9)
    return a == b


def insert_entry(conn: sqlite3.Connection, **fields: Any) -> str | None:
    clean = {k: v for k, v in fields.items() if v is not None}
    if not clean:
        return None
    now = datetime.now().isoformat(timespec="seconds")
    cols = ["timestamp", *clean.keys()]
    conn.execute(
        f"INSERT INTO entries ({','.join(cols)}) VALUES ({','.join('?' * len(cols))})",
        [now, *clean.values()],
    )
    conn.commit()
    return now


def snapshot(conn: sqlite3.Connection, fields: tuple[str, ...] | list[str] = ALL_FIELDS) -> dict[str, Any]:
    wanted = list(dict.fromkeys(fields))
    out: dict[str, Any] = {f: None for f in wanted}
    missing = set(wanted)
    for r in _query(conn, f"SELECT {', '.join(wanted)} FROM entries ORDER BY timestamp DESC, id DESC"):
        for col in list(missing):
            if r[col] is not None:
                out[col] = r[col]
                missing.remove(col)
        if not missing:
            break
    return out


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


def _prompt_field(cur: dict[str, Any], field: str, label: str, fmt_hint: Callable[[Any], str] | None,
                  cast: Callable[[str], Any]) -> dict[str, Any]:
    has_existing = cur[field] is not None
    val = ask(
        label,
        current=cur[field],
        hint=fmt_hint(cur[field]) if fmt_hint and has_existing else None,
        cast=cast,
        optional=has_existing,
    )
    if val is not None and not _values_equal(val, cur[field]):
        return {field: val}
    return {}


def edit_profile(conn: sqlite3.Connection) -> None:
    fmt = load_format()
    cur = snapshot(conn, PROFILE_FIELDS)
    print(f"Activity levels: {', '.join(ACTIVITY)}")
    fields: dict[str, Any] = {}
    for k, lbl, hf, fn in (
        ("sex", "Sex (m/f)", None, parse_sex),
        ("height_cm", "Height (e.g. 5'10\" or 178cm)", lambda v: fmt_height(v, fmt), lambda r: parse_length(r, "height")),
        ("age", "Age", None, parse_age),
        ("activity_level", "Activity level", None, parse_activity),
    ):
        fields.update(_prompt_field(cur, k, lbl, hf, fn))
    if not fields:
        print("\nNothing changed.")
        return
    insert_entry(conn, **fields)
    print("\n[+] Profile updated.")


def edit_bodyfat(conn: sqlite3.Connection) -> None:
    fmt = load_format()
    cur = snapshot(conn, ("sex", "weight_kg", *BODYFAT_FIELDS))
    sex = cur["sex"]
    if not sex:
        raise LeanError("Set your profile first", "lean --profile --edit")
    fields: dict[str, Any] = {}
    fields.update(_prompt_field(cur, "weight_kg", "Weight (e.g. 160lb or 72kg)", lambda v: fmt_mass(v, fmt), lambda r: parse_mass(r, "weight")))
    bf_specs = [
        ("neck_cm", "Neck (in or cm, e.g. 15in or 38cm)", "neck"),
        ("waist_cm", "Waist (in or cm, e.g. 34in or 86cm)", "waist"),
    ] + ([("hip_cm", "Hip (in or cm, e.g. 38in or 97cm)", "hip")] if sex == "f" else [])
    for col, text, name in bf_specs:
        fields.update(_prompt_field(cur, col, text, lambda v: fmt_length(v, fmt), lambda r, n=name: parse_length(r, n, require_unit=True)))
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
        parsers: dict[str, Callable[[str], Any]] = {
            "sex": parse_sex,
            "activity_level": parse_activity,
            "age": parse_age,
            "weight_kg": lambda v: parse_mass(v, "weight"),
        }
        return parsers.get(field, lambda v: parse_length(v, field))(s)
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
        "# Edit lean entries in nano and save to apply.",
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
            cur = {"id": int(m_hdr.group(1)) if m_hdr.group(1) else None, "timestamp": None, "fields": {f: None for f in ALL_FIELDS}}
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


def edit_history(conn: sqlite3.Connection) -> None:
    editor = shutil.which("nano") or os.environ.get("EDITOR")
    if not editor:
        raise LeanError("nano was not found on PATH", "Install nano or set EDITOR")
    rows = _query(conn, f"SELECT id, timestamp, {', '.join(ALL_FIELDS)} FROM entries ORDER BY timestamp DESC, id DESC")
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
            with open(tmp_path, encoding="utf-8") as fh:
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

    orig_by_id = {int(r["id"]): r for r in rows}
    kept_ids = {int(b["id"]) for b in parsed if b["id"] is not None}
    removed_ids = sorted(set(orig_by_id) - kept_ids)
    non_empty = [b for b in parsed if any(b["fields"][f] is not None for f in ALL_FIELDS)]
    updated = [
        b for b in non_empty
        if b["id"] is not None and int(b["id"]) in orig_by_id
        and (b["timestamp"] != orig_by_id[int(b["id"])]["timestamp"]
             or any(not _values_equal(b["fields"][f], orig_by_id[int(b["id"])][f]) for f in ALL_FIELDS))
    ]
    new_blocks = [b for b in non_empty if b["id"] is None or int(b["id"]) not in orig_by_id]
    emptied_ids = [
        int(b["id"]) for b in parsed
        if b["id"] is not None and int(b["id"]) in orig_by_id and all(b["fields"][f] is None for f in ALL_FIELDS)
    ]

    if not (removed_ids or updated or new_blocks or emptied_ids):
        print("\nNothing changed.")
        return

    with conn:
        for rid in [*removed_ids, *emptied_ids]:
            conn.execute("DELETE FROM entries WHERE id = ?", (rid,))
        for b in updated:
            fmap = b["fields"]
            conn.execute(
                f"UPDATE entries SET timestamp = ?, {', '.join(f'{f} = ?' for f in ALL_FIELDS)} WHERE id = ?",
                [b["timestamp"], *(fmap[f] for f in ALL_FIELDS), int(b["id"])],
            )
        cols = ["timestamp", *ALL_FIELDS]
        for b in new_blocks:
            fmap = b["fields"]
            conn.execute(
                f"INSERT INTO entries ({','.join(cols)}) VALUES ({','.join('?' * len(cols))})",
                [b["timestamp"], *(fmap[f] for f in ALL_FIELDS)],
            )
        conn.execute("DELETE FROM entries WHERE " + " AND ".join(f"{f} IS NULL" for f in ALL_FIELDS))

    print(f"\n[+] History updated ({len(non_empty)} entry/entries kept, {len(removed_ids) + len(emptied_ids)} removed).")


EDIT_HANDLERS: dict[str, Callable[[sqlite3.Connection], None]] = {"profile": edit_profile, "bodyfat": edit_bodyfat}


# --- VIEWS ------------------------------------------------------------

def view_profile(conn: sqlite3.Connection) -> None:
    fmt = load_format()
    vals = snapshot(conn, PROFILE_FIELDS)
    if not any(v is not None for v in vals.values()):
        print("No profile set yet. Run: lean --profile --edit")
        return
    h = vals["height_cm"]
    print("----- Profile -----")
    print(row("Sex", vals["sex"] or "not set"))
    print(row("Age", str(vals["age"]) if vals["age"] else "not set"))
    print(row("Height", fmt_height(h, fmt) if h else "not set"))
    print(row("Activity level", vals["activity_level"] or "not set"))


def view_bodyfat(conn: sqlite3.Connection, pcts: list[float] | None = None) -> None:
    snap = snapshot(conn, ("sex", "height_cm", *BODYFAT_FIELDS))
    sex = snap["sex"]
    sexes = [sex] if sex else ["m", "f"]
    change_line: str | None = None
    markers: dict[str, dict[str, list[str]]] = {sx: {} for sx in sexes}

    if pcts:
        if len(pcts) != 2:
            raise LeanError(f"--bodyfat takes exactly 2 numbers (got {len(pcts)}), e.g. lean --bodyfat 28 22")
        floor, obese = bf_delta_bounds(sexes)
        start_pct, end_pct = pcts[0], pcts[1]
        for p in (start_pct, end_pct):
            if not math.isfinite(p) or p < floor:
                raise LeanError(f"Body fat cannot go below essential levels ({p:g}% is below {floor:g}%)")
        if end_pct >= obese:
            raise LeanError(f"Target body fat ({end_pct:g}%) cannot be in or above obesity ({obese:g}%)")
        diff = abs(start_pct - end_pct)
        change_line = f"Lose {diff:.1f}%" if start_pct > end_pct else (f"Gain {diff:.1f}%" if end_pct > start_pct else "0.0% (no change)")
        for sx in sexes:
            for tag, p in (("start", start_pct), ("end", end_pct)):
                markers[sx].setdefault(bf_category(sx, p), []).append(f"{tag}: {p:.1f}%")
    else:
        stored_pct: float | None = None
        if sex and all(snap.get(f) is not None for f in ("height_cm", "waist_cm", "neck_cm")) and (sex == "m" or snap.get("hip_cm") is not None):
            try:
                stored_pct = calc_bodyfat(sex, snap["waist_cm"], snap["neck_cm"], snap["height_cm"], snap["hip_cm"])
            except ValueError:
                stored_pct = None
        if stored_pct is not None:
            for sx in sexes:
                markers[sx].setdefault(bf_category(sx, stored_pct), []).append(f"you: {stored_pct:.1f}%")
        elif not sex:
            change_line = ""

    for idx, sx in enumerate(sexes):
        if idx:
            print()
        print(f"----- Body Fat Ranges ({'male' if sx == 'm' else 'female'}) -----")
        for name, lo, hi in reversed(BODYFAT_CATEGORIES[sx]):
            line = f"{name:<15}{fmt_bf_range(lo, hi)}"
            if markers[sx].get(name):
                line += f"   <- {', '.join(markers[sx][name])}"
            print(line)
        if change_line:
            print(row("Change", change_line))

    if not pcts and change_line == "":
        print("\n(Set your sex with lean --profile --edit or pass two percentages like: lean --bodyfat 28 22)")


def view_method() -> None:
    print("----- Diet Framework -----")
    for name, summary in DIET_GUIDE:
        print(row(name, summary, w=16))
    print()
    print("----- Exercise Framework -----")
    for name, summary in EXERCISE_GUIDE:
        print(row(name, summary, w=16))


def view_history(conn: sqlite3.Connection, limit: int | None = None) -> None:
    fmt = load_format()
    rows = _query(conn, f"SELECT timestamp, {', '.join(ALL_FIELDS)} FROM entries ORDER BY timestamp ASC, id ASC")
    if limit is not None and limit >= 0:
        rows = rows[-limit:] if limit else []
    print("----- History -----")
    if not rows:
        print("No entries logged yet.")
        return
    for r in rows:
        parts: list[str] = []
        if r["weight_kg"] is not None:
            parts.append(f"weight={fmt_mass(r['weight_kg'], fmt)}")
        bf_bits = [f"{k.replace('_cm', '')}={fmt_length(r[k], fmt)}" for k in BODYFAT_FIELDS if r[k] is not None]
        if bf_bits:
            parts.append("bf(" + ", ".join(bf_bits) + ")")
        prof_bits = [f"{k}={r[k]}" for k in PROFILE_FIELDS if r[k] is not None]
        if prof_bits:
            parts.append("profile(" + ", ".join(prof_bits) + ")")
        print(f"  {fmt_ts(r['timestamp'])} | {', '.join(parts) if parts else 'empty'}")


# --- CLI --------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="lean",
        usage="lean [--help] [--all] [--method] [--profile] [--bodyfat [NUM NUM]] [--history] [--format [UNIT]] [--edit]",
        description="Track weight and body fat estimates.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        allow_abbrev=False,
        add_help=False,
        epilog="Examples: lean --all | lean --method | lean --profile | lean --profile --edit | "
               "lean --bodyfat | lean --bodyfat 28 22 | lean --history | lean --format cm",
    )
    p.add_argument("--help", action="help", help="show this help message and exit")
    p.add_argument("--all", dest="views", action="append_const", const="all", help="all reports")
    p.add_argument("--method", dest="views", action="append_const", const="method", help="diet and exercise habits for getting lean")
    p.add_argument("--profile", dest="views", action="append_const", const="profile", help="profile info")
    p.add_argument("--bodyfat", nargs="*", type=float, metavar="NUM", help="show body fat ranges or two-value delta")
    p.add_argument("--body-fat-percentage", dest="legacy_bf", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--history", action="store_true", help="show entry history")
    p.add_argument("--format", nargs="?", const="", default=None, choices=["", *FORMAT_CHOICES], metavar="UNIT", help="show or set format: in, cm, lb, kg")
    p.add_argument("--edit", action="store_true", help="update values")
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
    is_all = "all" in raw_views
    bf_pcts: list[float] | None = [] if args.legacy_bf and args.bodyfat is None else args.bodyfat
    has_bf = bf_pcts is not None
    format_arg = args.format
    has_history = args.history
    has_format = format_arg is not None

    if not (raw_views or has_bf or has_history or has_format):
        parser.error("choose what to run: --all, --method, --profile, --bodyfat, --history, or --format")
    if is_all and (len(raw_views) > 1 or has_bf or has_history or has_format or args.edit):
        parser.error("--all can't be combined with other options")

    views = list(dict.fromkeys(ALL_VIEWS if is_all else raw_views))
    targets = [v for v in views if v in EDIT_HANDLERS] + (["bodyfat"] if has_bf else [])

    if args.edit:
        unknown = [v for v in targets if v not in EDIT_HANDLERS]
        if unknown:
            parser.error(f"cannot edit view(s): {', '.join(unknown)}")

    conn = get_conn()
    reports: dict[str, Callable[[], None]] = {
        "method": view_method,
        "profile": lambda: view_profile(conn),
        "bodyfat": lambda p=bf_pcts: view_bodyfat(conn, p),
        "history": lambda lim=(5 if is_all else None): view_history(conn, limit=lim),
        "format": view_format,
    }

    steps: list[Callable[[], None]] = []
    if has_format and not is_all:
        steps.append(view_format if format_arg == "" else lambda u=format_arg: set_format_unit(u))
    if args.edit:
        if has_history:
            steps.append(lambda: edit_history(conn))
        steps.extend(lambda t=t: EDIT_HANDLERS[t](conn) for t in targets)
    else:
        run_views = list(views) + (["bodyfat"] if has_bf and "bodyfat" not in views else [])
        steps.extend(reports[v] for v in run_views)
        if has_history and "history" not in run_views:
            steps.append(lambda: view_history(conn))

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
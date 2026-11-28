#!/usr/bin/env python3
"""lean - track calorie deficit and body fat estimates.

Self-contained SQLite tracker at ~/.local/share/lean/lean.db using a
single append-only `entries` table with partial snapshots per edit.
Latest non-null values per field are resolved by scanning backward.
`--edit --clear` nulls or prunes stored fields for a topic.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timedelta
import json
import math
import os
import re
import sqlite3
import sys
from typing import Any, Callable

APP_DIR = os.path.expanduser("~/.local/share/lean")
DB_PATH = os.path.join(APP_DIR, "lean.db")

CM_PER_IN = 2.54
LB_PER_KG = 2.20462
KCAL_PER_LB = 3500.0
WEEKS_PER_MONTH = 52.0 / 12.0

ACTIVITY = {"sedentary": 1.2, "light": 1.375, "moderate": 1.55, "very": 1.725, "athlete": 1.9}
PROFILE_FIELDS = ("sex", "height_cm", "age", "activity_level")
BODYFAT_FIELDS = ("waist_cm", "neck_cm", "hip_cm")
ALL_FIELDS = (*PROFILE_FIELDS, "weight_kg", "intake_kcal", *BODYFAT_FIELDS)
SQL_TYPES = {"sex": "TEXT", "activity_level": "TEXT", "age": "INTEGER"}

BODYFAT_CATEGORIES = {
    "m": [("Essential Fat", 0, 5), ("Athletes", 6, 13), ("Fitness", 14, 17), ("Average", 18, 24), ("Obese", 25, 999)],
    "f": [("Essential Fat", 0, 13), ("Athletes", 14, 20), ("Fitness", 21, 24), ("Average", 25, 31), ("Obese", 32, 999)],
}
TOPIC_FIELDS = {
    "profile": [*PROFILE_FIELDS, "weight_kg", "intake_kcal"],
    "weight": ["weight_kg"],
    "intake": ["intake_kcal"],
    "bodyfat": [*BODYFAT_FIELDS],
}
ALL_VIEWS = ("profile", "weight", "intake", "bodyfat", "bodyfat-ranges", "deficit", "surplus", "loss", "gain")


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


def parse_kcal(raw: str) -> float:
    try:
        val = float(raw.strip().lower().replace("kcal", "").replace(",", ""))
    except ValueError as exc:
        raise ValueError("Enter calories as a number, e.g. 2000") from exc
    if val < 0:
        raise ValueError("Calories can't be negative")
    return val


def parse_percent(raw: str) -> float:
    try:
        val = float(raw.strip().rstrip("%"))
    except ValueError as exc:
        raise ValueError(f"'{raw}' isn't a number") from exc
    if not 0 < val < 100:
        raise ValueError(f"{raw} isn't a valid percentage (use 1-99)")
    return val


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


def fmt_weeks(weeks: float) -> str:
    whole = max(1, round(weeks))
    return f"~{whole} week{'s' if whole != 1 else ''} (~{weeks / WEEKS_PER_MONTH:.1f} months)"


def fmt_ts(ts: str | None) -> str:
    return ts.replace("T", " ") if ts else "unknown time"


# --- CALCULATIONS -----------------------------------------------------

def calc_tdee(sex: str, weight_kg: float, height_cm: float, age: int, activity: str) -> float:
    bmr = 10.0 * weight_kg + 6.25 * height_cm - 5.0 * age + (5.0 if sex == "m" else -161.0)
    return bmr * ACTIVITY[activity]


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


def rate_kcal(lb_per_week: float) -> float:
    return lb_per_week * KCAL_PER_LB / 7.0


def kcal_rate(daily_delta: float) -> float:
    return abs(daily_delta) * 7.0 / KCAL_PER_LB


def safe_floor(sex: str) -> float:
    return 1500.0 if sex == "m" else 1200.0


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


def tdee_from_snap(snap: dict[str, Any]) -> float | None:
    if all(snap.get(f) is not None for f in (*PROFILE_FIELDS, "weight_kg")):
        return calc_tdee(snap["sex"], snap["weight_kg"], snap["height_cm"], snap["age"], snap["activity_level"])
    return None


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


def warn_low_intake(conn: sqlite3.Connection, fields: dict[str, Any]) -> None:
    if "intake_kcal" not in fields:
        return
    snap = snapshot(conn, (*PROFILE_FIELDS, "weight_kg"))
    tdee = tdee_from_snap(snap)
    if tdee is not None:
        floor = max(tdee - rate_kcal(2.0), safe_floor(snap["sex"]))
        if fields["intake_kcal"] < floor:
            print(f"\n[!] Below general safe minimum (~{floor:.0f} kcal/day); rapid loss risks lean mass.")


def edit_profile(conn: sqlite3.Connection) -> None:
    cur = snapshot(conn, (*PROFILE_FIELDS, "weight_kg", "intake_kcal"))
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
    fields.update(ask_opt_field(cur, "intake_kcal", "Calorie intake today (kcal)", lambda v: f"{v:.0f}", parse_kcal))
    if not fields:
        print("\nNothing changed.")
        return
    insert_entry(conn, **fields)
    print("\n[+] Profile updated.")
    warn_low_intake(conn, fields)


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


def log_inline_value(conn: sqlite3.Connection, kind: str, raw_val: str, *, as_json: bool = False) -> dict[str, Any]:
    if kind == "weight":
        val = parse_mass(raw_val, "weight")
        ts = insert_entry(conn, weight_kg=val)
        payload: dict[str, Any] = {
            "type": "log_weight",
            "timestamp": ts,
            "weight_kg": round(val, 4),
            "weight_lb": round(kg_to_lb(val), 2),
        }
        if not as_json:
            print(f"[+] Weight logged: {kg_to_lb(val):.1f} lb ({val:.1f} kg)")
        return payload

    val = parse_kcal(raw_val)
    ts = insert_entry(conn, intake_kcal=val)
    if not as_json:
        print(f"[+] Intake logged: {val:.0f} kcal")
        warn_low_intake(conn, {"intake_kcal": val})
    return {"type": "log_intake", "timestamp": ts, "intake_kcal": val}


EDIT_HANDLERS: dict[str, Callable[[sqlite3.Connection], None]] = {
    "profile": edit_profile,
    "bodyfat": edit_bodyfat,
}


# --- REPORT BUILDERS (TEXT + JSON) ------------------------------------

def _measured_bf(snap: dict[str, Any]) -> tuple[str, float]:
    need(snap, PROFILE_FIELDS, "Profile incomplete", "lean --profile --edit")
    sex = snap["sex"]
    bf_req = ["waist_cm", "neck_cm"] + (["hip_cm"] if sex == "f" else [])
    need(snap, bf_req, "Log your measurements first", "lean --bodyfat --edit")
    try:
        return sex, calc_bodyfat(sex, snap["waist_cm"], snap["neck_cm"], snap["height_cm"], snap["hip_cm"])
    except ValueError as exc:
        raise LeanError(f"Measurements don't produce a valid result ({exc})") from exc


def view_profile(conn: sqlite3.Connection, *, as_json: bool = False) -> dict[str, Any]:
    vals = snapshot(conn, (*PROFILE_FIELDS, "weight_kg", "intake_kcal"))
    h, w, k = vals["height_cm"], vals["weight_kg"], vals["intake_kcal"]
    data: dict[str, Any] = {
        "type": "profile",
        "sex": vals["sex"],
        "age": vals["age"],
        "height_cm": round(h, 2) if h is not None else None,
        "height_ft_in": cm_to_ft_in(h) if h is not None else None,
        "weight_kg": round(w, 4) if w is not None else None,
        "weight_lb": round(kg_to_lb(w), 2) if w is not None else None,
        "intake_kcal": k,
        "activity_level": vals["activity_level"],
    }
    if not as_json:
        if not any(v is not None for v in vals.values()):
            print("No profile set yet. Run: lean --profile --edit")
            return data
        print("----- Profile -----")
        print(row("Sex", vals["sex"] or "not set"))
        print(row("Age", str(vals["age"]) if vals["age"] else "not set"))
        print(row("Height", f"{h:.1f}cm ({cm_to_ft_in(h)})" if h else "not set"))
        print(row("Weight", f"{kg_to_lb(w):.1f} lb ({w:.1f} kg)" if w is not None else "not set"))
        print(row("Intake", f"{k:.0f} kcal" if k is not None else "not set"))
        print(row("Activity level", vals["activity_level"] or "not set"))
    return data


def view_weight(conn: sqlite3.Connection, *, as_json: bool = False) -> dict[str, Any]:
    w, ts = latest_with_ts(conn, "weight_kg")
    avg, n = rolling_avg(conn, "weight_kg", days=7)
    data: dict[str, Any] = {
        "type": "weight",
        "weight_kg": round(w, 4) if w is not None else None,
        "weight_lb": round(kg_to_lb(w), 2) if w is not None else None,
        "timestamp": ts,
        "avg_7d_kg": round(avg, 4) if avg is not None else None,
        "avg_7d_lb": round(kg_to_lb(avg), 2) if avg is not None else None,
        "samples_7d": n,
    }
    if not as_json:
        if w is None:
            print("No weight logged yet. Run: lean --weight 165lb or lean --profile --edit")
            return data
        print("----- Weight -----")
        print(row("Latest", f"{kg_to_lb(w):.1f} lb ({w:.1f} kg)"))
        print(row("Logged at", fmt_ts(ts)))
        if avg is not None and n > 1:
            print(row("7-day avg", f"{kg_to_lb(avg):.1f} lb ({avg:.1f} kg, {n} logs)"))
    return data


def view_intake(conn: sqlite3.Connection, *, as_json: bool = False) -> dict[str, Any]:
    k, ts = latest_with_ts(conn, "intake_kcal")
    avg, n = rolling_avg(conn, "intake_kcal", days=7)
    data: dict[str, Any] = {
        "type": "intake",
        "intake_kcal": k,
        "timestamp": ts,
        "avg_7d_kcal": round(avg, 1) if avg is not None else None,
        "samples_7d": n,
    }
    if not as_json:
        if k is None:
            print("No intake logged yet. Run: lean --intake 2000 or lean --profile --edit")
            return data
        print("----- Intake -----")
        print(row("Latest", f"{k:.0f} kcal"))
        print(row("Logged at", fmt_ts(ts)))
        if avg is not None and n > 1:
            print(row("7-day avg", f"{avg:.0f} kcal/day ({n} logs)"))
    return data


def view_weight_change(conn: sqlite3.Connection, direction: str, *, as_json: bool = False) -> dict[str, Any]:
    snap = snapshot(conn, (*PROFILE_FIELDS, "weight_kg", "intake_kcal"))
    need(snap, PROFILE_FIELDS, "Profile incomplete", "lean --profile --edit")
    need(snap, ("weight_kg",), "Log your weight first", "lean --weight 165lb or lean --profile --edit")
    sex = snap["sex"]
    tdee = calc_tdee(sex, snap["weight_kg"], snap["height_cm"], snap["age"], snap["activity_level"])
    is_loss = direction == "loss"
    sign = "-" if is_loss else "+"
    rates = [0.5, 1.0, 2.0]
    targets = [
        {
            "rate_lb_per_week": (tdee - rate_kcal(r)) if is_loss else (tdee + rate_kcal(r)),
            "signed_rate_lb_per_week": -r if is_loss else r,
            "kcal_per_day": round((tdee - rate_kcal(r)) if is_loss else (tdee + rate_kcal(r)), 1),
        }
        for r in rates
    ]
    floor = max(tdee - rate_kcal(2.0), safe_floor(sex)) if is_loss else None
    below_floor = bool(is_loss and snap["intake_kcal"] is not None and floor is not None and snap["intake_kcal"] < floor)
    data: dict[str, Any] = {
        "type": direction,
        "tdee_kcal": round(tdee, 1),
        "targets": targets,
        "safe_floor_kcal": round(floor, 1) if floor is not None else None,
        "below_safe_floor": below_floor,
    }
    if not as_json:
        print(f"----- {'Weight Loss' if is_loss else 'Weight Gain'} -----")
        print(f"TDEE:                    {tdee:.0f} kcal/day (maintenance)")
        for name, rate in (("Mild weight " + direction + "   ", 0.5),
                           ("Weight " + direction + "        ", 1.0),
                           ("Extreme weight " + direction + "", 2.0)):
            target = tdee - rate_kcal(rate) if is_loss else tdee + rate_kcal(rate)
            print(f"{name} ({sign}{rate:.1f} lb/wk):  ~{target:.0f} kcal/day")
        if below_floor and floor is not None:
            print(f"\n[!] Intake is below general safe minimum (~{floor:.0f} kcal/day).")
    return data


def view_bodyfat(conn: sqlite3.Connection, *, as_json: bool = False) -> dict[str, Any]:
    sex, pct = _measured_bf(snapshot(conn, (*PROFILE_FIELDS, *BODYFAT_FIELDS)))
    cat = bf_category(sex, pct)
    data = {"type": "bodyfat", "sex": sex, "bodyfat_pct": round(pct, 2), "category": cat}
    if not as_json:
        print("----- Body Fat -----")
        print(row("Estimate", f"{pct:.1f}%"))
        print(row("Category", cat))
        print("(Navy method estimate -- accuracy varies at extremes)")
    return data


def view_bodyfat_ranges(conn: sqlite3.Connection, *, as_json: bool = False) -> dict[str, Any]:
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
    ranges_by_sex = {
        sx: [{"category": name, "min_pct": lo, "max_pct": hi, "label": fmt_bf_range(lo, hi)}
             for name, lo, hi in reversed(BODYFAT_CATEGORIES[sx])]
        for sx in sexes
    }
    data = {"type": "bodyfat-ranges", "current": current, "ranges": ranges_by_sex}
    if not as_json:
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
    return data


def view_goal(conn: sqlite3.Connection, values: list[float], *, as_json: bool = False) -> dict[str, Any]:
    snap = snapshot(conn, (*PROFILE_FIELDS, "weight_kg", "intake_kcal", *BODYFAT_FIELDS))
    need(snap, ("weight_kg",), "Log your weight first", "lean --weight 165lb or lean --profile --edit")
    if len(values) == 2:
        start, goal = values
    else:
        _, start = _measured_bf(snap)
        goal = values[0]

    w_lb = kg_to_lb(snap["weight_kg"])
    target_lb = (w_lb * (1.0 - start / 100.0)) / (1.0 - goal / 100.0)
    delta_lb = target_lb - w_lb
    losing = delta_lb < 0
    chg = f"{abs(goal - start):.1f}".rstrip("0").rstrip(".")
    tdee = tdee_from_snap(snap)
    intake = snap["intake_kcal"]

    data: dict[str, Any] = {
        "type": "goal",
        "start_pct": start,
        "goal_pct": goal,
        "current_weight_lb": round(w_lb, 2),
        "target_weight_lb": round(target_lb, 2),
        "delta_lb": round(delta_lb, 2),
        "delta_kg": round(delta_lb / LB_PER_KG, 2),
        "losing": losing,
        "tdee_kcal": round(tdee, 1) if tdee is not None else None,
        "intake_kcal": intake,
    }
    if as_json:
        return data

    if abs(goal - start) < 0.05:
        print(f"Body fat is already {start:.1f}% -- nothing to change.")
        return data

    print("----- Body Fat Goal -----")
    print(row("Body fat", f"{start:.1f}% -> {goal:.1f}% ({'Lose' if losing else 'Gain'} {chg}%)"))
    print(row("Weight", f"{w_lb:.1f} lb -> {target_lb:.1f} lb"))
    print(row(f"Weight to {'lose' if losing else 'gain'}", f"{abs(delta_lb):.1f} lb ({abs(delta_lb) / LB_PER_KG:.1f} kg)"))
    print("\nEstimated time:")
    if tdee is not None and intake is not None:
        net = tdee - intake
        if net == 0:
            print(f"  At your intake ({intake:.0f} kcal): maintenance, so no change")
        elif (net > 0) == losing:
            rate = kcal_rate(net)
            print(f"  At your intake ({intake:.0f} kcal, {rate:.2f} lb/wk): {fmt_weeks(abs(delta_lb) / rate)}")
        else:
            print(f"  At your intake ({intake:.0f} kcal) you're in a {'surplus' if net < 0 else 'deficit'}, moving the other way")

    for rate in (0.5, 1.0):
        line = f"  At {rate:.1f} lb/wk"
        if tdee is not None:
            kcal = tdee - rate_kcal(rate) if losing else tdee + rate_kcal(rate)
            line += f" (~{kcal:.0f} kcal/day)"
            if losing and kcal < safe_floor(snap["sex"]):
                line += " [!] below general safe minimum"
        print(f"{line}: {fmt_weeks(abs(delta_lb) / rate)}")
    print("\n(Rough estimate: assumes lean mass stays constant and 3,500 kcal = 1 lb fat.)")
    return data


def view_intake_balance(conn: sqlite3.Connection, want: str | None = None, *, as_json: bool = False) -> dict[str, Any]:
    snap = snapshot(conn, (*PROFILE_FIELDS, "weight_kg", "intake_kcal"))
    need(snap, PROFILE_FIELDS, "Profile incomplete", "lean --profile --edit")
    if snap["weight_kg"] is None or snap["intake_kcal"] is None:
        raise LeanError("Log your weight and intake first", "lean --weight 165lb --intake 2000 or lean --profile --edit")
    tdee = calc_tdee(snap["sex"], snap["weight_kg"], snap["height_cm"], snap["age"], snap["activity_level"])
    intake = snap["intake_kcal"]
    raw_delta = tdee - intake
    net = 0.0 if abs(raw_delta) < 0.5 else raw_delta
    state = "deficit" if net > 0 else "surplus" if net < 0 else "maintenance"
    weekly_lb = ( -kcal_rate(net) if state == "deficit" else kcal_rate(net) ) if state != "maintenance" else 0.0

    data: dict[str, Any] = {
        "type": want or "balance",
        "tdee_kcal": round(tdee, 1),
        "intake_kcal": intake,
        "daily_delta_kcal": round(raw_delta, 1),
        "state": state,
        "est_weekly_lb": round(weekly_lb, 3),
    }
    if not as_json:
        print(f"----- {'Surplus' if (want or state) == 'surplus' else 'Deficit'} -----")
        print(row("TDEE", f"{tdee:.0f} kcal/day"))
        print(row("Intake", f"{intake:.0f} kcal"))
        print(row("Daily delta", f"{'+' if raw_delta > 0 else ''}{raw_delta:.0f} kcal vs TDEE"))
        if state == "maintenance":
            print(row("Balance", "0 kcal/day (maintenance)"))
        elif want and want != state:
            print(f"No {want}: you're in a {state}.")
        else:
            sign = "-" if state == "deficit" else "+"
            print(row("Deficit" if state == "deficit" else "Surplus", f"{sign}{abs(net):.0f} kcal/day"))
            print(row("Est. weekly", f"{sign}{kcal_rate(net):.2f} lb/wk (rough)"))
    return data


def view_history(conn: sqlite3.Connection, limit: int = 10, *, as_json: bool = False) -> dict[str, Any]:
    rows = conn.execute(
        f"SELECT timestamp, {', '.join(ALL_FIELDS)} FROM entries ORDER BY timestamp DESC, id DESC LIMIT ?",
        (limit,),
    ).fetchall()
    items = []
    for r in rows:
        entry: dict[str, Any] = {"timestamp": r["timestamp"]}
        for f in ALL_FIELDS:
            if r[f] is not None:
                entry[f] = r[f]
        items.append(entry)
    data = {"type": "history", "limit": limit, "entries": items}
    if not as_json:
        print(f"----- Recent Entries (up to {limit}) -----")
        if not rows:
            print("No entries logged yet.")
            return data
        for r in rows:
            parts = []
            if r["weight_kg"] is not None:
                parts.append(f"weight={kg_to_lb(r['weight_kg']):.1f}lb ({r['weight_kg']:.1f}kg)")
            if r["intake_kcal"] is not None:
                parts.append(f"intake={r['intake_kcal']:.0f}kcal")
            bf_bits = [f"{k.replace('_cm', '')}={r[k]:.1f}cm" for k in BODYFAT_FIELDS if r[k] is not None]
            if bf_bits:
                parts.append("bf(" + ", ".join(bf_bits) + ")")
            prof_bits = [f"{k}={r[k]}" for k in PROFILE_FIELDS if r[k] is not None]
            if prof_bits:
                parts.append("profile(" + ", ".join(prof_bits) + ")")
            print(f"  {fmt_ts(r['timestamp'])} | {', '.join(parts) if parts else 'empty'}")
    return data


# --- CLEAR & CLI ------------------------------------------------------

def clear_topic(conn: sqlite3.Connection, topic: str, assume_yes: bool = False, *, as_json: bool = False) -> dict[str, Any]:
    if topic not in TOPIC_FIELDS:
        raise LeanError(f"{topic} is calculated rather than stored", "lean --profile --edit --clear")
    fields = TOPIC_FIELDS[topic]
    count = conn.execute(f"SELECT COUNT(*) FROM entries WHERE {' OR '.join(f + ' IS NOT NULL' for f in fields)}").fetchone()[0]
    if count == 0:
        if not as_json:
            print(f"Nothing stored for {topic}.")
        return {"type": "clear", "topic": topic, "cleared_entries": 0, "status": "empty"}
    label = "profile (including weight and intake)" if topic == "profile" else topic
    if not as_json:
        print(f"This permanently deletes all {count} stored {label} entr{'y' if count == 1 else 'ies'}.")
        if not assume_yes and input("Continue? [y/N] ").strip().lower() not in ("y", "yes"):
            print("[!] Cancelled.")
            return {"type": "clear", "topic": topic, "cleared_entries": 0, "status": "cancelled"}
    with conn:
        conn.execute(f"UPDATE entries SET {', '.join(f + ' = NULL' for f in fields)}")
        conn.execute("DELETE FROM entries WHERE " + " AND ".join(f"{f} IS NULL" for f in ALL_FIELDS))
    if not as_json:
        print(f"[+] Cleared {topic}.")
    return {"type": "clear", "topic": topic, "cleared_entries": count, "status": "cleared"}


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="lean", description="Track calorie deficit and body fat estimates.",
        formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False,
        epilog="Examples: lean --profile | lean --profile --edit | lean --weight 165lb --intake 2000 | "
               "lean --deficit --json | lean --loss | lean --bodyfat-ranges | lean --goal 22 17 | lean --all",
    )
    view_flags = [
        ("--profile", "profile", "profile info"),
        ("--loss", "loss", "weight loss calorie targets"),
        ("--gain", "gain", "weight gain calorie targets"),
        ("--deficit", "deficit", "calorie deficit"),
        ("--surplus", "surplus", "calorie surplus"),
        ("--bodyfat", "bodyfat", "estimated body fat % and category"),
        ("--bodyfat-ranges", "bodyfat-ranges", "body fat category ranges"),
        ("--all", "all", "all reports"),
    ]
    for flag, view_name, help_text in view_flags:
        p.add_argument(flag, dest="views", action="append_const", const=view_name, help=help_text)
    p.add_argument("--body-fat-percentage", dest="views", action="append_const", const="bodyfat", help=argparse.SUPPRESS)
    p.add_argument("--weight", nargs="?", const="", default=None, metavar="VAL", help="view weight, or log inline")
    p.add_argument("--intake", nargs="?", const="", default=None, metavar="VAL", help="view intake, or log inline")
    p.add_argument("--goal", nargs="+", metavar="PCT", help="body fat projection [CURRENT] GOAL")
    p.add_argument("--history", nargs="?", const=10, type=int, metavar="N", help="show recent entries (default: 10)")
    p.add_argument("--edit", action="store_true", help="update values")
    p.add_argument("--clear", action="store_true", help="clear topic data (with --edit)")
    p.add_argument("-y", dest="yes", action="store_true", help="skip --clear prompt")
    p.add_argument("--json", action="store_true", help="output data as JSON")
    return p


def run_step(fn: Callable[[], dict[str, Any]], collected: list[dict[str, Any]], *, as_json: bool) -> int:
    try:
        payload = fn()
        if as_json:
            collected.append(payload)
        return 0
    except LeanError as exc:
        if as_json:
            collected.append({"error": str(exc), "hint": exc.hint})
        else:
            print(f"[-] {exc}.")
            if exc.hint:
                print(f"    Run: {exc.hint}")
        return 1
    except SystemExit as exc:
        return 1 if exc.code not in (None, 0) else 0


def main() -> None:
    parser = build_parser()
    args = parser.parse_args()
    as_json = bool(args.json)
    raw_views = args.views or []
    raw_goal = args.goal or []
    weight_arg = args.weight
    intake_arg = args.intake

    if weight_arg == "" or intake_arg == "":
        parser.error("--weight and --intake require a value when logging inline, or omit to view")
    if as_json and args.edit:
        parser.error("--json cannot be combined with interactive --edit")

    has_inline = weight_arg is not None or intake_arg is not None
    if not (raw_views or raw_goal or has_inline or args.history is not None):
        parser.error("choose what to run: --profile, --weight, --intake, --bodyfat, --goal, --history, or --all")
    if "all" in raw_views and (len(raw_views) > 1 or raw_goal or has_inline or args.history is not None or args.edit or args.clear):
        parser.error("--all can't be combined with other options")
    if args.clear and not args.edit:
        parser.error("--clear must be combined with --edit")
    if has_inline and (args.edit or args.clear):
        parser.error("inline --weight/--intake cannot be combined with --edit or --clear")
    if raw_goal and (args.edit or args.clear or len(raw_goal) > 2):
        parser.error("--goal takes 1 or 2 percentages and cannot be used with --edit or --clear")
    if args.history is not None and (args.edit or args.clear or args.history <= 0):
        parser.error("--history takes a positive number and cannot be used with --edit or --clear")

    try:
        goal_vals = [parse_percent(v) for v in raw_goal]
    except ValueError as exc:
        parser.error(str(exc))

    views = list(dict.fromkeys(ALL_VIEWS if "all" in raw_views else raw_views))
    if args.edit:
        unknown = [v for v in views if v not in EDIT_HANDLERS]
        if unknown:
            parser.error(f"cannot edit/clear view(s): {', '.join(unknown)}")

    conn = get_conn()
    reports: dict[str, Callable[[], dict[str, Any]]] = {
        "profile": lambda: view_profile(conn, as_json=as_json),
        "weight": lambda: view_weight(conn, as_json=as_json),
        "intake": lambda: view_intake(conn, as_json=as_json),
        "bodyfat": lambda: view_bodyfat(conn, as_json=as_json),
        "bodyfat-ranges": lambda: view_bodyfat_ranges(conn, as_json=as_json),
        "deficit": lambda: view_intake_balance(conn, "deficit", as_json=as_json),
        "surplus": lambda: view_intake_balance(conn, "surplus", as_json=as_json),
        "loss": lambda: view_weight_change(conn, "loss", as_json=as_json),
        "gain": lambda: view_weight_change(conn, "gain", as_json=as_json),
    }

    steps: list[Callable[[], dict[str, Any]]] = []
    if args.clear:
        steps = [lambda t=t: clear_topic(conn, t, args.yes or as_json, as_json=as_json) for t in views]
    elif args.edit:
        steps = [lambda t=t: (EDIT_HANDLERS[t](conn) or {"type": f"edit_{t}"}) for t in views]
    else:
        if weight_arg is not None:
            steps.append(lambda w=weight_arg: log_inline_value(conn, "weight", w, as_json=as_json))
        if intake_arg is not None:
            steps.append(lambda k=intake_arg: log_inline_value(conn, "intake", k, as_json=as_json))
        steps.extend(reports[v] for v in views)
        if goal_vals:
            steps.append(lambda: view_goal(conn, goal_vals, as_json=as_json))
        if args.history is not None:
            steps.append(lambda: view_history(conn, args.history, as_json=as_json))

    status = 0
    collected: list[dict[str, Any]] = []
    try:
        for idx, fn in enumerate(steps):
            if idx and not as_json:
                print()
            status = max(status, run_step(fn, collected, as_json=as_json))
    except (KeyboardInterrupt, EOFError):
        if as_json:
            print(json.dumps({"error": "Cancelled"}, indent=2))
        else:
            print("\n[!] Cancelled.")
        sys.exit(1)
    finally:
        conn.close()

    if as_json:
        print(json.dumps({"results": collected}, indent=2))
    if status:
        sys.exit(status)


if __name__ == "__main__":
    main()
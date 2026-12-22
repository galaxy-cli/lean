# `lean`

A self-contained Python CLI for tracking body weight and Navy-method body fat estimates in SQLite, paired with built-in reference guides for getting lean via nutrition and bodyweight training.

Data is stored locally at `~/.local/share/lean/lean.db` in a single append-only `entries` table, with display unit preferences persisted at `~/.local/share/lean/format.json`.

---

## Requirements

- Python 3.10+ (uses standard library modules only)
- `nano` (or another editor configured via `$EDITOR`) if using `lean --history --edit`

---

## Installation

Save the script as `lean` (or `lean.py`), make it executable, and place it somewhere on your `PATH`:

```bash
chmod +x lean
mkdir -p ~/.local/bin
mv lean ~/.local/bin/lean
```

---

## Usage

```text
usage: lean [--help] [--all] [--method] [--profile] [--bodyfat [NUM NUM]] [--history] [--format [UNIT]] [--edit]
```

### Viewing Reports & Formatting

```bash
lean --all              # Show method, profile, bodyfat, last 5 history entries, and format
lean --method           # Show diet and bodyweight exercise frameworks
lean --profile          # Show latest profile details (sex, age, height, activity level)
lean --bodyfat          # Show body fat category ranges (highlights your current estimate if available)
lean --bodyfat 28 22    # Calculate body fat delta (e.g. `Lose 6.0%`) with essential/obesity bounds
lean --history          # Show full entry history chronologically (oldest first, latest last)
lean --format           # Show current display units (defaults to `in` and `lb`)
lean --format cm        # Set length display unit (`in` or `cm`)
lean --format kg        # Set mass display unit (`lb` or `kg`)
```

You can combine flags in a single invocation, such as `lean --method --profile --bodyfat`.

### Logging & Editing Data

Weight is entered during measurement updates (`lean --bodyfat --edit`) and shown in `--history`:

```bash
lean --profile --edit   # Interactively set or update sex, height, age, and activity level
lean --bodyfat --edit   # Interactively log weight, neck, waist, and hip (for female)
lean --history --edit   # Open entries in `nano` for bulk editing, adding, or deleting
```

---

## How Data Is Stored

`lean` writes partial snapshots to `~/.local/share/lean/lean.db` (`entries` table) and stores unit preferences in `~/.local/share/lean/format.json`:

- Each edit inserts a timestamped row with only the fields provided (leaving other columns `NULL`).
- `snapshot()` resolves the latest non-null value for each requested field by scanning rows in `timestamp DESC, id DESC` order.
- `lean --history` prints all entries in `timestamp ASC, id ASC` order so older entries appear first and the latest entry appears last (`lean --all` limits that history section to the last 5 entries).
- When editing history via `lean --history --edit`, existing `[entry id=...]` blocks update matching rows in place, blocks without an `id` insert new rows, and omitted blocks delete those rows. Any entry whose fields all end up `NULL` is automatically deleted.

---

## Built-In Frameworks (`lean --method`)

- **Plate Method & Hara Hachi Bu:** Uses **3/10 vegetables (30%)**, **1/10 protein (10%)**, and **1/10 whole grains (10%)** on the plate alongside a modified **80% fullness** approach.
- **Meal Frequency:** Keeps **2–3 structured meals/day** without constant grazing.
- **Exercise:** Focuses on **bodyweight compound movements** using **high sets and low reps** (for example, 5–6 sets of 3–6 clean reps), a **slow 3-second lowering (eccentric) phase**, and gradual leverage or range-of-motion progression.
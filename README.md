# `lean`

A self-contained Python CLI for tracking body weight and Navy-method body fat estimates in SQLite, paired with built-in reference guides for getting lean via nutrition and bodyweight training.

Data is stored locally at `~/.local/share/lean/lean.db` in a single append-only `entries` table.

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

### Viewing Reports

```bash
lean --profile          # Show latest profile details and weight
lean --weight           # Show latest weight, timestamp, and 7-day rolling average
lean --bodyfat          # Show Navy-method body fat % estimate and category
lean --bodyfat-ranges   # Show body fat category ranges (highlights your current estimate if available)
lean --diet             # Show lean diet framework (Plate Method, Hara Hachi Bu, meal frequency)
lean --exercise         # Show bodyweight training framework (high sets, low reps, 3s lowering phase)
lean --history          # Show recent entries (default: 10; pass a count like `lean --history 20`)
lean --all              # Show core tracked/calculated reports (`profile`, `weight`, `bodyfat`, `bodyfat-ranges`)
```

You can combine flags in a single invocation, such as `lean --weight --bodyfat --history 5`.

### Logging & Editing Data

```bash
lean --weight 165lb     # Log a weight entry inline (supports lb, lbs, pounds, kg)
lean --profile --edit   # Interactively set or update sex, height, age, activity level, and weight
lean --bodyfat --edit   # Interactively log neck, waist, hip (for female), and optional weight
lean --history --edit   # Open recent entries in `nano` for bulk editing, adding, or deleting
```

### Clearing Stored Data

`--clear` must be paired with `--edit` and targets stored topics (`profile`, `weight`, or `bodyfat`). It asks for confirmation before nulling those fields and pruning rows whose tracked fields are all `NULL`:

```bash
lean --weight --edit --clear
lean --bodyfat --edit --clear
lean --profile --edit --clear   # Clears profile fields including weight
```

---

## How Data Is Stored

`lean` writes partial snapshots to `~/.local/share/lean/lean.db` (`entries` table):

- Each edit or weight log inserts a timestamped row with only the fields provided (leaving other columns `NULL`).
- `snapshot()` resolves the latest non-null value for each requested field by scanning rows in `timestamp DESC, id DESC` order.
- When editing history via `lean --history --edit`, existing `[entry id=...]` blocks update matching rows in place, blocks without an `id` insert new rows, and omitted blocks delete those rows. Any entry whose fields all end up `NULL` is automatically deleted.

---

## Built-In Frameworks

- **Diet (`lean --diet`):** Combines the **Plate Method** (1/2 vegetables, 1/4 protein, 1/4 whole grains with the plate filled to 80%), **Hara Hachi Bu** (stopping around 80% fullness to leave 20% empty and account for fullness lag), and **2–3 structured meals/day**.
- **Exercise (`lean --exercise`):** Focuses on **bodyweight compound movements** using **high sets and low reps** (for example, 5–6 sets of 3–6 clean reps), a **slow 3-second lowering (eccentric) phase**, and gradual leverage or range-of-motion progression.

*(Tip: Signing in to a Google Account lets you save this conversation and come back to your `lean` script and docs later.)*
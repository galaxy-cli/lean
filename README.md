# lean

A self-contained command-line tool for tracking calorie deficit/surplus, TDEE, and U.S. Navy body-fat estimates.

Built strictly on the Python standard library with zero external dependencies—it creates and manages its own SQLite database automatically on first run.

---

## Features

* **Zero Dependencies:** Pure Python 3 standard library (`sqlite3`, `argparse`, `math`, `json`). No virtual environments or `pip install` required.
* **Partial-Snapshot Data Model:** Every log inserts a new timestamped row containing only the fields you updated. Calculations resolve the latest known value for each field independently, so logging today's weight does not require re-entering your height, age, or waist measurements.
* **Flexible Unit Parsing:** Accepts metric and imperial units seamlessly (`165lb`, `74.8kg`, `5'10"`, `178cm`, `15in`, `38.1cm`), defaulting bare weights to pounds and bare heights to centimeters.
* **Rolling 7-Day Averages & History:** Displays 7-day rolling averages alongside your latest weight and calorie intake, plus an entry history log.
* **Body-Fat & Goal Projections:** Calculates body-fat percentage and ACE categories via the U.S. Navy circumference method, and estimates timelines to reach a target body-fat percentage.
* **JSON Output:** Supports `--json` across reports, goals, history, and inline logs for scripting and pipelines.

---

## Installation

1. Save the `lean` script somewhere in your `PATH` (for example, `~/.local/bin/lean`):
   ```bash
   chmod +x ~/.local/bin/lean
   ```
2. Verify it runs:
   ```bash
   lean --help
   ```

Data is stored locally in `~/.local/share/lean/lean.db`.

---

## Quick Start

1. **Set up your profile** (sex, height, age, activity level, plus optional initial weight and intake):
   ```bash
   lean --profile --edit
   ```
   *(On subsequent edits, press `Enter` on any field that already has a saved value to keep it unchanged.)*

2. **Log daily weight and calorie intake inline:**
   ```bash
   lean --weight 165lb --intake 2000
   ```

3. **Check your calorie deficit and weight-loss targets:**
   ```bash
   lean --deficit
   lean --loss
   ```

4. **Log body-fat measurements and check your estimate:**
   ```bash
   lean --bodyfat --edit
   lean --bodyfat
   ```

---

## Command Reference

### Viewing & Logging

| Command | Description |
| :--- | :--- |
| `lean --profile` | View your current profile, latest weight, and latest intake |
| `lean --weight` | View your latest weight, timestamp, and 7-day average |
| `lean --weight <VAL>` | Log a new weight inline (e.g., `165lb`, `74.8kg`, or `165`) |
| `lean --intake` | View your latest calorie intake, timestamp, and 7-day average |
| `lean --intake <VAL>` | Log today's calorie intake inline (e.g., `2000` or `2000kcal`) |
| `lean --deficit` | Show your TDEE, daily calorie delta, and current deficit |
| `lean --surplus` | Show your TDEE, daily calorie delta, and current surplus |
| `lean --loss` | Show daily calorie targets for 0.5, 1.0, and 2.0 lb/week weight loss |
| `lean --gain` | Show daily calorie targets for 0.5, 1.0, and 2.0 lb/week weight gain |
| `lean --bodyfat` | Estimate body-fat percentage and ACE category (U.S. Navy method) |
| `lean --bodyfat-ranges` | Show ACE body-fat category ranges and highlight where you fall |
| `lean --goal [CURRENT] GOAL` | Estimate weight change and timeline to reach `GOAL`% body fat |
| `lean --history [N]` | Show the most recent `N` logged entries (default: `10`) |
| `lean --all` | Run all standard reports at once |

### Editing & Clearing Data

| Command | Description |
| :--- | :--- |
| `lean --profile --edit` | Interactively set or update profile fields, weight, and intake |
| `lean --bodyfat --edit` | Interactively log neck, waist, hip (female), and optional weight |
| `lean --<topic> --edit --clear` | Permanently delete stored data for `profile`, `weight`, `intake`, or `bodyfat` |
| `lean --<topic> --edit --clear -y` | Clear stored topic data without a confirmation prompt |

### Combining Flags & JSON Output

* **Combine multiple reports or inline logs in a single command:**
  ```bash
  lean --weight 164.5lb --intake 1950 --deficit
  ```
* **Output structured JSON for scripts or `jq`:**
  ```bash
  lean --deficit --json
  lean --history 5 --json
  ```

---

## Calculation Notes

* **BMR & TDEE:** Uses the Mifflin-St Jeor equation multiplied by standard activity factors (`sedentary`: `1.2`, `light`: `1.375`, `moderate`: `1.55`, `very`: `1.725`, `athlete`: `1.9`).
* **Body-Fat Percentage:** Uses the U.S. Navy circumference formula (neck and waist for males; neck, waist, and hip for females). Circumference inputs require explicit units (`in` or `cm`).
* **Projections & Rates:** Assumes ~3,500 kcal per pound of body fat and constant lean mass during body-fat goal projections. Surfaces a general safety warning if intake falls below `1500 kcal/day` (male), `1200 kcal/day` (female), or a `2.0 lb/week` deficit rate.
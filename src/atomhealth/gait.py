"""Walking and running quality from Apple Health (iPhone and Apple Watch), one row per day.

The phone sends a `gait_day` envelope per day: {"day": "yyyy-MM-dd", "values": {"asym": 6.4, "speed": 4.8, ...}}.
Apple reports left/right asymmetry only as one overall percentage, so this tracks the *same body over time*:
falling asymmetry and double support, rising step length, speed and steadiness mean walking is improving.
`SPECS` mirrors `Gait.specs` in the iOS app (key, unit, direction, Apple's usual bands).
"""
import json
import time

FEED_DAYS = 400

# key, title, unit, decimals, better (+1 higher / -1 lower), ok edge, warn edge, plausible max, running?, one-line meaning
SPECS = [
    ("asym", "Walking asymmetry", "%", 1, -1, 10, 20, 100, False, "how uneven your steps are between the legs"),
    ("dsupport", "Double support", "%", 1, -1, 32, 40, 100, False, "time both feet are on the ground"),
    ("steplen", "Step length", "cm", 0, 1, None, None, 200, False, "distance covered per step"),
    ("speed", "Walking speed", "km/h", 1, 1, None, None, 30, False, "your usual walking pace"),
    ("steady", "Walking steadiness", "%", 0, 1, 52, 20, 100, False, "how stable you are on your feet"),
    ("rspeed", "Running speed", "km/h", 1, 1, None, None, 50, True, "your running pace"),
    ("rstride", "Running stride", "m", 2, 1, None, None, 5, True, "distance per running stride"),
    ("rcontact", "Ground contact", "ms", 0, -1, None, None, 1000, True, "time each foot stays on the ground while running"),
    ("rosc", "Vertical oscillation", "cm", 1, -1, None, None, 30, True, "how much you bounce while running"),
]
LIMITS = {s[0]: s[7] for s in SPECS}


def spec_dicts():
    return [{"key": k, "title": t, "unit": u, "dp": dp, "better": b, "ok": ok, "warn": w, "running": r, "about": about}
            for k, t, u, dp, b, ok, w, _mx, r, about in SPECS]


def clean(values):
    """Validated {key: float}; raises ValueError for an unknown key or an implausible value."""
    if not isinstance(values, dict) or not values:
        raise ValueError("no values")
    out = {}
    for k, v in values.items():
        if k not in LIMITS or isinstance(v, bool) or not isinstance(v, (int, float)) or not (0 <= v <= LIMITS[k]):
            raise ValueError(f"bad gait value {k}")
        out[k] = round(float(v), 3)
    return out


def feed(db, now=None):
    now = now or time.time()
    cutoff = time.strftime("%Y-%m-%d", time.localtime(now - FEED_DAYS * 86400))
    days = []
    for r in db.execute("SELECT day, data FROM gait_days WHERE day>=? ORDER BY day", (cutoff,)):
        try:
            days.append({"day": r["day"], **json.loads(r["data"])})
        except ValueError:
            continue
    upd = db.execute("SELECT MAX(updated_at) FROM gait_days").fetchone()[0]
    return {"days": days, "specs": spec_dicts(), "updated": upd}

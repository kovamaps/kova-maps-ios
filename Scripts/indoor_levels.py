"""Validate complete floor expressions before gate inference or IMDF export."""
import re

_NUMBER = r"[+-]?[0-9]+(?:\.[0-9]+)?"
_PART = re.compile(rf"({_NUMBER})(?:\s*-\s*({_NUMBER}))?")
# Only recover a scalar followed by a separate OSM key/value assignment.
_GLUED = re.compile(rf"({_NUMBER})\s*([a-zA-Z_][\w:]*)=([^;=]+)")


def clean_level(raw):
    value = str(raw).strip()
    # Some lists use an underscore in place of the space after a comma.
    # Require an entire integer list, preserving 0,_5 as two explicit levels.
    if re.fullmatch(r"[+-]?\d+(?:,_[+-]?\d+)+", value):
        value = value.replace(",_", ";")
    glued = _GLUED.fullmatch(value)
    if glued:
        if glued[2].lower() in {"level", "repeat_on", "min_level", "max_level"} or not glued[3].strip():
            return None
        value = glued[1]
    for item in value.split(";"):
        # Preserve the app's comma list and decimal-comma conventions.
        item = item.strip()
        if re.fullmatch(r"[+-]?\d+(?:,\s*[+-]?\d+)+", item):
            parts = item.replace(",", ".").split() if item.endswith(",5") and item.count(",") == 1 else item.split(",")
        else:
            parts = [item]
        for part in parts:
            match = _PART.fullmatch(part.strip())
            if not match:
                return None
            lo, hi = float(match[1]), float(match[2] or match[1])
            if not (-50 <= lo <= 200 and -50 <= hi <= 200 and abs(hi - lo) <= 60):
                return None
    return value

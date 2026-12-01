"""One record per agent session: its workstream id, the plan it works on, and the harness running it.

Each record is `<sessionId>.json` in `default_dir()`. Python callers import this module; pwsh callers
run it as a CLI (`set`, `get`, `dir`), except the reads agent-statusline.ps1 needs, which read the file
directly (sessionWorkstream.ps1's Read-SessionWorkstreamId and Get-SessionPlanFile).

Two writers updating one session's record at the same moment can lose one update: each reads, merges and
replaces the whole file.
"""
import argparse
import json
import os
import re
import sys
import tempfile
from pathlib import Path

FIELDS = ("workstreamId", "planFile", "harness")

# sessionWorkstream.ps1's Get-SessionWorkstreamDir names the same dir; sessionWorkstream.Tests.ps1 checks they agree.
_DEFAULT_DIR = Path(os.path.abspath(__file__)).parents[3] / "auto" / "sessionWorkstreams"

_SESSION_ID = re.compile(r"^[A-Za-z0-9_-]+$")
_CONTROL = re.compile(r"[\x00-\x1f\x7f]")
_DISPLAY_MAX_LENGTH = 40

# path -> (mtime_ns, size, parsed record): a statusline can re-render several times a second.
_record_cache: dict[str, tuple[int, int, dict]] = {}


def default_dir() -> Path:
    return _DEFAULT_DIR


def read(session_id: str, record_dir: Path | str | None = None) -> dict:
    """Every field recorded for the session; {} when it has no record."""
    json_path, txt_path = _paths(session_id, record_dir)
    if json_path.exists():
        return _from_json(json_path.read_text(encoding="utf-8"))
    if txt_path.exists():
        return _from_txt(txt_path.read_text(encoding="utf-8"))
    return {}


def update(session_id: str, changes: dict[str, str], record_dir: Path | str | None = None) -> None:
    """Sets each field in `changes`; an empty value removes the field, and a record left with no fields is
    deleted. Always writes the .json form, and deletes a legacy .txt."""
    unknown = set(changes) - set(FIELDS)
    if unknown:
        raise ValueError(f"Unknown field(s): {', '.join(sorted(unknown))}")
    json_path, txt_path = _paths(session_id, record_dir)
    record = read(session_id, record_dir)
    for field, value in changes.items():
        if value:
            record[field] = value
        else:
            record.pop(field, None)
    if record:
        json_path.parent.mkdir(parents=True, exist_ok=True)
        # Replaced whole, so a reader (the statusline polls) never sees a half-written file.
        fd, tmp = tempfile.mkstemp(dir=json_path.parent, prefix=f"{session_id}.", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(record, f, indent=2)
            os.replace(tmp, json_path)
        except BaseException:
            os.unlink(tmp)
            raise
    else:
        json_path.unlink(missing_ok=True)
    txt_path.unlink(missing_ok=True)


def workstream_id(session_id: str | None, record_dir: Path | str | None = None) -> str:
    """The session's workstream id for display: its first line, control characters stripped, truncated
    with "..." past 40 characters (as Read-SessionWorkstreamId shows it). "" when there's none, or
    nothing to look it up by, or the record is unreadable: this runs on every statusline render."""
    value = _cached_record(session_id, record_dir).get("workstreamId")
    return _display_form(value) if isinstance(value, str) else ""


def plan_file(session_id: str | None, record_dir: Path | str | None = None) -> str:
    """The plan the session's record names; "" as for `workstream_id`, which it shares a cache with."""
    value = _cached_record(session_id, record_dir).get("planFile")
    return value if isinstance(value, str) else ""


def _cached_record(session_id: str | None, record_dir: Path | str | None) -> dict:
    """The session's record, re-read only when its file changed; {} when there's none or it's unreadable."""
    if not session_id or not _SESSION_ID.match(session_id):
        return {}
    for path, parse in zip(_paths(session_id, record_dir), (_from_json, _from_txt)):
        try:
            st = os.stat(path)
        except OSError:
            continue
        key = str(path)
        cached = _record_cache.get(key)
        if cached and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
            return cached[2]
        try:
            record = parse(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}
        _record_cache[key] = (st.st_mtime_ns, st.st_size, record)
        return record
    return {}


def _paths(session_id: str, record_dir: Path | str | None) -> tuple[Path, Path]:
    if not session_id or not _SESSION_ID.match(session_id):
        raise ValueError(f"Invalid session id: '{session_id}'")
    d = Path(record_dir) if record_dir is not None else default_dir()
    return d / f"{session_id}.json", d / f"{session_id}.txt"


def _from_json(text: str) -> dict:
    record = json.loads(text)
    if not isinstance(record, dict):
        raise ValueError("A session record must be a JSON object")
    return record


# The legacy form: the workstream id alone, in <sessionId>.txt. Records written before 2026-11-30 may
# still be .txt; they age out under the 120-day sweep, so this branch (and sessionWorkstream.ps1's
# Read-SessionWorkstreamId .txt branch) can go from 2027-03-30.
def _from_txt(text: str) -> dict:
    return {"workstreamId": re.split(r"\r?\n", text)[0]}


def _display_form(value: str) -> str:
    line = _CONTROL.sub("", re.split(r"\r?\n", value)[0])
    if len(line) > _DISPLAY_MAX_LENGTH:
        line = line[:_DISPLAY_MAX_LENGTH - 3] + "..."
    return line


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="sessionRecord", description=__doc__.splitlines()[0])
    verbs = parser.add_subparsers(dest="verb", required=True)
    set_verb = verbs.add_parser("set", help="Set fields of a session's record; an empty value clears one.")
    get_verb = verbs.add_parser("get", help="Print a session's record as JSON ({} when none).")
    verbs.add_parser("dir", help="Print the default record dir.")
    for verb in (set_verb, get_verb):
        verb.add_argument("session_id")
        verb.add_argument("--dir", dest="record_dir")
    set_verb.add_argument("--workstream-id", dest="workstreamId")
    set_verb.add_argument("--plan-file", dest="planFile")
    set_verb.add_argument("--harness")
    args = parser.parse_args(argv)

    try:
        if args.verb == "dir":
            print(default_dir())
        elif args.verb == "get":
            print(json.dumps(read(args.session_id, args.record_dir)))
        else:
            changes = {f: getattr(args, f) for f in FIELDS if getattr(args, f) is not None}
            update(args.session_id, changes, args.record_dir)
    except ValueError as e:
        print(e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

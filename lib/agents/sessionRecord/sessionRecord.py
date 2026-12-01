"""One record per agent session: its workstream id, the plan it works on, the harness running it, and the session
it continues.

Each record is `<sessionId>.json` in `default_dir()`. Python callers import this module; pwsh callers
run it as a CLI (`set`, `focus`, `get`, `dir`), except the reads agent-statusline.ps1 needs, which read the file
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

FIELDS = ("workstreamId", "planFile", "harness", "continuedFrom")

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


def focus(session_id: str, *, plan_file: str | None = None, workstream_id: str | None = None,
          continued_from: str | None = None, replace: bool = False, record_dir: Path | str | None = None) -> str:
    """Records what the session is about, once an agent recognizes it: the plan it works on, its workstream id,
    the session it continues, or any of them ("" clears). Refuses, writing nothing, to change or clear a field
    that holds another value unless `replace`; setting the value already held is a no-op. A plan must exist, and
    is stored as its real path.

    `continued_from` is a session id or a unique prefix of one with a record. The predecessor's plan and
    workstream id fill in whichever of the two isn't passed. Returns a note for the caller to show when the
    predecessor had neither on record, else ""."""
    held = read(session_id, record_dir)
    if plan_file:
        if not os.path.isfile(plan_file):
            raise ValueError(f"No such plan file: '{plan_file}'")
        plan_file = os.path.realpath(plan_file).replace("\\", "/")
    note = ""
    if continued_from:
        continued_from, predecessor = _resolve_predecessor(session_id, continued_from, record_dir)
        # The predecessor's plan is a record's value already, so it isn't checked for existence: a plan
        # since moved to done/ is still what this session continues.
        if plan_file is None:
            plan_file = predecessor.get("planFile")
        if workstream_id is None:
            workstream_id = predecessor.get("workstreamId")
        if not predecessor.get("planFile") and not predecessor.get("workstreamId"):
            note = (f"Session {continued_from} has no plan or workstream id on record: only the link was "
                    "recorded.")
    changes: dict[str, str] = {}
    for field, value, same in (("planFile", plan_file, _same_path), ("workstreamId", workstream_id, str.__eq__),
                               ("continuedFrom", continued_from, str.__eq__)):
        current = held.get(field)
        if value is None or (current and value and same(current, value)) or (not current and not value):
            continue
        if current and not replace:
            raise ValueError(f"The session's {field} is already '{current}', not '{value}'. Changing it needs "
                             "--replace (-Replace), which is for when the user says so.")
        changes[field] = value
    if changes:
        update(session_id, changes, record_dir)
    return note


_UUID = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")


def _resolve_predecessor(session_id: str, ref: str, record_dir: Path | str | None) -> tuple[str, dict]:
    """The full id and record of the session `ref` names: an exact id, else the one other session whose
    id it prefixes. A full UUID that matches no record is a session with none: ({id}, {})."""
    if not _SESSION_ID.match(ref):
        raise ValueError(f"Invalid session id: '{ref}'")
    if ref == session_id:
        raise ValueError(f"Session {session_id} can't continue itself.")
    d = Path(record_dir) if record_dir is not None else default_dir()
    ids = {p.stem for pattern in (f"{ref}*.json", f"{ref}*.txt") for p in d.glob(pattern)}
    candidates = sorted(i for i in ids if _SESSION_ID.match(i) and i != session_id)
    if ref in candidates:
        candidates = [ref]
    if len(candidates) > 1:
        raise ValueError(f"Ambiguous session id '{ref}': matches {', '.join(candidates)}")
    if candidates:
        return candidates[0], read(candidates[0], record_dir)
    if _UUID.match(ref):
        return ref, {}
    raise ValueError(f"No session record matches '{ref}'. If that session has no record, pass its full id.")


def _same_path(a: str, b: str) -> bool:
    return os.path.normcase(os.path.realpath(a)) == os.path.normcase(os.path.realpath(b))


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
    focus_verb = verbs.add_parser("focus", help="Record the session's plan and/or workstream id; refuses to change a "
                                                "held value without --replace.")
    get_verb = verbs.add_parser("get", help="Print a session's record as JSON ({} when none).")
    verbs.add_parser("dir", help="Print the default record dir.")
    for verb in (set_verb, focus_verb, get_verb):
        verb.add_argument("session_id")
        verb.add_argument("--dir", dest="record_dir")
    for verb in (set_verb, focus_verb):
        verb.add_argument("--workstream-id", dest="workstreamId")
        verb.add_argument("--plan-file", dest="planFile")
    set_verb.add_argument("--harness")
    focus_verb.add_argument("--continued-from", dest="continuedFrom")
    focus_verb.add_argument("--replace", action="store_true")
    args = parser.parse_args(argv)

    try:
        if args.verb == "dir":
            print(default_dir())
        elif args.verb == "get":
            print(json.dumps(read(args.session_id, args.record_dir)))
        elif args.verb == "focus":
            note = focus(args.session_id, plan_file=args.planFile, workstream_id=args.workstreamId,
                         continued_from=args.continuedFrom, replace=args.replace, record_dir=args.record_dir)
            if note:
                print(note)
        else:
            changes = {f: getattr(args, f, None) for f in FIELDS if getattr(args, f, None) is not None}
            update(args.session_id, changes, args.record_dir)
    except ValueError as e:
        print(e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

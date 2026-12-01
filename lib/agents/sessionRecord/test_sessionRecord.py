import json
import subprocess
import sys
from pathlib import Path

import pytest

import sessionRecord

_SID = "3f2a1b9c-4d5e-6f70-8912-abcdef012345"
_CLI = str(Path(sessionRecord.__file__))


def _json(d: Path, sid: str = _SID) -> dict:
    return json.loads((d / f"{sid}.json").read_text(encoding="utf-8"))


class TestUpdateAndRead:
    def test_writes_a_json_record_with_the_given_fields(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "myproj-123", "planFile": "C:/plans/p.md"}, tmp_path)

        assert _json(tmp_path) == {"workstreamId": "myproj-123", "planFile": "C:/plans/p.md"}
        assert sessionRecord.read(_SID, tmp_path) == {"workstreamId": "myproj-123", "planFile": "C:/plans/p.md"}

    def test_each_field_is_written_independently(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "w"}, tmp_path)
        sessionRecord.update(_SID, {"harness": "pi"}, tmp_path)
        sessionRecord.update(_SID, {"planFile": "p.md"}, tmp_path)

        assert sessionRecord.read(_SID, tmp_path) == {"workstreamId": "w", "harness": "pi", "planFile": "p.md"}

    def test_overwrites_a_field(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "first"}, tmp_path)
        sessionRecord.update(_SID, {"workstreamId": "second"}, tmp_path)

        assert sessionRecord.read(_SID, tmp_path) == {"workstreamId": "second"}

    def test_an_empty_value_removes_the_field(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "w", "harness": "pi"}, tmp_path)
        sessionRecord.update(_SID, {"workstreamId": ""}, tmp_path)

        assert sessionRecord.read(_SID, tmp_path) == {"harness": "pi"}

    def test_an_emptied_record_is_deleted(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "w"}, tmp_path)
        sessionRecord.update(_SID, {"workstreamId": ""}, tmp_path)

        assert list(tmp_path.iterdir()) == []

    def test_creates_the_dir(self, tmp_path):
        d = tmp_path / "new" / "dir"
        sessionRecord.update(_SID, {"workstreamId": "w"}, d)

        assert sessionRecord.read(_SID, d) == {"workstreamId": "w"}

    def test_leaves_no_temp_file_behind(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "w"}, tmp_path)

        assert [p.name for p in tmp_path.iterdir()] == [f"{_SID}.json"]

    def test_a_failed_replace_keeps_the_old_record_and_removes_the_temp_file(self, tmp_path, monkeypatch):
        sessionRecord.update(_SID, {"workstreamId": "old"}, tmp_path)

        def deny(*_):
            raise PermissionError("in use")
        monkeypatch.setattr(sessionRecord.os, "replace", deny)
        with pytest.raises(PermissionError):
            sessionRecord.update(_SID, {"workstreamId": "new"}, tmp_path)

        assert [p.name for p in tmp_path.iterdir()] == [f"{_SID}.json"]
        assert sessionRecord.read(_SID, tmp_path) == {"workstreamId": "old"}

    def test_rejects_an_unknown_field(self, tmp_path):
        with pytest.raises(ValueError, match="Unknown field"):
            sessionRecord.update(_SID, {"color": "red"}, tmp_path)

    def test_read_is_empty_when_the_session_has_no_record(self, tmp_path):
        assert sessionRecord.read(_SID, tmp_path) == {}

    @pytest.mark.parametrize("sid", ["../x", "a b", "", "x.y"])
    def test_rejects_a_session_id_that_could_escape_the_dir(self, tmp_path, sid):
        with pytest.raises(ValueError, match="Invalid session id"):
            sessionRecord.update(sid, {"workstreamId": "w"}, tmp_path)
        with pytest.raises(ValueError, match="Invalid session id"):
            sessionRecord.read(sid, tmp_path)

    def test_defaults_to_the_default_dir(self, tmp_path, monkeypatch):
        monkeypatch.setattr(sessionRecord, "_DEFAULT_DIR", tmp_path)
        sessionRecord.update(_SID, {"workstreamId": "w"})

        assert sessionRecord.read(_SID) == {"workstreamId": "w"}
        assert (tmp_path / f"{_SID}.json").exists()


class TestMigrationFromTxt:
    def test_read_takes_the_workstream_id_from_a_legacy_txt(self, tmp_path):
        (tmp_path / f"{_SID}.txt").write_text("myproj-1\r\nignored", encoding="utf-8")

        assert sessionRecord.read(_SID, tmp_path) == {"workstreamId": "myproj-1"}

    def test_update_carries_the_txt_id_into_json_and_deletes_the_txt(self, tmp_path):
        (tmp_path / f"{_SID}.txt").write_text("myproj-1", encoding="utf-8")

        sessionRecord.update(_SID, {"harness": "copilot"}, tmp_path)

        assert _json(tmp_path) == {"workstreamId": "myproj-1", "harness": "copilot"}
        assert not (tmp_path / f"{_SID}.txt").exists()

    def test_json_wins_over_a_txt(self, tmp_path):
        (tmp_path / f"{_SID}.txt").write_text("old", encoding="utf-8")
        (tmp_path / f"{_SID}.json").write_text('{"workstreamId": "new"}', encoding="utf-8")

        assert sessionRecord.read(_SID, tmp_path) == {"workstreamId": "new"}

    def test_clearing_the_last_field_deletes_the_txt_too(self, tmp_path):
        (tmp_path / f"{_SID}.txt").write_text("old", encoding="utf-8")

        sessionRecord.update(_SID, {"workstreamId": ""}, tmp_path)

        assert list(tmp_path.iterdir()) == []


class TestWorkstreamIdDisplay:
    def test_returns_the_id_recorded_for_the_session(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "myproj-123"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == "myproj-123"

    def test_reads_a_legacy_txt(self, tmp_path):
        (tmp_path / f"{_SID}.txt").write_text("myproj-123", encoding="utf-8")
        assert sessionRecord.workstream_id(_SID, tmp_path) == "myproj-123"

    def test_empty_when_the_session_has_none(self, tmp_path):
        sessionRecord.update("other-session", {"workstreamId": "myproj-123"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == ""

    def test_empty_when_the_record_has_no_workstream_id(self, tmp_path):
        sessionRecord.update(_SID, {"harness": "pi"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == ""

    def test_empty_without_a_session_id(self, tmp_path):
        assert sessionRecord.workstream_id(None, tmp_path) == ""

    def test_empty_for_a_session_id_that_could_escape_the_dir(self, tmp_path):
        (tmp_path / "x.json").write_text('{"workstreamId": "outside"}', encoding="utf-8")
        sub = tmp_path / "sub"
        sub.mkdir()
        assert sessionRecord.workstream_id("../x", sub) == ""

    @pytest.mark.parametrize("content", ["{not json", "[1, 2]", '{"workstreamId": 7}'])
    def test_empty_for_a_malformed_record(self, tmp_path, content):
        (tmp_path / f"{_SID}.json").write_text(content, encoding="utf-8")
        assert sessionRecord.workstream_id(_SID, tmp_path) == ""

    def test_first_line_only_with_control_characters_stripped(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "a\x1b[31mb\tc\r\nsecond line"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == "a[31mbc"

    def test_truncates_long_ids(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "x" * 60}, tmp_path)
        out = sessionRecord.workstream_id(_SID, tmp_path)
        assert len(out) == 40 and out.endswith("...")

    def test_picks_up_a_changed_id(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "first"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == "first"
        sessionRecord.update(_SID, {"workstreamId": "second-id"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == "second-id"

    def test_serves_an_unchanged_file_from_the_cache(self, tmp_path, monkeypatch):
        sessionRecord.update(_SID, {"workstreamId": "cached"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == "cached"
        monkeypatch.setattr(Path, "read_text", lambda *a, **k: pytest.fail("re-read an unchanged record"))

        assert sessionRecord.workstream_id(_SID, tmp_path) == "cached"


class TestPlanFile:
    def test_returns_the_plan_recorded_for_the_session(self, tmp_path):
        sessionRecord.update(_SID, {"planFile": "C:/plans/myplan.md"}, tmp_path)
        assert sessionRecord.plan_file(_SID, tmp_path) == "C:/plans/myplan.md"

    def test_empty_when_the_record_has_no_plan(self, tmp_path):
        sessionRecord.update(_SID, {"workstreamId": "myproj-123"}, tmp_path)
        assert sessionRecord.plan_file(_SID, tmp_path) == ""

    def test_empty_when_the_session_has_no_record(self, tmp_path):
        assert sessionRecord.plan_file(_SID, tmp_path) == ""

    def test_empty_without_a_valid_session_id(self, tmp_path):
        assert sessionRecord.plan_file(None, tmp_path) == ""
        assert sessionRecord.plan_file("../x", tmp_path) == ""

    @pytest.mark.parametrize("content", ["{not json", "[1, 2]", '{"planFile": 7}'])
    def test_empty_for_a_malformed_record(self, tmp_path, content):
        (tmp_path / f"{_SID}.json").write_text(content, encoding="utf-8")
        assert sessionRecord.plan_file(_SID, tmp_path) == ""

    def test_picks_up_a_changed_plan(self, tmp_path):
        sessionRecord.update(_SID, {"planFile": "a.md"}, tmp_path)
        assert sessionRecord.plan_file(_SID, tmp_path) == "a.md"
        sessionRecord.update(_SID, {"planFile": "bb.md"}, tmp_path)
        assert sessionRecord.plan_file(_SID, tmp_path) == "bb.md"

    def test_shares_the_cache_with_workstream_id(self, tmp_path, monkeypatch):
        sessionRecord.update(_SID, {"planFile": "a.md", "workstreamId": "ws"}, tmp_path)
        assert sessionRecord.workstream_id(_SID, tmp_path) == "ws"
        monkeypatch.setattr(Path, "read_text", lambda *a, **k: pytest.fail("re-read an unchanged record"))

        assert sessionRecord.plan_file(_SID, tmp_path) == "a.md"


def test_default_dir_is_this_repos_auto_sessionWorkstreams():
    prefs_root = Path(sessionRecord.__file__).parents[3]
    assert sessionRecord.default_dir() == prefs_root / "auto" / "sessionWorkstreams"


class TestCli:
    def _run(self, *args):
        return subprocess.run([sys.executable, _CLI, *args], capture_output=True, text=True)

    def test_set_then_get(self, tmp_path):
        r = self._run("set", _SID, "--workstream-id=w1", "--plan-file=C:/p.md", "--harness=claude", "--dir", str(tmp_path))
        assert r.returncode == 0, r.stderr

        r = self._run("get", _SID, "--dir", str(tmp_path))
        assert json.loads(r.stdout) == {"workstreamId": "w1", "planFile": "C:/p.md", "harness": "claude"}

    def test_set_with_an_empty_value_clears_the_field(self, tmp_path):
        self._run("set", _SID, "--workstream-id=w1", "--harness=claude", "--dir", str(tmp_path))
        self._run("set", _SID, "--workstream-id=", "--dir", str(tmp_path))

        assert sessionRecord.read(_SID, tmp_path) == {"harness": "claude"}

    def test_get_prints_an_empty_object_for_no_record(self, tmp_path):
        r = self._run("get", _SID, "--dir", str(tmp_path))
        assert r.returncode == 0 and json.loads(r.stdout) == {}

    def test_invalid_session_id_fails_with_a_message(self, tmp_path):
        r = self._run("set", "..\\evil", "--workstream-id=w", "--dir", str(tmp_path))
        assert r.returncode == 1
        assert "Invalid session id" in r.stderr
        assert list(tmp_path.iterdir()) == []

    def test_dir_prints_the_default_dir(self):
        r = self._run("dir")
        assert r.stdout.strip() == str(sessionRecord.default_dir())

    def test_main_in_process(self, tmp_path, capsys):
        # The subprocess tests above don't register with coverage; this one does.
        assert sessionRecord.main(["set", _SID, "--workstream-id=w", "--dir", str(tmp_path)]) == 0
        assert sessionRecord.main(["get", _SID, "--dir", str(tmp_path)]) == 0
        assert json.loads(capsys.readouterr().out) == {"workstreamId": "w"}
        assert sessionRecord.main(["set", "a b", "--harness=x", "--dir", str(tmp_path)]) == 1
        assert sessionRecord.main(["dir"]) == 0

"""Reads that leave most of the ledger unparsed give the answer that a full parse gives (SH1-731).

- `linear-state --parent` and the request lineage (attempt budgets) parse only the task files that can name the
  parent or the request: an id in another letter case, behind a JSON escape or in a torn file still counts, and one
  that stands in another field does not.
"""

import json
from pathlib import Path
import shutil
import sys
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import tasks  # noqa: E402
from test_ledger_read_limits import task_id  # noqa: E402
import test_linear  # noqa: E402 - the module: its LinearTest must not be collected here again


def escaped(text):
    """text with every character as a JSON escape."""
    return "".join("\\u%04x" % ord(character) for character in text)


class Parsed:
    """Counts the task records json.loads returns while it is active."""

    def __enter__(self):
        self.ids, original = [], json.loads

        def counting(*args, **options):
            value = original(*args, **options)
            record = value.get("task", value) if isinstance(value, dict) else None
            if isinstance(record, dict) and "topic" in record:
                self.ids.append(record["id"])
            return value
        self.patch = mock.patch.object(json, "loads", counting)
        self.patch.start()
        return self

    def __exit__(self, *_exc):
        self.patch.stop()


class FilesCase(unittest.TestCase):
    """A files ledger made by tasks.py (test_linear's fixture), and records written beside it by hand."""

    setUp, run_cli, new, tracked, mutate, state, update = (getattr(test_linear.LinearTest, name) for name in (
        "setUp", "run_cli", "new", "tracked", "mutate", "state", "update"))

    def write(self, number, text=None, **fields):
        """The task.json of a task that tasks.py did not make: fields, or text as it is."""
        record = {"id": task_id(number), "owner": self.owner, "topic": "by hand", "state": "running",
                  "attempts": [], "history": [], **fields}
        folder = self.root / task_id(number)
        folder.mkdir(mode=0o700, exist_ok=True)
        (folder / "task.json").write_text(json.dumps(record, ensure_ascii=False, indent=2) if text is None else text,
                                          encoding="utf-8")
        return record


class ParentTests(FilesCase):
    def linear(self, number, parent, state="In Progress", **fields):
        return self.write(number, linear={"child": f"SH1-{1000 + number}", "parent": parent, "state": state,
                                          "history": []}, **fields)

    def close(self, task):
        return self.state(task, "Done", parent=True)

    def test_an_open_child_keeps_the_parent_open_however_its_file_spells_the_parent(self):
        task = self.tracked(child="SH1-801", parent="SH1-800")
        self.mutate(task, "linear-state", "--state", "Canceled", "--note", "x")
        self.update(task, "cancelled")
        spellings = {"as it is": "SH1-800", "lower case": "sh1-800", "mixed case": "Sh1-800"}
        for label, spelling in spellings.items():
            with self.subTest(label):
                self.linear(1, spelling)
                with self.assertRaisesRegex(ValueError, "known child is open"):
                    self.close(task)
        for label, spelling in {"escaped": escaped("SH1-800"), "one escape": "SH1\\u002d800"}.items():
            with self.subTest(label):
                record = self.linear(1, "PARENT")
                self.write(1, text=json.dumps(record).replace('"PARENT"', f'"{spelling}"'))
                with self.assertRaisesRegex(ValueError, "known child is open"):
                    self.close(task)
        self.linear(1, "SH1-8000")   # another parent whose name starts with this one
        self.assertEqual(self.close(task)["task"]["id"], task["id"])

    def test_a_parent_named_only_in_another_field_is_no_child(self):
        task = self.tracked(child="SH1-801", parent="SH1-800")
        self.mutate(task, "linear-state", "--state", "Canceled", "--note", "x")
        self.update(task, "cancelled")
        self.write(1, topic="See SH1-800")
        self.linear(2, "SH1-900", topic="SH1-800")
        self.assertEqual(self.close(task)["task"]["id"], task["id"])

    def test_a_torn_task_file_still_stops_the_command(self):
        task = self.tracked(child="SH1-801", parent="SH1-800")
        self.write(1, text='{\n  "id": "0000000000000001",\n  "owner": "x",\n  "top')
        with self.assertRaises(ValueError):
            self.state(task, "In Progress", parent=True)

    def test_files_that_do_not_name_the_parent_are_not_parsed(self):
        task = self.tracked(child="SH1-801", parent="SH1-800")
        for number in range(1, 30):
            self.linear(number, "SH1-900")
        self.linear(30, "SH1-800")
        with Parsed() as parsed:
            self.state(task, "In Progress", parent=True)
        self.assertEqual({name for name in parsed.ids if int(name, 16) < 100}, {task_id(30)})


class LineageTests(FilesCase):
    def member(self, number, task, **fields):
        """A record in task's request lineage, with one attempt."""
        return self.write(number, origin=task["origin"], lineage=task["lineage"], max_attempts=3,
                          attempts=[{"number": 1}], **fields)

    def members(self, task):
        snapshot = tasks.lineage_snapshot(self.root, task)
        return [row["task"] for row in snapshot["members"]], snapshot["spent"]

    def test_every_attempt_of_the_request_counts_however_its_file_spells_the_request(self):
        task = self.new("--linear-waiver", "fixture")
        key, action = task["origin"]["request_key"], task["origin"]["action_id"]
        self.member(1, task)
        record = self.member(2, task)
        text = json.dumps(record)
        self.write(2, text=text.replace(json.dumps(key), f'"{escaped(key)}"'))
        self.assertNotIn(key, (self.root / task_id(2) / "task.json").read_text())
        self.write(3, topic=f"about {key}", notes={"request_key": key, "action_id": action})
        self.write(4, origin={**task["origin"], "action_id": "another"})
        self.assertEqual(self.members(task), (sorted([task["id"], task_id(1), task_id(2)]), 2))

    def test_a_recorded_member_of_another_request_counts(self):
        task = self.new("--linear-waiver", "fixture")
        self.write(5, attempts=[{"number": 1}, {"number": 2}])
        task["lineage"]["members"] = [task_id(5)]
        self.assertEqual(self.members(task), (sorted([task["id"], task_id(5)]), 2))
        shutil.rmtree(self.root / task_id(5))
        with self.assertRaisesRegex(ValueError, "lineage history is missing"):
            self.members(task)

    def test_a_request_key_that_json_writes_with_escapes_is_found(self):
        for key in ('quote " and \\ back', "依頼 1", "a/b"):
            with self.subTest(key):
                task = self.new("--linear-waiver", "fixture")
                task["origin"]["request_key"] = key
                task["lineage"]["index_head"] = tasks.append_lineage_index(
                    self.root, task["origin"], {"kind": "member", "task_id": task["id"],
                                                "origin_receipt_sha256": task["origin"]["receipt_sha256"]}, create=True)
                tasks.save_task(self.root, task)
                record = self.member(1, task)
                self.write(1, text=json.dumps(record).replace("a/b", "a\\/b"))   # ASCII: 依頼 as \u escapes
                self.assertEqual(self.members(task), (sorted([task["id"], task_id(1)]), 1))

    def test_files_outside_the_lineage_are_not_parsed(self):
        task = self.new("--linear-waiver", "fixture")
        for number in range(1, 30):
            self.write(number)
        self.member(30, task)
        with Parsed() as parsed:
            self.members(task)
        self.assertEqual({name for name in parsed.ids if int(name, 16) < 100}, {task_id(30)})


if __name__ == "__main__":
    unittest.main()

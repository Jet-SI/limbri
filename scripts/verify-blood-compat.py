#!/usr/bin/env python3
"""Read-only input fixture tests for the built Limbri executable (stdlib only)."""
import base64
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile, ZIP_DEFLATED


ROOT = Path(__file__).resolve().parents[1]
APP = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "target/limbri-blood"


def convert(mode, source, target, expect=0):
    before = source.read_bytes()
    old = target.read_bytes() if target.exists() else None
    proc = subprocess.run([APP, mode, source, target], timeout=20, check=False)
    assert proc.returncode == expect, (mode, source, proc.returncode)
    assert before == source.read_bytes(), "input modified"
    if expect:
        assert (target.read_bytes() if target.exists() else None) == old
        return None
    return json.loads(target.read_bytes())


def check(tmp):
    legacy = tmp / "旧版.limbri"
    legacy.write_text('{"title":"枝序","children":[],"collapsed":false}', encoding="utf-8")
    v1 = tmp / "new.limbri"
    data = convert("--roundtrip", legacy, v1)
    assert data["schema_version"] == 1 and data["sheets"][0]["root"]["title"] == "枝序"
    convert("--roundtrip", legacy, v1, 2)
    bad = tmp / "bad.limbri"
    bad.write_text(json.dumps(dict(data, schema_version=999)))
    convert("--roundtrip", bad, tmp / "absent", 1)
    bad.write_text(json.dumps(dict(data, unknown_field=True)))
    convert("--roundtrip", bad, tmp / "absent", 1)
    bad.write_text(json.dumps(dict(data, sheets=data["sheets"] * 2)))
    convert("--roundtrip", bad, tmp / "absent", 1)

    fixture = tmp / "规划.zip"
    root = {
        "id": "root", "title": "规划", "structureClass": "org-chart",
        "children": {
            "attached": [
                {"id": "a", "title": "想法", "notes": {"plain": {"content": "来源"}},
                 "labels": ["待办"], "image": {"src": "xap:resources/a.png"}},
                {"id": "b", "title": "执行", "image": {"src": "xap:resources/b.svg"}, "href": "https://limbri.app"},
            ],
            "summary": [{"id": "s", "title": "概要",
                         "children": {"attached": [{"id": "c", "title": "后续"}]}}],
        },
        "boundaries": [{"range": "(0,1)", "title": "阶段"}],
        "summaries": [{"range": "(0,1)", "topicId": "s"}],
    }
    content = [
        {"title": "一", "rootTopic": root, "relationships": [{"end1Id": "a", "end2Id": "b"}]},
        # IDs are local to a sheet. Reuse them in reverse order with another image
        # and a relation to a child inside a folded summary.
        {"title": "二", "rootTopic": {"id": "root", "title": "复盘",
            "children": {
                "attached": [{"id": "b", "title": "实测"}, {"id": "a", "title": "目标"}],
                "summary": [{"id": "s", "title": "比较", "branch": "folded",
                             "children": {"attached": [{"id": "c", "title": "对照",
                                                         "image": {"src": "resources/a.png"}}]}}],
            },
            "summaries": [{"range": "(0,1)", "topicId": "s"}]},
         "relationships": [{"end1Id": "a", "end2Id": "c", "title": "比较结果"}]},
    ]
    with ZipFile(fixture, "w", ZIP_DEFLATED) as archive:
        archive.writestr("content.json", json.dumps(content, ensure_ascii=False))
        archive.write(ROOT / "assets/icons/kubai/plus.svg", "resources/b.svg")
        archive.write(ROOT / "assets/brand/limbri.png", "resources/a.png")
    out = tmp / "converted.limbri"
    doc = convert("--import-archive", fixture, out)
    convert("--import-archive", fixture, out, 2)
    alias = tmp / "规划.MIND"
    alias.write_bytes(fixture.read_bytes())
    assert len(convert("--mind", alias, tmp / "alias.limbri")["sheets"]) == 2
    convert("--mind", fixture, tmp / "wrong-extension", 1)
    first, second = doc["sheets"]
    assert first["canvas"]["skeleton"] == "OrgDown"
    assert second["root"]["title"] == "复盘"
    a, b = first["root"]["children"]
    assert a["details"]["note"] == "来源" and a["details"]["tags"] == ["待办"]
    assert b["details"]["link"] == "https://limbri.app"
    assert base64.b64decode(a["details"]["image"]).startswith(b"\x89PNG")
    assert base64.b64decode(b["details"]["image"]).startswith(b"\x89PNG")
    marks = {mark["kind"]: mark for mark in first["root"]["annotations"]}
    assert set(marks) == {"summary", "boundary", "relation"}
    for m in marks.values():
        assert m["members"] == [a["id"], b["id"]]
    assert marks["summary"]["summary_topic"]["children"][0]["title"] == "后续"
    reopened = convert("--roundtrip", out, tmp / "roundtrip.limbri")
    assert reopened == doc
    review = reopened["sheets"][1]["root"]
    review_marks = {m["kind"]: m for m in review["annotations"]}
    summary = review_marks["summary"]["summary_topic"]
    assert summary["collapsed"] and summary["title"] == "比较"
    child = summary["children"][0]
    assert child["details"]["image"] == a["details"]["image"]
    relation = review_marks["relation"]
    assert relation["label"] == "比较结果"
    assert relation["members"] == [review["children"][1]["id"], child["id"]]
    # Default settings should still round-trip through the older, strict v1 reader.
    assert set(first["canvas"]) == {"skeleton", "palette", "monochrome", "compact", "background", "straight", "thin"}
    assert set(a["style"]) == {"shape", "fill", "scale", "weight"}
    assert "floating" not in a and "runs" not in a
    first["canvas"].update(font="Menlo", grid=True, show_notes=True, free_layout=True,
                           swatches=["#487DAC", "#488152", "#BB7033", "#806493", "#BD4978", "#116596"])
    a["style"].update(size=24, align="Right", width=160, border="#FFFFFF", border_width=2,
                      font="Georgia", decoration=7, line_end="Arrow", line_width=4)
    b["floating"] = {"x": 321.25, "y": -245, "detached": True}
    styled = tmp / "styled.limbri"
    styled.write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8")
    saved = tmp / "saved.limbri"
    updated = convert("--roundtrip", styled, saved)
    assert convert("--roundtrip", saved, tmp / "reopened.limbri") == updated
    first_saved = updated["sheets"][0]
    for k, v in first["canvas"].items():
        assert first_saved["canvas"][k] == v
    new_a, new_b = first_saved["root"]["children"]
    for k, v in a["style"].items():
        assert new_a["style"][k] == v
    assert new_b["floating"] == b["floating"] and new_b["details"] == b["details"]
    assert first_saved["root"]["annotations"] == first["root"]["annotations"]
    for key, value in (("width", 1), ("font", ""), ("size", 200), ("border", "#XXFF11"), ("unknown", 2)):
        prev = a["style"].get(key)
        a["style"][key] = value
        bad.write_text(json.dumps(doc))
        convert("--roundtrip", bad, tmp / "absent", 1)
        if prev is None:
            del a["style"][key]
        else:
            a["style"][key] = prev

    # Exercise extensions together, including UTF-16 offsets around an emoji.
    a["title"] = "新🌱 Ideas 枝序"
    a["runs"] = [dict(start=4, end=9, weight="Heavy", ink="#774411", size=22,
                      font="Auto", mask=3, bits=2)]
    a["style"].update(shape="Diamond", weight="Light", line="RoundElbow",
                      line_end="Tee", line_width=10, reverse_children=True, branch_rainbow=True)
    first["canvas"].update(flexible_floating=True, topic_overlap=True, line="Angled", line_width=3)
    marks["relation"]["style"] = dict(start_arrow="Ring", end_arrow="Diamond", label_size=18, pattern=2)
    marks["boundary"]["style"] = dict(shape="Bracket", fill="#EEEEDD")
    rich = tmp / "rich.limbri"
    rich.write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8")
    roundtrip = tmp / "rich-saved.limbri"
    extended = convert("--roundtrip", rich, roundtrip)
    assert convert("--roundtrip", roundtrip, tmp / "rich-reopened.limbri") == extended
    reloaded = extended["sheets"][0]
    assert reloaded["root"]["children"][0]["runs"] == a["runs"]
    for key, expected in a["style"].items():
        assert reloaded["root"]["children"][0]["style"][key] == expected
    for key, expected in first["canvas"].items():
        assert reloaded["canvas"][key] == expected
    for mark in reloaded["root"]["annotations"]:
        if mark["kind"] in ("relation", "boundary"):
            for key, expected in marks[mark["kind"]]["style"].items():
                assert mark["style"][key] == expected
    for field, name, invalid in [(a["runs"][0], "start", 2), (a["runs"][0], "end", 1000),
                                 (a["runs"][0], "mask", 1), (a["style"], "weight", "Huge"),
                                 (marks["relation"]["style"], "end_arrow", "???")]:
        previous = field[name]
        field[name] = invalid
        bad.write_text(json.dumps(doc))
        convert("--roundtrip", bad, tmp / "absent", 1)
        field[name] = previous

    with ZipFile(fixture, "a") as archive:
        archive.writestr("manifest.json", '{"encryption":{}}')
    convert("--import-archive", fixture, tmp / "no-export", 1)
    print("OK  legacy upgrade, strict v1, rich titles, styles and free topics, no overwrite, multi-sheet map archives, resources and annotations")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="limbri-compat-") as directory:
        check(Path(directory))

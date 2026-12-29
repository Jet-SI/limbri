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
    legacy.write_text('{"title":"枝间","children":[],"collapsed":false}', encoding="utf-8")
    v1 = tmp / "new.limbri"
    data = convert("--roundtrip", legacy, v1)
    assert data["schema_version"] == 1 and data["sheets"][0]["root"]["title"] == "枝间"
    convert("--roundtrip", legacy, v1, 2)
    bad = tmp / "bad.limbri"
    bad.write_text(json.dumps(dict(data, schema_version=999)))
    convert("--roundtrip", bad, tmp / "absent", 1)
    bad.write_text(json.dumps(dict(data, unknown_field=True)))
    convert("--roundtrip", bad, tmp / "absent", 1)
    bad.write_text(json.dumps(dict(data, sheets=data["sheets"] * 2)))
    convert("--roundtrip", bad, tmp / "absent", 1)

    fixture = tmp / "规划.xmind"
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
        {"title": "二", "rootTopic": {"id": "root", "title": "复盘"}},
    ]
    with ZipFile(fixture, "w", ZIP_DEFLATED) as archive:
        archive.writestr("content.json", json.dumps(content, ensure_ascii=False))
        archive.write(ROOT / "assets/icons/kubai/plus.svg", "resources/b.svg")
        archive.write(ROOT / "assets/brand/limbri.png", "resources/a.png")
    out = tmp / "converted.limbri"
    doc = convert("--xmind", fixture, out)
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
    assert convert("--roundtrip", out, tmp / "roundtrip.limbri") == doc
    with ZipFile(fixture, "a") as archive:
        archive.writestr("manifest.json", '{"encryption":{}}')
    convert("--xmind", fixture, tmp / "no-export", 1)
    print("OK  legacy upgrade, strict v1, no overwrite, multi-sheet XMind, resources and annotations")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="limbri-compat-") as directory:
        check(Path(directory))

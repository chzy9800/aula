"""随堂标记、录音时间轴、课堂分析接口。"""

import os
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from fastapi.testclient import TestClient  # noqa: E402

from aula import config  # noqa: E402
from aula.server import create_app  # noqa: E402

ANALYSIS = {
    "title": "供需", "overview": "讲需求。",
    "key_points": [{"point": "需求定义", "detail": "…", "level": "core", "refs": [1]}],
    "exam_points": [{"point": "定义", "form": "名词解释", "answer": ["x"], "refs": [2]}],
    "confusions": [], "assignments": [],
}


class FakeLLM:
    model = "fake"

    def chat(self, messages, **kwargs):
        return "译文"

    def chat_json(self, messages, **kwargs):
        return dict(ANALYSIS)


class NotesApiTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self._env = os.environ.get("AULA_CONFIG")
        os.environ["AULA_CONFIG"] = str(Path(self._tmp.name) / "config.json")
        settings = config.Settings(data_dir=self._tmp.name, asr_provider="mock", llm_model="fake",
                                   auto_summary_minutes=0, fast_translation=False)
        self.app = create_app(settings)
        self.app.state.engines.client = FakeLLM()
        self.app.state.engines.translator.client = FakeLLM()
        self.client = TestClient(self.app)
        self.sid = self.client.post("/api/sessions", json={"title": "课"}).json()["id"]

    def tearDown(self):
        if self._env is None:
            os.environ.pop("AULA_CONFIG", None)
        else:
            os.environ["AULA_CONFIG"] = self._env
        self._tmp.cleanup()

    def test_client_seq_is_kept(self):
        # Apple 引擎并发翻译：第 2 句先入库，编号不能被服务端重排
        two = self.client.post("/api/sessions/%s/utterance" % self.sid,
                               json={"source": "b", "target": "B", "seq": 2, "start_ms": 5000}).json()
        one = self.client.post("/api/sessions/%s/utterance" % self.sid,
                               json={"source": "a", "target": "A", "seq": 1, "start_ms": 1000}).json()
        self.assertEqual((one["seq"], two["seq"]), (1, 2))
        dup = self.client.post("/api/sessions/%s/utterance" % self.sid,
                               json={"source": "c", "target": "C", "seq": 2}).json()
        self.assertEqual(dup["seq"], 3)

    def test_marks_crud(self):
        base = "/api/sessions/%s/marks" % self.sid
        mark = self.client.post(base, json={"kind": "important", "seq": 3, "at_ms": 9000}).json()
        note = self.client.post(base, json={"kind": "note", "text": "问老师", "at_ms": 1000}).json()
        self.assertEqual(self.client.post(base, json={"kind": "note", "text": " "}).status_code, 400)
        self.assertEqual(self.client.post(base, json={"kind": "bogus"}).status_code, 400)
        self.assertEqual([m["id"] for m in self.client.get(base).json()], [note["id"], mark["id"]])
        self.assertEqual(self.client.patch("%s/%d" % (base, note["id"]), json={"text": "改了"}).json()["text"], "改了")
        self.assertEqual(self.client.delete("%s/%d" % (base, mark["id"])).status_code, 200)
        detail = self.client.get("/api/sessions/%s" % self.sid).json()
        self.assertEqual(len(detail["marks"]), 1)

    def test_recording_timeline_and_cleanup(self):
        base = "/api/sessions/%s/recordings" % self.sid
        first = self.client.post(base, json={}).json()
        self.assertEqual(first["offset_ms"], 0)
        Path(first["path"]).write_bytes(b"x")
        self.client.patch("%s/%d" % (base, first["id"]), json={"duration_ms": 61000})
        second = self.client.post(base, json={}).json()
        self.assertEqual(second["offset_ms"], 61000)       # 续听接在上一段后面
        detail = self.client.get("/api/sessions/%s" % self.sid).json()
        self.assertEqual([r["exists"] for r in detail["recordings"]], [True, False])
        self.client.delete("/api/sessions/%s" % self.sid)
        self.assertFalse(Path(first["path"]).exists())

    def test_analysis_job(self):
        for i, text in enumerate(["La demanda se define como…", "Esto va a caer en el examen."], 1):
            self.client.post("/api/sessions/%s/utterance" % self.sid, json={"source": text, "target": "t", "seq": i})
        url = "/api/sessions/%s/analysis" % self.sid
        self.assertEqual(self.client.get(url).json()["status"], "none")
        self.assertEqual(self.client.post(url).json()["status"], "running")
        body = {}
        for _ in range(50):
            body = self.client.get(url).json()
            if body["status"] != "running":
                break
            time.sleep(0.05)
        self.assertEqual(body["status"], "done")
        content = body["record"]["content"]
        self.assertEqual(content["exam_points"][0]["evidence"], "teacher_exam")
        export = self.client.get("/api/sessions/%s/export" % self.sid).text
        self.assertIn("## 课堂分析", export)
        self.assertIn("老师说会考", export)
        # 老的「总结」接口不该把课堂分析当成总结返回
        self.assertEqual(self.client.get("/api/sessions/%s/summary" % self.sid).status_code, 404)


if __name__ == "__main__":
    unittest.main()

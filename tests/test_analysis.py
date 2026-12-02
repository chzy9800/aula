"""课堂分析：规则标注与复核（不调模型）。"""

from aula import analysis, cues


def _utts():
    rows = [
        "Hoy empezamos el tema tres, la oferta y la demanda.",
        "La demanda se define como la cantidad que los consumidores quieren comprar.",
        "Esto os lo voy a preguntar en el examen, seguro.",
        "Ojo, no confundáis un movimiento a lo largo de la curva con un desplazamiento.",
        "Para el próximo día leed el capítulo cuatro.",
    ]
    return [{"seq": i + 1, "source": s, "target": "", "start_ms": i * 30000} for i, s in enumerate(rows)]


def test_tag_text_finds_teacher_cues():
    assert "exam" in cues.tag_text("esto va a caer en el examen")
    assert "emphasis" in cues.tag_text("Ojo, esto es fundamental")
    assert "definition" in cues.tag_text("se define como el punto donde")
    assert "contrast" in cues.tag_text("no confundáis estos dos conceptos")
    assert "assignment" in cues.tag_text("hay que entregar la práctica el viernes")
    assert "exam" in cues.tag_text("这个期末一定会考")
    assert cues.tag_text("hola a todos") == []


def test_annotate_attaches_marks_and_notes():
    marks = [{"kind": "confused", "seq": 4, "at_ms": 0},
             {"kind": "note", "seq": None, "text": "问老师", "at_ms": 95000}]
    signals = cues.annotate(_utts(), marks)
    assert "confused" in signals[4]["marks"]
    assert signals[4]["notes"] == ["问老师"]          # 95s 落在第 4 句（90s 开始）
    assert "exam" in signals[3]["tags"]


def test_evidence_order():
    signals = cues.annotate(_utts(), [{"kind": "important", "seq": 1, "at_ms": 0}])
    assert cues.evidence_for([3], signals) == "teacher_exam"
    assert cues.evidence_for([4], signals) == "teacher_emphasis"
    assert cues.evidence_for([1], signals) == "student_important"
    assert cues.evidence_for([2], signals) == "ai_guess"


def test_finalize_drops_fake_refs_and_keeps_confusions():
    utts = _utts()
    marks = [{"kind": "confused", "seq": 4, "at_ms": 0}]
    signals = cues.annotate(utts, marks)
    raw = {
        "key_points": [{"point": "需求定义", "detail": "…", "level": "core", "refs": [2]},
                       {"point": "编出来的", "detail": "…", "refs": [99]}],
        "exam_points": [{"point": "需求定义", "form": "名词解释", "answer": ["a", "b"], "refs": [2, 3]}],
        "self_test": [{"question": "（选择）题干", "type": "选择", "answer": "A"}],
        "assignments": [],
        "confusions": [],
    }
    result = analysis.finalize(raw, utts, marks, signals, [])
    assert [p["point"] for p in result["key_points"]] == ["需求定义"]
    assert result["exam_points"][0]["evidence"] == "teacher_exam"
    assert result["exam_points"][0]["answer"] == "a；b"
    assert result["confusions"][0]["seq"] == 4 and result["confusions"][0]["answered"] is False
    assert result["assignments"][0]["refs"] == [5] and result["assignments"][0]["from_rules"]
    assert result["self_test"][0]["question"] == "题干"


def test_render_line_shows_labels_and_notes():
    signals = cues.annotate(_utts(), [{"kind": "exam", "seq": 3, "at_ms": 0},
                                      {"kind": "note", "seq": 3, "text": "重点背", "at_ms": 0}])
    line = analysis.render_line(_utts()[2], signals[3])
    assert line.startswith("#3 [01:00] {考试提示，我标考点}")
    assert "笔记：重点背" in line


# —— 长课：分段、分层合并、重试 ——

import contextlib
import inspect
import json as _json
import re as _re
import unittest

from aula.llm import LLMError

# 这个文件原来按 pytest 写的，但 CI 和本机都用 python -m unittest 跑（没装 pytest），
# 结果一 import pytest 就报错、整份测试从没跑过，CI 每次都红、发失败邮件。
# 换成下面两个小工具 + 文件末尾的 TestCase，unittest 就能把这些 test_ 函数都跑起来。


@contextlib.contextmanager
def _raises(exc_type, match=None):
    """代替 pytest.raises：必须抛出 exc_type，给了 match 就再查报错文字"""
    try:
        yield
    except exc_type as exc:
        if match is not None and not _re.search(match, str(exc)):
            raise AssertionError("报错文字不含 %r：%s" % (match, exc)) from exc
    else:
        raise AssertionError("应该抛出 %s，但没有" % exc_type.__name__)


class _MonkeyPatch:
    """代替 pytest 的 monkeypatch：只用到 setattr，测完还原"""

    def __init__(self):
        self._undo = []

    def setattr(self, target, name, value):
        self._undo.append((target, name, getattr(target, name)))
        setattr(target, name, value)

    def undo(self):
        while self._undo:
            target, name, value = self._undo.pop()
            setattr(target, name, value)


class _ScriptedLLM:
    """按提示词区分分段 / 部分合并 / 最终合并，可设定前几次合并失败。"""
    model = "fake"

    def __init__(self, fail_final=0, truncated_final=0):
        self.calls = {"chunk": 0, "part": 0, "final": 0}
        self.fail_final = fail_final
        self.truncated_final = truncated_final

    def chat_json(self, messages, **kwargs):
        system = messages[0]["content"]
        user = messages[1]["content"]
        if "写出整节课" in system:
            self.calls["final"] += 1
            if self.fail_final > 0:
                self.fail_final -= 1
                raise LLMError("HTTP 502：上游不可用")
            return {"title": "整课", "overview": "o"}
        if "分段抽取" in system:
            self.calls["chunk"] += 1
            first = int(user.split("#", 1)[1].split(" ", 1)[0])
            return {"key_points": [{"point": "段%d" % first, "detail": "x" * 1500, "level": "core", "refs": [first]}],
                    "confusions": [{"seq": first, "teacher_said": "t", "explain": "段内解答"}] if first == 1 else []}
        if "相邻几段" in system:
            self.calls["part"] += 1
            items = _json.loads(user)
            return {"key_points": [kp for it in items for kp in it.get("key_points", [])][:12]}
        self.calls["final"] += 1
        if self.fail_final > 0:
            self.fail_final -= 1
            raise LLMError("HTTP 502：上游不可用")
        if self.truncated_final > 0:
            self.truncated_final -= 1
            return {"title": "第一章", "start_seq": 1}          # 截断后抠出来的内层小对象
        return {"title": "整课", "overview": "o", "key_points": [{"point": "合并", "detail": "d", "refs": [1]}],
                "confusions": []}


def _long_utts(n=900):
    return [{"seq": i + 1, "source": "Frase número %d sobre la economía y el mercado de trabajo en España." % (i + 1),
             "target": "第%d句" % (i + 1), "start_ms": i * 6000} for i in range(n)]


def _no_sleep(monkeypatch):
    monkeypatch.setattr(analysis.time, "sleep", lambda s: None)
    analysis._CHUNK_CACHE.clear()


def test_long_class_covers_every_chunk(monkeypatch):
    _no_sleep(monkeypatch)
    llm = _ScriptedLLM()
    result = analysis.analyze(_long_utts(), [{"kind": "confused", "seq": 1, "at_ms": 0}], llm)
    assert llm.calls["chunk"] >= 8
    assert llm.calls["part"] == 0                     # 不再让模型合并挑重点（实测会丢整块话题）
    assert len({kp["refs"][0] for kp in result["key_points"]}) == llm.calls["chunk"]   # 每段都有代表
    assert result["title"] == "整课"
    assert result["confusions"][0]["explain"] == "段内解答"


def test_headline_failure_does_not_lose_analysis(monkeypatch):
    _no_sleep(monkeypatch)
    result = analysis.analyze(_long_utts(), [], _ScriptedLLM(fail_final=5))
    assert result["key_points"] and result["title"]


def test_truncated_chunk_is_retried(monkeypatch):
    _no_sleep(monkeypatch)

    class Trunc(_ScriptedLLM):
        n = 0

        def chat_json(self, messages, **kwargs):
            if "分段抽取" in messages[0]["content"] and Trunc.n == 0:
                Trunc.n += 1
                return {"title": "第一章", "start_seq": 1}      # 截断后抠出的内层小对象
            return super().chat_json(messages, **kwargs)

    llm = Trunc()
    result = analysis.analyze(_long_utts(), [], llm)
    assert len({kp["refs"][0] for kp in result["key_points"]}) == llm.calls["chunk"]


def test_retry_reuses_cached_chunks(monkeypatch):
    _no_sleep(monkeypatch)

    class Flaky(_ScriptedLLM):
        broken = True

        def chat_json(self, messages, **kwargs):
            if Flaky.broken and "分段抽取" in messages[0]["content"] and "#1 " in messages[1]["content"]:
                raise LLMError("HTTP 502：上游不可用")
            return super().chat_json(messages, **kwargs)

    llm = Flaky()
    with _raises(LLMError):
        analysis.analyze(_long_utts(), [], llm)
    before = llm.calls["chunk"]
    Flaky.broken = False
    analysis.analyze(_long_utts(), [], llm)            # 点重试：只补失败的那段
    assert llm.calls["chunk"] == before + 1


def test_failed_chunk_is_reported_not_dropped(monkeypatch):
    _no_sleep(monkeypatch)

    class Flaky(_ScriptedLLM):
        def chat_json(self, messages, **kwargs):
            if "分段抽取" in messages[0]["content"] and "#1 " in messages[1]["content"]:
                raise LLMError("模型网关连接中断：RemoteDisconnected")
            return super().chat_json(messages, **kwargs)

    with _raises(LLMError, match="段没分析成功"):
        analysis.analyze(_long_utts(), [], Flaky())


def test_cue_false_positives():
    for text in ["Al final del tema veremos el equilibrio.", "Hacemos una prueba con estos datos.",
                 "Es una evaluación de riesgos.", "En la práctica, las empresas no hacen esto.",
                 "La tarea del Estado es redistribuir.", "due to the crisis", "这道题我们来看一下"]:
        assert cues.tag_text(text) == [], text
    assert "exam" in cues.tag_text("Esto entra en el examen parcial.")
    assert cues.strong_assignment("Para el viernes tenéis que entregar la práctica dos.")
    assert not cues.strong_assignment("La semana que viene seguimos con el tema.")


def test_fold_outline_limits_chapters():
    chapters = [{"title": "章%d" % i, "summary": "s", "start_seq": i * 10 + 1, "end_seq": i * 10 + 9} for i in range(40)]
    folded = analysis._fold_outline(chapters, 12)
    assert len(folded) == 12
    assert folded[0]["start_seq"] == 1 and folded[-1]["end_seq"] == 399



class AnalysisTests(unittest.TestCase):
    """把上面的 test_ 函数挂成 unittest 用例（要 monkeypatch 的就给一个，测完还原）"""


def _attach(fn):
    def case(self):
        if inspect.signature(fn).parameters:
            mp = _MonkeyPatch()
            try:
                fn(mp)
            finally:
                mp.undo()
        else:
            fn()
    case.__doc__ = fn.__doc__
    return case


for _name, _fn in list(globals().items()):
    if _name.startswith("test_") and inspect.isfunction(_fn):
        setattr(AnalysisTests, _name, _attach(_fn))

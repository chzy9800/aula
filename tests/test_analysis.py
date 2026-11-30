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

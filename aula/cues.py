"""课堂信号规则：在交给大模型之前，先用确定的规则把"老师在提示什么"标出来。

为什么要先跑规则，而不是全交给模型：
  - 模型读一整节课，最容易漏的恰恰是老师随口一句"这个考试要考"——它淹没在几百句里。
    规则逐句扫，一句都不会漏；扫到的句子带着标签进提示词，模型就不会看不见。
  - 课后分析里的"考点"必须有**证据**。规则给出的标签就是证据：老师明说会考、反复强调、
    学生自己标了。没有任何证据、只是模型觉得重要的，界面上标「AI 推测」，不冒充老师说的。
  - 规则是确定的、可测的、可以一条条加。哪条提示语漏了，加进下面的表就行。

规则一览（每条都对应下面的一张表或一个函数）：
  exam        考试提示：examen / va a caer / exam / 考试 …            → 考点的最强证据
  emphasis    老师强调：importante / ojo / recordad / key / 注意 …     → 重点、考点的证据
  definition  下定义：se define como / es decir / is defined as / 是指 → 记忆点、术语
  enumerate   列举结构：hay tres tipos / en primer lugar / first …    → 记忆点（成组记）
  contrast    易混易错：no confundáis / la diferencia entre / 区分 …  → 难点
  example     举例：por ejemplo / for example / 比如 …                → 难点讲解的素材
  assignment  作业通知：deberes / entregar / homework / 作业 …        → 作业与通知
  number      数字、年份、百分比、公式                                 → 记忆点
  question    老师在课堂上提问（¿…? / 反问）                          → 自测题素材
  repeat      同一个实词在整节课里反复出现（跨 ≥3 句、隔开 ≥2 分钟）   → 核心概念（整节课一份清单，不逐句标）
"""

from __future__ import annotations

import re
from collections import defaultdict
from typing import Any, Dict, Iterable, List

# —— 提示语表 ——
# 全部小写；西语去重音后也匹配（examen/exámen、atención/atencion）。
# 中文直接子串匹配。宁可多标一点：标签只是"提醒模型看这句"，最后由模型和证据规则把关。

CUES: Dict[str, Dict[str, List[str]]] = {
    "exam": {
        # 注意：所有语言的规则对每句都跑（课里常夹外语），所以不收在别的语言里是常用词的写法：
        # 英语 final 会命中西语「al final」，西语 prueba/parcial/evaluación 平时也常说，法语 noté、意语 verifica 同理。
        "es": [r"\bexamen(es)?\b", r"\bva a caer\b", r"\bvan a caer\b", r"\bcae en el examen\b", r"\bentra(n)? en el examen\b",
               r"\bentra para el (examen|parcial|final)\b", r"\bpregunta de examen\b", r"\b(el|un|del|al|en el|para el) parcial\b",
               r"\bexamen parcial\b", r"\bevaluaci[oó]n (continua|final)\b", r"\bes evaluable\b",
               r"\bcuenta para la nota\b", r"\bnota final\b", r"\bprueba (escrita|final|parcial|de evaluaci[oó]n)\b",
               r"\bos lo voy a preguntar\b", r"\bos voy a preguntar\b", r"\btipo test\b",
               r"\bte lo pueden preguntar\b", r"\bsuele caer\b", r"\bcay[oó] el a[nñ]o pasado\b"],
        "en": [r"\bexams?\b", r"\bmidterms?\b", r"\bfinal exams?\b", r"\bthe finals\b", r"\bquiz(zes)?\b", r"\bon the test\b",
               r"\bwill be tested\b", r"\bwill be on the (exam|test|quiz)\b", r"\bi will ask (you )?(this|that)\b",
               r"\byou will be asked\b"],
        "it": [r"\besam[ei]\b", r"\bcompito in classe\b", r"\bva all'esame\b"],
        "fr": [r"\bexamens?\b", r"\bpartiels?\b", r"\bcontr[oô]le continu\b", r"\btomber? (à|a) l'examen\b"],
        "de": [r"\bprüfung(en)?\b", r"\bklausur(en)?\b", r"\bkommt (in der prüfung )?dran\b", r"\bprüfungsrelevant\b"],
        "pt": [r"\bprova(s)? (final|escrita)\b", r"\bexame(s)?\b", r"\bvai cair na prova\b"],
        # 「会考虑」「短期中」不算：用正则排除（中文条目也按正则处理）
        "zh": ["考试", "考点", "会考(?![虑察验])", "要考(?![虑察验])", "必考", "期末", "(?<![短长])期中", "测验", "考到", "出题"],
    },
    "emphasis": {
        "es": [r"\bimportant(e|es|ísimo|isimo)\b", r"\bfundamental(es)?\b", r"\bclave\b", r"\besencial(es)?\b",
               r"\bojo\b", r"\batenci[oó]n\b", r"\brecordad\b", r"\brecuerda(d|n)?\b", r"\bno (os )?olvid(éis|eis|es)\b",
               r"\bquedaos con\b", r"\blo m[aá]s importante\b", r"\binsisto\b", r"\bfijaos\b", r"\bf[ií]jate\b",
               r"\bapunta(d)?\b", r"\banotad\b", r"\bsubrayad\b", r"\bimprescindible\b", r"\bla idea principal\b",
               r"\bresumiendo\b", r"\ben resumen\b", r"\bes crucial\b", r"\bla clave\b", r"\bos lo repito\b", r"\blo repito\b"],
        "en": [r"\bimportant\b", r"\bkey\b", r"\bcrucial\b", r"\bessential\b", r"\bremember\b", r"\bnote that\b",
               r"\bpay attention\b", r"\bdon't forget\b", r"\bthe main idea\b", r"\bto sum up\b", r"\bin summary\b",
               r"\bi repeat\b", r"\bwrite (this|that) down\b", r"\bmake sure\b"],
        "it": [r"\bimportante\b", r"\bfondamentale\b", r"\bricordate\b", r"\battenzione\b", r"\bchiave\b", r"\bin sintesi\b"],
        "fr": [r"\bimportant(e)?\b", r"\bessentiel(le)?\b", r"\bretenez\b", r"\brappelez-vous\b", r"\battention\b", r"\bcl[ée]\b",
               r"\bn'oubliez pas\b", r"\ben r[ée]sum[ée]\b"],
        "de": [r"\bwichtig\b", r"\bentscheidend\b", r"\bmerken sie sich\b", r"\bachtung\b", r"\bzusammenfassend\b", r"\bvergessen sie nicht\b"],
        "pt": [r"\bimportante\b", r"\bfundamental\b", r"\blembrem\b", r"\baten[cç][aã]o\b", r"\bchave\b", r"\bem resumo\b"],
        "zh": ["重要", "重点", "关键", "核心", "记住", "注意", "务必", "一定要", "千万", "强调", "划重点", "总结一下", "归纳"],
    },
    "definition": {
        "es": [r"\bse define\b", r"\bdefinici[oó]n\b", r"\bes decir\b", r"\bo sea\b", r"\bsignifica\b", r"\bse llama\b",
               r"\bse denomina\b", r"\bllamamos\b", r"\bdenominamos\b", r"\bconsiste en\b", r"\bse entiende por\b",
               r"\bse refiere a\b", r"\bentendemos por\b", r"\bes aquel(la)?\b"],
        "en": [r"\bis defined as\b", r"\bdefinition\b", r"\bmeans\b", r"\bwe call\b", r"\bis called\b", r"\brefers to\b",
               r"\bin other words\b", r"\bthat is\b", r"\bconsists of\b"],
        "it": [r"\bsi definisce\b", r"\bdefinizione\b", r"\bcio[eè]\b", r"\bsignifica\b", r"\bsi chiama\b", r"\bchiamiamo\b"],
        "fr": [r"\bse d[ée]finit\b", r"\bd[ée]finition\b", r"\bc'est-[àa]-dire\b", r"\bsignifie\b", r"\bon appelle\b"],
        "de": [r"\bdefiniert\b", r"\bdefinition\b", r"\bdas heißt\b", r"\bbedeutet\b", r"\bnennt man\b", r"\bversteht man\b"],
        "pt": [r"\bdefine-se\b", r"\bdefini[cç][aã]o\b", r"\bou seja\b", r"\bsignifica\b", r"\bchama-se\b", r"\bchamamos\b"],
        "zh": ["定义", "是指", "叫做", "称为", "所谓", "也就是说", "就是说", "意思是", "指的是"],
    },
    "enumerate": {
        "es": [r"\bhay (dos|tres|cuatro|cinco|seis|siete|varios|varias|\d+) (tipos|clases|fases|etapas|pasos|elementos|"
               r"caracter[ií]sticas|formas|partes|niveles|factores|principios|requisitos|modelos)\b",
               r"\ben primer lugar\b", r"\ben segundo lugar\b", r"\ben tercer lugar\b", r"\bpor un lado\b",
               r"\bpor otro lado\b", r"\bpor [uú]ltimo\b", r"\bprimero\b", r"\bsegundo\b", r"\btercero\b",
               r"\bse clasifica(n)?\b", r"\bse divide(n)?\b"],
        "en": [r"\bthere are (two|three|four|five|several|\d+)\b", r"\bfirst(ly)?\b", r"\bsecond(ly)?\b", r"\bthird(ly)?\b",
               r"\bfinally\b", r"\bon the one hand\b", r"\bon the other hand\b", r"\bis divided into\b", r"\bclassified\b"],
        "it": [r"\bci sono (due|tre|quattro|cinque|\d+)\b", r"\bin primo luogo\b", r"\binnanzitutto\b", r"\binfine\b"],
        "fr": [r"\bil y a (deux|trois|quatre|cinq|\d+)\b", r"\bpremi[eè]rement\b", r"\bd'abord\b", r"\benfin\b"],
        "de": [r"\bes gibt (zwei|drei|vier|fünf|\d+)\b", r"\berstens\b", r"\bzweitens\b", r"\bschließlich\b"],
        "pt": [r"\bh[aá] (dois|duas|tr[eê]s|quatro|\d+)\b", r"\bem primeiro lugar\b", r"\bpor [uú]ltimo\b"],
        "zh": ["分为", "分成", "有三种", "有两种", "有四种", "几种", "第一", "第二", "第三", "首先", "其次", "最后", "一方面", "另一方面"],
    },
    "contrast": {
        "es": [r"\bno confund(áis|ais|as|ir)\b", r"\bla diferencia entre\b", r"\bdiferencia(s)?\b", r"\ba diferencia de\b",
               r"\bcuidado\b", r"\berror (com[uú]n|t[ií]pico|frecuente)\b", r"\bes dif[ií]cil\b", r"\bcuesta\b",
               r"\bparece (que|lo mismo)\b", r"\bno es lo mismo\b", r"\bal contrario\b", r"\bsin embargo\b", r"\btrampa\b"],
        "en": [r"\bdon't confuse\b", r"\bthe difference between\b", r"\bunlike\b", r"\bbe careful\b", r"\bcommon mistake\b",
               r"\btricky\b", r"\bnot the same\b", r"\bin contrast\b", r"\bhowever\b"],
        "it": [r"\bnon confondete\b", r"\bla differenza tra\b", r"\battenti\b", r"\berrore comune\b"],
        "fr": [r"\bne confondez pas\b", r"\bla diff[ée]rence entre\b", r"\battention\b", r"\berreur fr[ée]quente\b"],
        "de": [r"\bnicht verwechseln\b", r"\bder unterschied\b", r"\bvorsicht\b", r"\bhäufiger fehler\b"],
        "pt": [r"\bn[aã]o confundam\b", r"\ba diferen[cç]a entre\b", r"\bcuidado\b", r"\berro comum\b"],
        "zh": ["区分", "区别", "不要混", "别混", "易错", "易混", "容易错", "陷阱", "难点", "不一样", "不同于", "相反"],
    },
    "example": {
        "es": [r"\bpor ejemplo\b", r"\bun ejemplo\b", r"\bpongamos\b", r"\bimaginad\b", r"\bimagina(os)?\b", r"\bcomo cuando\b", r"\bpensad en\b"],
        "en": [r"\bfor example\b", r"\bfor instance\b", r"\bsuch as\b", r"\bimagine\b", r"\blet's say\b", r"\bsuppose\b"],
        "it": [r"\bper esempio\b", r"\bad esempio\b", r"\bimmaginate\b"],
        "fr": [r"\bpar exemple\b", r"\bimaginez\b"],
        "de": [r"\bzum beispiel\b", r"\bstellen sie sich vor\b"],
        "pt": [r"\bpor exemplo\b", r"\bimaginem\b"],
        "zh": ["比如", "例如", "举个例子", "举例", "打个比方", "假设", "想象"],
    },
    "assignment": {
        "es": [r"\bdeberes\b", r"\btarea(s)? (para|de (hoy|esta semana))\b", r"\bentregar\b", r"\bla entrega\b",
               r"\bpara el (pr[oó]ximo d[ií]a|lunes|martes|mi[eé]rcoles|jueves|viernes)\b",
               r"\bplazo de entrega\b", r"\bel plazo (es|termina|acaba)\b", r"\bfecha l[ií]mite\b", r"\bleed\b", r"\blectura obligatoria\b", r"\bcampus virtual\b", r"\bmoodle\b",
               r"\btrabajo (final|en grupo)\b", r"\b(entregar|subir|hacer) la pr[aá]ctica\b",
               r"\bla pr[aá]ctica (\d|uno|dos|tres|cuatro|cinco)\b", r"\bel pr[oó]ximo d[ií]a\b"],
        "en": [r"\bhomework\b", r"\bassignment\b", r"\bdue (on|by|date|next|tomorrow|monday|tuesday|wednesday|thursday|friday)\b",
               r"\bdeadline\b", r"\bsubmit\b", r"\bread chapter\b", r"\bnext class\b"],
        "it": [r"\bcompiti\b", r"\bconsegna(re)?\b", r"\bscadenza\b", r"\bla prossima settimana\b"],
        "fr": [r"\bdevoirs?\b", r"\brendre\b", r"\b[ée]ch[ée]ance\b", r"\bla semaine prochaine\b"],
        "de": [r"\bhausaufgabe(n)?\b", r"\babgeben\b", r"\bfrist\b", r"\bnächste woche\b"],
        "pt": [r"\btarefa\b", r"\bentregar\b", r"\bprazo\b", r"\bpr[oó]xima semana\b"],
        "zh": ["作业", "截止", "提交", "交上来", "下节课", "预习", "阅读材料"],
    },
}

NUMBER = re.compile(r"(\d{4}|\d+[.,]?\d*\s?%|\d+\s?(años|years|siglo|km|kg|€|\$)|[=≈≤≥<>]|\bsiglo\s+[xvi]+\b)", re.I)
QUESTION = re.compile(r"[¿?？]")

# 反复出现的实词：只对用空格分词的语言做；词长 ≥7 且不在常用词表里
_STOP = set("""
porque entonces también siempre cuando tenemos tenéis tienen estamos estáis están hacemos hacer haciendo
ejemplo importante importantes realmente simplemente primero segundo después ahora todavía nosotros vosotros
cualquier entonces podemos podéis pueden quieren queremos digamos decimos diciendo sabemos vamos vale bueno
alguien algunos algunas mientras durante entre contra hacia sobre desde hasta através además ninguno ninguna
because something everything anything another between without through before should would could really people
actually basically example important therefore however probably already
acuerdo siguiente momento perfecto nuestro nuestra nuestros vuestro vuestra ustedes entonces bastante
solamente ejemplos primera segunda tercera
""".split())
_WORD = re.compile(r"[a-záéíóúüñàèìòùâêîôûçäöß]{7,}", re.I)

_COMPILED: Dict[str, List[re.Pattern]] = {}


def _deaccent(text: str) -> str:
    table = str.maketrans("áéíóúàèìòùâêîôûäöü", "aeiouaeiouaeiouaou")
    return text.translate(table)


def _patterns(kind: str) -> List[re.Pattern]:
    if kind not in _COMPILED:
        compiled: List[re.Pattern] = []
        for lang, items in CUES[kind].items():
            for item in items:
                if lang == "zh":
                    compiled.append(re.compile(item))
                else:
                    compiled.append(re.compile(item, re.I))
        _COMPILED[kind] = compiled
    return _COMPILED[kind]


# 明确的作业/提交/截止：规则补录作业时只认这些（普通提到"下节课""练习"的句子不补）
STRONG_ASSIGNMENT = re.compile(
    r"\b(deberes|entregar|plazo de entrega|fecha l[ií]mite|leed|homework|deadline|submit|read chapter|lectura obligatoria)\b"
    r"|para el (pr[oó]ximo d[ií]a|lunes|martes|mi[eé]rcoles|jueves|viernes)|作业|截止|提交|交上来|预习", re.I)


def strong_assignment(text: str) -> bool:
    return bool(text) and bool(STRONG_ASSIGNMENT.search(text) or STRONG_ASSIGNMENT.search(_deaccent(text.lower())))


def tag_text(text: str) -> List[str]:
    """一句话命中了哪些信号。原文和译文都可以喂进来（译文能补上识别错的提示语）。"""
    if not text:
        return []
    low = text.lower()
    plain = _deaccent(low)
    tags: List[str] = []
    for kind in CUES:
        for pattern in _patterns(kind):
            if pattern.search(low) or pattern.search(plain):
                tags.append(kind)
                break
    if NUMBER.search(text):
        tags.append("number")
    if QUESTION.search(text):
        tags.append("question")
    return tags


TAG_LABELS = {
    "exam": "考试提示",
    "emphasis": "老师强调",
    "definition": "定义",
    "enumerate": "列举",
    "contrast": "易混",
    "example": "举例",
    "assignment": "作业通知",
    "number": "数字",
    "question": "提问",
    "repeat": "反复出现",
}

MARK_LABELS = {
    "important": "我标重点",
    "confused": "我没听懂",
    "exam": "我标考点",
}


def repeated_terms(utterances: Iterable[Dict[str, Any]], min_hits: int = 3, min_span_ms: int = 120_000,
                   limit: int = 15) -> List[Dict[str, Any]]:
    """整节课反复出现的实词：跨 ≥min_hits 句、首尾相隔 ≥2 分钟。

    老师反复回到的词，就是这节课的核心概念——这是比"模型觉得重要"更可靠的信号。
    时间跨度的要求是为了排除"一段话里连说三遍"的口头禅。
    没有时间戳（start_ms 全是 0）的老课堂只看句数跨度：隔开 ≥15 句。
    """
    hits: Dict[str, List[int]] = defaultdict(list)
    times: Dict[str, List[int]] = defaultdict(list)
    shown: Dict[str, str] = {}
    has_time = False
    for item in utterances:
        seq = int(item.get("seq") or 0)
        start = int(item.get("start_ms") or 0)
        has_time = has_time or start > 0
        seen_here = set()
        for match in _WORD.finditer(str(item.get("source") or "")):
            word = match.group(0)
            key = _deaccent(word.lower())
            if key in _STOP or key in seen_here:
                continue
            seen_here.add(key)
            hits[key].append(seq)
            times[key].append(start)
            shown.setdefault(key, word.lower())
    out = []
    for key, seqs in hits.items():
        if len(seqs) < min_hits:
            continue
        span_ok = (max(times[key]) - min(times[key]) >= min_span_ms) if has_time else (max(seqs) - min(seqs) >= 15)
        if not span_ok:
            continue
        out.append({"term": shown[key], "count": len(seqs), "seqs": seqs[:12]})
    out.sort(key=lambda item: -item["count"])
    return out[:limit]


def annotate(utterances: List[Dict[str, Any]], marks: List[Dict[str, Any]]) -> Dict[int, Dict[str, Any]]:
    """每句一份信号：规则标签 + 学生标记 + 学生在这句附近写的笔记。"""
    by_seq: Dict[int, Dict[str, Any]] = {}
    for item in utterances:
        seq = int(item.get("seq") or 0)
        tags = tag_text(str(item.get("source") or ""))
        for tag in tag_text(str(item.get("target") or "")):
            if tag not in tags and tag != "question":
                tags.append(tag)
        by_seq[seq] = {"tags": tags, "marks": [], "notes": []}
    # 「反复出现」不逐句打标签：主题词几乎句句都有，标上去等于没标，还会让每个考点都像"老师强调"。
    # 它作为整节课的核心词清单单独给模型和界面（repeated_terms）。
    ordered = sorted(by_seq)
    for mark in marks:
        seq = mark.get("seq")
        if seq is None or int(seq) not in by_seq:
            seq = _nearest_seq(utterances, int(mark.get("at_ms") or 0)) if ordered else None
        if seq is None:
            continue
        slot = by_seq[int(seq)]
        if mark.get("kind") == "note":
            if mark.get("text"):
                slot["notes"].append(str(mark["text"]))
        elif mark.get("kind") not in slot["marks"]:
            slot["marks"].append(str(mark.get("kind")))
    return by_seq


def _nearest_seq(utterances: List[Dict[str, Any]], at_ms: int) -> int:
    """笔记没钉在某一句上时：找开始时间不晚于它的最后一句。"""
    best = int(utterances[0].get("seq") or 0)
    for item in utterances:
        if int(item.get("start_ms") or 0) <= at_ms:
            best = int(item.get("seq") or 0)
        else:
            break
    return best


def evidence_for(refs: Iterable[int], signals: Dict[int, Dict[str, Any]]) -> str:
    """一个考点有什么证据：老师明说 > 学生标考点 > 老师强调/反复讲 > 学生标重点 > 无（AI 推测）。"""
    tags = set()
    marks = set()
    for seq in refs:
        slot = signals.get(int(seq))
        if slot:
            tags.update(slot["tags"])
            marks.update(slot["marks"])
    if "exam" in tags:
        return "teacher_exam"
    if "exam" in marks:
        return "student_exam"
    if "emphasis" in tags:
        return "teacher_emphasis"
    if "important" in marks:
        return "student_important"
    return "ai_guess"


EVIDENCE_LABELS = {
    "teacher_exam": "老师说会考",
    "student_exam": "你标的考点",
    "teacher_emphasis": "老师强调",
    "student_important": "你标的重点",
    "ai_guess": "AI 推测",
}

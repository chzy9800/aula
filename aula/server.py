"""HTTP 与 WebSocket 服务。

实时链路的协议（刻意做得很薄，方便你自己写客户端）：

    客户端 → 服务端
      文本帧  {"type": "ping"}                       保活
      文本帧  {"type": "flush"}                      强制把队列里剩下的处理完
      二进制帧 前 8 字节 = start_ms、end_ms（各 uint32 小端）+ 之后是 PCM16

    服务端 → 客户端
      {"type": "ready", ...}                         连接就绪，带上生效的模型
      {"type": "transcript", ...}                    一句话的转写 + 译文
      {"type": "partial", ...}                       流式草稿（边说边出字，不入库）
      {"type": "summary", ...}                       自动总结推送
      {"type": "status", ...}                        队列状态
      {"type": "error", "message": "..."}             出错但不掉线

为什么用二进制帧而不是 base64：一段 5 秒 16kHz PCM 是 160KB，base64 后
膨胀 33%，而且浏览器还要多做一次编解码。二进制直接扔过去。
"""

from __future__ import annotations

import asyncio
import logging
import os
import shutil
import struct
import subprocess
import difflib
import json
import tempfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Set

from fastapi import BackgroundTasks, Body, FastAPI, HTTPException, Query, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, PlainTextResponse
from fastapi.staticfiles import StaticFiles

from . import __version__, analysis, config, digest, doc_render, mt as mtmod, providers, reader, store
from .diarize import SpeakerCache
from .asr import ASRError, TimedASR, build_asr
from .llm import LLMClient, LLMError, client_for
from .summarize import summarize
from .transcript import BilingualTurn
from .translate import ABSTAIN, Translator

STATIC_DIR = Path(__file__).parent / "static"
HELPER_SOURCE = Path(__file__).parent / "helpers" / "main.swift"

logger = logging.getLogger("aula.server")

# —— 会话广播：同一节课的连接共享转写结果 ——
#
# 为什么要广播：本机助手（ScreenCaptureKit）也是一个 WS 客户端，它只负责
# 送音频；转写结果必须同时到达浏览器，用户才能看见。广播之后顺带解锁了
# 「多屏同看」——两个标签页开着同一节课，看到的内容完全一致。
_HUBS: Dict[str, Set[WebSocket]] = {}
# 每节课的输出模式：bilingual（默认）/ source_only（只要原文，省掉整条翻译调用）
_OUTPUT_MODES: Dict[str, str] = {}
# 翻译优先级：quality（默认，只等 LLM）/ speed（MT 先出，LLM 再修）
_TRANSLATION_PRIORITY: Dict[str, str] = {}
# 每节课的译文语气：casual（课堂口语，默认）/ formal（讲义）/ neutral
_TONE: Dict[str, str] = {}
# 说话人聚类：按 session 隔离，避免不同课堂互相污染
_SPEAKERS = SpeakerCache(max_speakers=3)
# 哪些模型正在后台下载，避免重复触发
_downloading: Dict[str, bool] = {}
# 本机助手子进程，按 session 记账
_CAPTURES: Dict[str, subprocess.Popen] = {}


class Engines:
    """把模型实例集中管理，配置变更时整体重建。"""

    def __init__(self, settings: config.Settings) -> None:
        self._lock = asyncio.Lock()
        # 本地 whisper 模型不支持并发推理：草稿转写与定稿转写共享这把锁，
        # 谁先拿到谁先跑，另一个等——乱并发会崩解释器级的状态。
        self.asr_lock = asyncio.Lock()
        self.settings = settings
        self.rebuild(settings)

    def rebuild(self, settings: config.Settings) -> None:
        self.settings = settings
        self.client = client_for(settings, model=settings.llm_model)
        # 专用翻译接口（Google/Azure/DeepL）与 LLM 翻译二选一；构造失败不炸整机，
        # 退回 LLM 并让 /api/health 暴露原因。
        self.mt_error = ""
        mt_client = None
        engine = settings.pick_mt()
        if engine != "llm":
            try:
                mt_client = mtmod.build(
                    engine,
                    settings.mt_api_key or mtmod.key_from_env(engine),
                    settings.mt_region,
                )
            except mtmod.MTError as exc:
                self.mt_error = str(exc)
        self.translator = Translator(
            client=self.client,
            source_lang=settings.source_lang,
            target_lang=settings.target_lang,
            model=settings.resolved_translate_model(),
            mt=mt_client,
        )
        # 快速粗译引擎（google_free，实测 0.2 秒/句）：原文一出立刻给个能懂的
        # 中文，LLM 精译随后覆盖。构造失败不炸——只是没有快速档。
        self.fast_mt = None
        if settings.fast_translation and self.translator.enabled and mt_client is None:
            try:
                self.fast_mt = mtmod.build("google_free", mtmod.key_from_env("google_free"), "")
            except mtmod.MTError as exc:
                logger.info("快速粗译不可用，按原样等精译：%s", exc)
        self.asr = TimedASR(build_asr(settings))

    async def update(self, settings: config.Settings) -> None:
        async with self._lock:
            self.rebuild(settings)


def create_app(settings: Optional[config.Settings] = None) -> FastAPI:
    settings = settings or config.load()
    Path(settings.data_dir).expanduser().mkdir(parents=True, exist_ok=True)
    store.init_db(settings.db_path())

    app = FastAPI(title="aula", version=__version__)
    engines = Engines(settings)
    app.state.engines = engines

    @app.get("/")
    async def index() -> FileResponse:
        return FileResponse(STATIC_DIR / "index.html")

    app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")
    app.include_router(reader.create_router(settings))

    # —— 基础信息 ——

    @app.get("/api/health")
    async def health() -> Dict[str, Any]:
        current = engines.settings
        return {
            "status": "ok",
            "version": __version__,
            "asr": engines.asr.describe(),
            "translate": {
                "enabled": engines.translator.enabled,
                "source_lang": current.source_lang,
                "target_lang": current.target_lang,
                "engine": current.pick_mt(),
                "model": current.resolved_translate_model(),
                "mt": engines.translator.mt.describe() if engines.translator.mt else None,
                "mt_error": engines.mt_error,
            },
            "llm": {"base_url": current.llm_base_url, "model": current.llm_model},
            "reader": {
                "engine": current.pick_mt(),
                "llm_model": current.llm_model,
                "vision": current.vision,
            },
            "digest": {"model": current.resolved_summary_model()},
            "db": str(current.db_path()),
        }

    @app.get("/api/providers")
    async def list_providers() -> Dict[str, Any]:
        """可选的翻译服务商与模型。

        AirTranslate 那边是一个「Gemini 3.5 Live Translate」下拉；我们这边 provider
        和模型是两个维度，所以一次都给出来，前端做两级选择。
        """
        current = engines.settings
        items = []
        for preset in providers.PROVIDERS:
            if preset.kind not in ("chat", "both"):
                continue          # 只列能翻译的
            models = list(preset.alt_models) or [preset.model]
            items.append({
                "id": preset.id,
                "label": preset.label,
                "model": preset.model,
                "models": models,
                "key_required": preset.key_required,
                "free_note": preset.free_note,
                "current": preset.id == current.provider,
            })
        return {
            "providers": items,
            "current_provider": current.provider,
            "current_model": current.resolved_translate_model(),
            "translate_engine": current.translate_engine,
        }

    @app.get("/api/config")
    async def get_config() -> Dict[str, Any]:
        return engines.settings.public()

    @app.put("/api/config")
    async def put_config(payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        merged = engines.settings.to_dict()
        for key, value in payload.items():
            if key in merged and value is not None:
                merged[key] = value
        new_settings = config.Settings(**merged)
        # 切换预设时，用预设里的 base_url / 模型 / 密钥环境变量补齐，
        # 但用户在同一个请求里显式写的字段优先级更高。
        new_settings = providers.apply(new_settings, set(payload.keys()))
        config.save(new_settings)
        await engines.update(new_settings)
        return new_settings.public()

    # —— 会话 ——

    @app.get("/api/sessions")
    async def sessions() -> List[Dict[str, Any]]:
        return store.list_sessions(engines.settings.db_path())

    @app.post("/api/sessions")
    async def create_session(payload: Dict[str, Any] = Body(default={})) -> Dict[str, Any]:
        current = engines.settings
        return store.create_session(
            current.db_path(),
            title=str(payload.get("title") or ""),
            course=str(payload.get("course") or ""),
            source_lang=str(payload.get("source_lang") or current.source_lang),
            target_lang=str(payload.get("target_lang") or current.target_lang),
        )

    @app.get("/api/sessions/{session_id}")
    async def session_detail(session_id: str) -> Dict[str, Any]:
        db_path = engines.settings.db_path()
        session = store.get_session(db_path, session_id)
        if session is None:
            raise HTTPException(status_code=404, detail="会话不存在")
        return {
            "session": session,
            "note": store.get_note(db_path, session_id),
            "summary": store.latest_summary(db_path, session_id),
            "analysis": store.latest_summary(db_path, session_id, kind="analysis"),
            "utterances": store.list_utterances(db_path, session_id),
            "marks": store.list_marks(db_path, session_id),
            "recordings": _existing_recordings(db_path, session_id),
            "timeline_end_ms": store.timeline_end_ms(db_path, session_id),
        }

    @app.patch("/api/sessions/{session_id}")
    async def patch_session(session_id: str, payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        updated = store.update_session(engines.settings.db_path(), session_id, **payload)
        if updated is None:
            raise HTTPException(status_code=404, detail="会话不存在")
        return updated

    @app.delete("/api/sessions/{session_id}")
    async def remove_session(session_id: str) -> Dict[str, Any]:
        db_path = engines.settings.db_path()
        recordings = store.list_recordings(db_path, session_id)
        if not store.delete_session(db_path, session_id):
            raise HTTPException(status_code=404, detail="会话不存在")
        # 录音跟着课堂一起删：只删 aula 自己的录音目录里的文件
        audio_root = _audio_root().resolve()
        for item in recordings:
            path = Path(str(item.get("path") or "")).expanduser()
            try:
                if path.resolve().is_relative_to(audio_root) and path.is_file():
                    path.unlink()
            except OSError:
                logger.warning("删除录音失败：%s", path)
        folder = audio_root / session_id
        if folder.is_dir() and not any(folder.iterdir()):
            folder.rmdir()
        return {"deleted": session_id}

    @app.put("/api/sessions/{session_id}/note")
    async def put_note(session_id: str, payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        db_path = engines.settings.db_path()
        if store.get_session(db_path, session_id) is None:
            raise HTTPException(status_code=404, detail="会话不存在")
        return store.save_note(db_path, session_id, str(payload.get("content") or ""))

    @app.post("/api/sessions/{session_id}/utterance")
    async def add_utterance(session_id: str, payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        """补录一句话。用于：麦克风不可用、课后补记、自动化测试。

        ``translate=true`` 时顺带翻译——Apple 语音识别引擎走这条路：识别在客户端
        完成（框架自带流式），文本送到这里翻译并入库，不需要再传一遍 PCM。
        """
        db_path = engines.settings.db_path()
        if store.get_session(db_path, session_id) is None:
            raise HTTPException(status_code=404, detail="会话不存在")

        source = str(payload.get("source") or "").strip()
        target = str(payload.get("target") or "").strip()
        if not target and source and bool(payload.get("translate", False)):
            if engines.translator.enabled:
                try:
                    target = await asyncio.to_thread(engines.translator.translate, source)
                except Exception as exc:  # noqa: BLE001
                    logger.warning("补录翻译失败（原文保留）：%s", exc)
                    target = ""
        # Apple 本地译文先上屏、再送来让大模型精修：精修失败就存本地译文，不留空
        if not target:
            target = str(payload.get("fallback_target") or "").strip()

        return store.add_utterance(
            db_path,
            session_id,
            source=source,
            target=target,
            start_ms=int(payload.get("start_ms") or 0),
            end_ms=int(payload.get("end_ms") or 0),
            seq=int(payload["seq"]) if payload.get("seq") else None,
        )

    # —— 课上标记与随堂笔记 ——

    def _require_session(session_id: str) -> Path:
        db_path = engines.settings.db_path()
        if store.get_session(db_path, session_id) is None:
            raise HTTPException(status_code=404, detail="会话不存在")
        return db_path

    @app.get("/api/sessions/{session_id}/marks")
    async def list_marks(session_id: str) -> List[Dict[str, Any]]:
        return store.list_marks(_require_session(session_id), session_id)

    @app.post("/api/sessions/{session_id}/marks")
    async def add_mark(session_id: str, payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        db_path = _require_session(session_id)
        kind = str(payload.get("kind") or "note")
        text = str(payload.get("text") or "")
        if kind == "note" and not text.strip():
            raise HTTPException(status_code=400, detail="笔记是空的")
        try:
            return store.add_mark(db_path, session_id, kind=kind,
                                  seq=int(payload["seq"]) if payload.get("seq") else None,
                                  text=text, at_ms=int(payload.get("at_ms") or 0))
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.patch("/api/sessions/{session_id}/marks/{mark_id}")
    async def patch_mark(session_id: str, mark_id: int, payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        db_path = _require_session(session_id)
        try:
            updated = store.update_mark(db_path, session_id, mark_id, text=payload.get("text"), kind=payload.get("kind"))
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        if updated is None:
            raise HTTPException(status_code=404, detail="标记不存在")
        return updated

    @app.delete("/api/sessions/{session_id}/marks/{mark_id}")
    async def remove_mark(session_id: str, mark_id: int) -> Dict[str, Any]:
        if not store.delete_mark(_require_session(session_id), session_id, mark_id):
            raise HTTPException(status_code=404, detail="标记不存在")
        return {"deleted": mark_id}

    # —— 课堂录音（点一句就从那里回放）——

    def _audio_root() -> Path:
        return Path(engines.settings.data_dir).expanduser() / "audio"

    def _existing_recordings(db_path: Path, session_id: str) -> List[Dict[str, Any]]:
        out = []
        for item in store.list_recordings(db_path, session_id):
            item["exists"] = Path(str(item.get("path") or "")).expanduser().is_file()
            out.append(item)
        return out

    @app.post("/api/sessions/{session_id}/recordings")
    async def add_recording(session_id: str, payload: Dict[str, Any] = Body(default={})) -> Dict[str, Any]:
        """开一段新录音：服务端定文件名和它在时间轴上的起点，客户端只管往里写。"""
        db_path = _require_session(session_id)
        folder = _audio_root() / session_id
        folder.mkdir(parents=True, exist_ok=True)
        # 客户端按自己的样本数切段时会给出精确起点；不给就接在这节课时间轴末尾
        offset = int(payload["offset_ms"]) if payload.get("offset_ms") is not None else store.timeline_end_ms(db_path, session_id)
        ext = str(payload.get("ext") or "m4a").strip(".") or "m4a"
        index = len(store.list_recordings(db_path, session_id)) + 1
        path = folder / ("%02d-%d.%s" % (index, offset // 1000, ext))
        return store.add_recording(db_path, session_id, str(path), offset)

    @app.patch("/api/sessions/{session_id}/recordings/{recording_id}")
    async def finish_recording(session_id: str, recording_id: int, payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        db_path = _require_session(session_id)
        if not store.set_recording_duration(db_path, session_id, recording_id, int(payload.get("duration_ms") or 0)):
            raise HTTPException(status_code=404, detail="录音不存在")
        return {"id": recording_id, "duration_ms": int(payload.get("duration_ms") or 0)}

    # —— 课堂分析（重点 / 考点 / 难点 / 记忆点）——

    analysis_jobs: Dict[str, Dict[str, Any]] = {}

    async def _run_analysis(session_id: str) -> None:
        db_path = engines.settings.db_path()
        job = analysis_jobs[session_id]
        model = engines.settings.resolved_summary_model()

        def progress(message: str) -> None:
            job["progress"] = message

        try:
            utterances = store.list_utterances(db_path, session_id)
            marks = store.list_marks(db_path, session_id)
            result = await asyncio.to_thread(analysis.analyze, utterances, marks, engines.client, model, progress)
            record = store.add_summary(db_path, session_id, content=result, kind="analysis",
                                       model=model, covers_upto=len(utterances))
            job.update(status="done", progress="完成", record=record)
            logger.info("课堂分析完成 %s：%d 句", session_id, len(utterances))
        except Exception as exc:  # noqa: BLE001 —— 任何失败都要回到界面上
            logger.warning("课堂分析失败 %s：%s", session_id, exc)
            job.update(status="failed", error=str(exc).splitlines()[0][:300])

    @app.post("/api/sessions/{session_id}/analysis")
    async def start_analysis(session_id: str) -> Dict[str, Any]:
        """后台跑，立刻返回；界面每秒轮询 GET 看进度。长课要一两分钟，不能让请求干等着。"""
        db_path = _require_session(session_id)
        if not store.count_utterances(db_path, session_id):
            raise HTTPException(status_code=400, detail="这节课还没有转写，没法分析")
        job = analysis_jobs.get(session_id)
        if job and job.get("status") == "running":
            return {"status": "running", "progress": job.get("progress", "")}
        analysis_jobs[session_id] = {"status": "running", "progress": "准备中…"}
        asyncio.get_running_loop().create_task(_run_analysis(session_id))
        return {"status": "running", "progress": "准备中…"}

    @app.get("/api/sessions/{session_id}/analysis")
    async def get_analysis(session_id: str) -> Dict[str, Any]:
        db_path = _require_session(session_id)
        job = analysis_jobs.get(session_id)
        if job and job.get("status") == "running":
            return {"status": "running", "progress": job.get("progress", "")}
        if job and job.get("status") == "failed":
            failed = {"status": "failed", "error": job.get("error", "")}
            analysis_jobs.pop(session_id, None)       # 报一次就清掉，下次进来看的是上一份成功的
            latest = store.latest_summary(db_path, session_id, kind="analysis")
            if latest:
                failed["record"] = latest
            return failed
        latest = store.latest_summary(db_path, session_id, kind="analysis")
        if latest is None:
            return {"status": "none"}
        # 分析之后又多了句子，或者又标了/记了东西 → 提示可以重新分析
        newer_marks = any(str(m.get("created_at") or "") > str(latest.get("created_at") or "")
                          for m in store.list_marks(db_path, session_id))
        return {"status": "done", "record": latest,
                "stale": newer_marks
                or store.count_utterances(db_path, session_id) > int(latest.get("covers_upto") or 0)}

    # —— 总结 ——

    @app.post("/api/sessions/{session_id}/summary")
    async def make_summary(session_id: str, payload: Dict[str, Any] = Body(default={})) -> Dict[str, Any]:
        db_path = engines.settings.db_path()
        session = store.get_session(db_path, session_id)
        if session is None:
            raise HTTPException(status_code=404, detail="会话不存在")

        utterances = store.list_utterances(db_path, session_id)
        if not utterances and not store.get_note(db_path, session_id).strip():
            raise HTTPException(status_code=400, detail="这一节课还没有内容，无法总结")

        kind = str(payload.get("kind") or "full")
        model = engines.settings.resolved_summary_model()
        try:
            content = await asyncio.to_thread(
                summarize,
                engines.client,
                model,
                utterances,
                store.get_note(db_path, session_id),
            )
        except LLMError as exc:
            raise HTTPException(status_code=502, detail=str(exc)) from exc

        record = store.add_summary(
            db_path,
            session_id,
            content=content,
            kind=kind,
            model=model,
            covers_upto=len(utterances),
        )
        return record

    @app.get("/api/sessions/{session_id}/summary")
    async def get_summary(session_id: str) -> Dict[str, Any]:
        summary = store.latest_summary(engines.settings.db_path(), session_id)
        if summary is None:
            raise HTTPException(status_code=404, detail="还没有总结")
        return summary

    # —— 听课记录（转写 → 结构化笔记）——

    @app.post("/api/sessions/{session_id}/digest")
    async def make_digest(session_id: str, payload: Dict[str, Any] = Body(default={})) -> Dict[str, Any]:
        """把实时转写压成一份能归档的听课记录。

        与「一键总结」的区别：总结是课上的快照（要点/术语/待办），听课记录是
        课后的正式产出——分块抽取再全局合成，篇幅和结构都更完整，带 YAML
        frontmatter，可直接放进 Obsidian。
        """
        db_path = engines.settings.db_path()
        session = store.get_session(db_path, session_id)
        if session is None:
            raise HTTPException(status_code=404, detail="会话不存在")

        utterances = store.list_utterances(db_path, session_id)
        if not utterances:
            raise HTTPException(status_code=400, detail="这节课还没有转写，无法生成听课记录")

        turns = [
            BilingualTurn(
                source=str(item.get("source") or ""),
                target=str(item.get("target") or ""),
                start=(item.get("start_ms") or 0) / 1000,
            )
            for item in utterances
        ]
        budget = int(payload.get("chunk_budget") or 4000)
        try:
            notes = await asyncio.to_thread(digest.build_notes, turns, engines.client, budget)
        except LLMError as exc:
            raise HTTPException(status_code=502, detail=str(exc)) from exc

        markdown = doc_render.render_markdown(
            notes,
            course=str(session.get("course") or ""),
            source="课堂实时转写（aula）",
            language=str(session.get("source_lang") or engines.settings.source_lang),
            model=engines.settings.resolved_summary_model(),
        )
        handwritten = store.get_note(db_path, session_id).strip()
        if handwritten:
            markdown += "\n## 我的随手记\n\n%s\n" % handwritten

        return {
            "markdown": markdown,
            "notes": notes.to_dict(),
            "model": engines.settings.resolved_summary_model(),
        }

    # —— 本地模型管理 ——

    # 模型名 → (HuggingFace 仓库, 约多少 MB)。大小用于算下载进度。
    WHISPER_MODELS = {
        "small": ("Systran/faster-whisper-small", 950),
        "medium": ("Systran/faster-whisper-medium", 3000),
        "large-v3-turbo": ("Systran/faster-whisper-large-v3", 3100),
    }

    def _model_dir(repo: str) -> Path:
        return Path.home() / ".cache" / "huggingface" / "hub" / ("models--" + repo.replace("/", "--"))

    def _dir_size_mb(path: Path) -> float:
        if not path.exists():
            return 0.0
        total = 0
        for item in path.rglob("*"):
            if item.is_file():
                try:
                    total += item.stat().st_size
                except OSError:
                    pass
        return total / (1024 * 1024)

    @app.get("/api/models")
    async def list_models() -> Dict[str, Any]:
        """本地 whisper 模型状态。

        下载进度靠**目录实际大小 / 预期大小**算——huggingface_hub 的 tqdm 只在
        stderr 里，前端拿不到；而下载过程中目录会持续增长，用大小反推百分比足够准。
        """
        items = []
        for name, (repo, expected_mb) in WHISPER_MODELS.items():
            path = _model_dir(repo)
            actual_mb = await asyncio.to_thread(_dir_size_mb, path)
            # 有明显体积才算下完（下到一半的目录也在增长）
            done = actual_mb >= expected_mb * 0.85
            items.append({
                "name": name,
                "downloaded": done,
                "expected_mb": expected_mb,
                "actual_mb": round(actual_mb, 1),
                "progress": min(1.0, round(actual_mb / expected_mb, 3)) if expected_mb else 0.0,
                "active": name == engines.settings.resolved_asr_model(),
            })
        return {"models": items, "current": engines.settings.resolved_asr_model()}

    @app.post("/api/models/{name}/download")
    async def download_model(name: str, background: BackgroundTasks) -> Dict[str, Any]:
        """后台下载一个模型。首次构造 WhisperModel 就会触发下载。"""
        if name not in WHISPER_MODELS:
            raise HTTPException(status_code=400, detail=f"未知模型：{name}")
        if _downloading.get(name):
            return {"status": "already-running", "name": name}
        _downloading[name] = True

        def _run() -> None:
            try:
                from faster_whisper import WhisperModel
                WhisperModel(name, device="auto", compute_type="int8")
                logger.info("模型下载完成：%s", name)
            except Exception as exc:  # noqa: BLE001
                logger.warning("模型下载失败 %s：%s", name, exc)
            finally:
                _downloading[name] = False

        background.add_task(asyncio.to_thread, _run)
        return {"status": "started", "name": name}

    # —— 文件转写 ——

    def _download_audio(url: str, target: Path) -> Path:
        """下载公开音频。走 net.opener_for，本机地址自动绕代理。"""
        from .net import opener_for

        with opener_for(url).open(url, timeout=120) as response, open(target, "wb") as handle:
            shutil.copyfileobj(response, handle)
        return target

    @app.post("/api/transcribe-file")
    async def transcribe_file(payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        """把本地音频文件或公开 URL 转成一节课（整文件转写 + 逐段翻译）。

        **同步执行**：10 分钟音频在 whisper small 上约 3 分钟。客户端要把超时设长，
        并明确告诉用户"在处理中"，否则会以为卡死。
        """
        local_path = str(payload.get("path") or "").strip()
        url = str(payload.get("url") or "").strip()
        title = str(payload.get("title") or "").strip()
        want_translate = bool(payload.get("translate", True))

        if not local_path and not url:
            raise HTTPException(status_code=400, detail="需要 path（本机文件）或 url（公开音频地址）")

        db_path = engines.settings.db_path()
        temp_file: Optional[Path] = None
        source_path = local_path
        if not source_path:
            suffix = Path(url.split("?")[0]).suffix or ".bin"
            temp_file = Path(tempfile.mkdtemp(prefix="aula-dl-")) / ("input" + suffix)
            try:
                await asyncio.to_thread(_download_audio, url, temp_file)
            except Exception as exc:  # noqa: BLE001
                raise HTTPException(status_code=400, detail=f"下载失败：{exc}") from exc
            source_path = str(temp_file)

        try:
            if not Path(source_path).exists():
                raise HTTPException(status_code=404, detail=f"文件不存在：{source_path}")

            try:
                segments = await engines.asr.transcribe_file(
                    source_path, engines.settings.source_lang
                )
            except ASRError as exc:
                raise HTTPException(status_code=400, detail=str(exc)) from exc

            if not segments:
                raise HTTPException(status_code=400,
                                    detail="没识别出任何内容。确认文件里有人声，且格式常见（mp3/m4a/wav/mp4）")

            session = store.create_session(
                db_path,
                title=title or Path(source_path).stem,
                course="",
                source_lang=engines.settings.source_lang,
                target_lang=engines.settings.target_lang,
            )
            session_id = session["id"]

            translated_count = 0
            for segment in segments:
                translated = ""
                if want_translate and engines.translator.enabled:
                    try:
                        translated = await asyncio.to_thread(
                            engines.translator.translate, segment.text, 20,
                            str(payload.get("tone") or "casual")
                        )
                    except Exception as exc:  # noqa: BLE001
                        logger.warning("文件转写：这一句翻译失败（原文保留）：%s", exc)
                        translated = ""
                if translated:
                    translated_count += 1
                store.add_utterance(
                    db_path,
                    session_id,
                    source=segment.text,
                    target=translated,
                    start_ms=int(segment.start * 1000),
                    end_ms=int(segment.end * 1000),
                    confidence=None,
                    latency_ms=0,
                    speaker=getattr(segment, "speaker", ""),
                )

            return {
                "session_id": session_id,
                "title": session.get("title") or title,
                "segments": len(segments),
                "translated": translated_count,
            }
        finally:
            if temp_file is not None:
                shutil.rmtree(temp_file.parent, ignore_errors=True)

    # —— 导出 ——

    @app.get("/api/sessions/{session_id}/export")
    async def export(session_id: str, transcript: int = Query(1)) -> PlainTextResponse:
        db_path = engines.settings.db_path()
        try:
            markdown = store.export_markdown(db_path, session_id, include_transcript=bool(transcript))
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="会话不存在") from exc
        session = store.get_session(db_path, session_id) or {}
        filename = "aula-%s.md" % str(session.get("title") or session_id).replace(" ", "-")
        return PlainTextResponse(
            markdown,
            media_type="text/markdown; charset=utf-8",
            headers={"Content-Disposition": "attachment; filename*=UTF-8''%s" % _quote(filename)},
        )



    # —— 本机助手（ScreenCaptureKit 系统音频）——
    #
    # macOS 上浏览器抓不到系统级音频，需要原生 API。aula 自带一个单文件
    # Swift 助手（aula/helpers/main.swift）：服务端拉起它，它抓系统播放的
    # 声音、按浏览器同口径切句，再以同样的 WS 协议送回来——前端零改动。

    def _helper_binary() -> Path:
        """助手二进制，没有就当场编译（需要 Xcode Command Line Tools）。"""
        binary = Path(engines.settings.data_dir).expanduser() / "bin" / "aula-system-audio"
        if binary.is_file() and os.access(binary, os.X_OK):
            return binary
        if shutil.which("swiftc") is None:
            raise HTTPException(
                status_code=503,
                detail="本机助手需要 swiftc 编译。装一下 Xcode Command Line Tools（xcode-select --install）"
                       "再试；或者改用「标签页/系统声音」共享（浏览器内直接可用）。",
            )
        if not HELPER_SOURCE.is_file():
            raise HTTPException(status_code=500, detail="助手源码缺失（helpers/main.swift）")
        binary.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory() as tmp:
            tmp_main = Path(tmp) / "main.swift"
            shutil.copy(HELPER_SOURCE, tmp_main)  # 顶层 await 代码必须以 main.swift 名义编译
            result = subprocess.run(
                ["swiftc", "-O", "-swift-version", "5", "-o", str(binary), str(tmp_main)],
                capture_output=True, text=True, timeout=300,
            )
        if result.returncode != 0:
            raise HTTPException(status_code=500, detail="助手编译失败：" + result.stderr[-400:])
        logger.info("本机助手已编译：%s", binary)
        return binary

    @app.post("/api/capture/start")
    async def capture_start(payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        session_id = str(payload.get("session_id") or "")
        db_path = engines.settings.db_path()
        if store.get_session(db_path, session_id) is None:
            raise HTTPException(status_code=404, detail="会话不存在")
        existing = _CAPTURES.get(session_id)
        if existing is not None and existing.poll() is None:
            return {"started": True, "already_running": True, "pid": existing.pid}

        binary = _helper_binary()
        url = "ws://127.0.0.1:%d/ws/live?session_id=%s" % (engines.settings.port, session_id)
        log_dir = Path(engines.settings.data_dir).expanduser() / "logs"
        log_dir.mkdir(parents=True, exist_ok=True)
        log_path = log_dir / ("capture-%s.log" % session_id)
        handle = open(log_path, "ab")
        try:
            proc = subprocess.Popen(
                [str(binary), "--url", url, "--verbose"],
                stdout=handle, stderr=handle, start_new_session=True,
            )
        except OSError as exc:
            handle.close()
            raise HTTPException(status_code=500, detail="助手启动失败：" + str(exc)) from exc
        _CAPTURES[session_id] = proc
        logger.info("本机助手已启动（pid=%s，日志 %s）", proc.pid, log_path)
        return {"started": True, "pid": proc.pid, "log": str(log_path)}

    @app.post("/api/capture/stop")
    async def capture_stop(payload: Dict[str, Any] = Body(...)) -> Dict[str, Any]:
        session_id = str(payload.get("session_id") or "")
        proc = _CAPTURES.pop(session_id, None)
        if proc is None:
            return {"stopped": False}
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
        return {"stopped": True}

    @app.get("/api/capture/status")
    async def capture_status() -> Dict[str, Any]:
        items = []
        for sid, proc in list(_CAPTURES.items()):
            entry: Dict[str, Any] = {"session_id": sid, "pid": proc.pid, "running": proc.poll() is None}
            if not entry["running"]:
                entry["exit_code"] = proc.returncode
                log_path = Path(engines.settings.data_dir).expanduser() / "logs" / ("capture-%s.log" % sid)
                if log_path.is_file():
                    tail = log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-6:]
                    entry["log_tail"] = tail
                _CAPTURES.pop(sid, None)   # 已退出：清账，下次能重新启动
            items.append(entry)
        binary = Path(engines.settings.data_dir).expanduser() / "bin" / "aula-system-audio"
        return {
            "helper_ready": binary.is_file() and os.access(binary, os.X_OK),
            "swiftc": bool(shutil.which("swiftc")),
            "captures": items,
        }

    # —— 实时链路 ——

    @app.websocket("/ws/live")
    async def live(websocket: WebSocket, session_id: str = Query(...)) -> None:
        global _OUTPUT_MODES, _TRANSLATION_PRIORITY, _TONE   # 跨连接共享（赋值需要 global）
        await websocket.accept()
        db_path = engines.settings.db_path()
        session = store.get_session(db_path, session_id)
        if session is None:
            await websocket.send_json({"type": "error", "message": "会话不存在"})
            await websocket.close()
            return

        current = engines.settings
        # 先进广播组、再发 ready：客户端拿到 ready 就可能立刻发音频/开始消费，
        # 注册必须发生在那之前，否则开头的几句话会广播不到刚进来的连接。
        _HUBS.setdefault(session_id, set()).add(websocket)
        await websocket.send_json(
            {
                "type": "ready",
                "session": session,
                "asr": engines.asr.describe(),
                "translate": engines.translator.enabled,
                "source_lang": current.source_lang,
                "target_lang": current.target_lang,
                "sample_rate": current.sample_rate,
                "vad": {
                    "silence_ms": current.silence_ms,
                    "min_speech_ms": current.min_speech_ms,
                    "max_segment_ms": current.max_segment_ms,
                },
                "auto_summary_minutes": current.auto_summary_minutes,
                "last_seq": max([u["seq"] for u in store.list_utterances(db_path, session_id)] or [0]),
            }
        )

        queue: "asyncio.Queue[Optional[tuple]]" = asyncio.Queue(maxsize=64)
        stop = asyncio.Event()
        # 流式草稿：客户端每 ~0.9 秒推一次"说到现在的音频"，这里只留最新一份；
        # partial_worker 立即转写并广播。同一句话的草稿逐帧覆盖，永远只算最新。
        latest_partial: Dict[str, Any] = {"pcm": None, "start_ms": 0, "end_ms": 0, "seq_id": 0}
        partial_done = {"seq_id": 0}

        async def partial_worker() -> None:
            while not stop.is_set():
                await asyncio.sleep(0.12)
                if latest_partial["seq_id"] <= partial_done["seq_id"]:
                    continue
                partial_done["seq_id"] = latest_partial["seq_id"]
                pcm = latest_partial["pcm"]
                if pcm is None:
                    continue
                # 定稿优先：定稿在队列里等着，草稿让路（马上会被定稿覆盖）
                if not queue.empty():
                    continue
                try:
                    async with engines.asr_lock:
                        result, _ = await engines.asr.transcribe(
                            pcm, current.sample_rate, current.source_lang
                        )
                except ASRError:
                    continue
                text = (result.text or "").strip()
                if not text:
                    continue
                # 草稿只推原文。草稿阶段的粗译会立刻被定稿覆盖，字幕上就是
                # "闪一下再变"——这正是要消掉的抖动。译文统一走定稿后的流式增量。
                await _broadcast(
                    session_id,
                    {"type": "partial", "key": latest_partial["start_ms"],
                     "source": text, "target": ""},
                )

        async def stream_translate(seg_text: str, seq: int, tone: str = "casual") -> str:
            """把精译的增量逐个广播出去，返回拼好的全文。

            线程模型：``translate_stream`` 是阻塞的（urllib 逐行读 SSE），跑在
            ``to_thread`` 的工作线程里；增量用 ``call_soon_threadsafe`` 回到事件循环，
            再由 ``_broadcast`` 发给这节课的所有连接。
            """
            loop = asyncio.get_running_loop()
            queue: "asyncio.Queue[object]" = asyncio.Queue()
            done_marker = object()

            def emit(delta: str) -> None:
                loop.call_soon_threadsafe(queue.put_nowait, delta)

            def work() -> str:
                try:
                    return engines.translator.translate_stream(seg_text, emit, 40, tone)
                finally:
                    loop.call_soon_threadsafe(queue.put_nowait, done_marker)

            runner = asyncio.create_task(asyncio.to_thread(work))
            collected: list = []
            while True:
                item = await queue.get()
                if item is done_marker:
                    break
                collected.append(item)
                await _broadcast(
                    session_id,
                    {"type": "translation_delta", "seq": seq, "delta": item},
                )
            try:
                return await runner
            except Exception as exc:  # noqa: BLE001
                logger.warning("流式精译异常：%s", exc)
                return "".join(collected)

        async def worker() -> None:
            while not stop.is_set():
                item = await queue.get()
                if item is None:
                    queue.task_done()
                    break
                pcm, start_ms, end_ms = item
                try:
                    async with engines.asr_lock:
                        result, asr_ms = await engines.asr.transcribe(
                            pcm, current.sample_rate, current.source_lang
                        )
                except ASRError as exc:
                    await _broadcast(session_id, {"type": "error", "message": str(exc), "stage": "asr"})
                    queue.task_done()
                    continue

                text = (result.text or "").strip()
                if not text:
                    queue.task_done()
                    continue

                # 三种情况：
                #   quality（默认）——transcript 不带译文，等 LLM 流式逐字长出来
                #   speed——专用 MT 先出（实测 0.13s/句），LLM 精译到了再按差异决定是否替换
                #   source_only——完全不做翻译
                source_only = _OUTPUT_MODES.get(session_id) == "source_only"
                speed_mode = _TRANSLATION_PRIORITY.get(session_id) == "speed"
                tone = _TONE.get(session_id, "casual")
                uses_llm = engines.translator.enabled and not source_only
                fallback_text = ""
                want_fast = (not uses_llm or speed_mode) and not source_only
                if want_fast and engines.fast_mt is not None:
                    try:
                        fallback_text = await asyncio.to_thread(
                            engines.fast_mt.translate, text,
                            engines.settings.source_lang, engines.settings.target_lang,
                        )
                    except Exception:  # noqa: BLE001
                        fallback_text = ""
                # 说话人：用三个声学特征在线聚类，零额外依赖。
                # 准确率约 70–85%，用途是提示"这句可能是另一个人说的"，不是法医级识别。
                try:
                    speaker = _SPEAKERS.assign(session_id, pcm)
                except Exception as exc:  # noqa: BLE001 聚类失败不能影响转写
                    logger.debug("说话人聚类失败（忽略）：%s", exc)
                    speaker = ""

                record = store.add_utterance(
                    db_path,
                    session_id,
                    source=text,
                    target=fallback_text,
                    start_ms=start_ms,
                    end_ms=end_ms,
                    confidence=result.confidence,
                    latency_ms=asr_ms,
                    speaker=speaker,
                )
                await _broadcast(
                    session_id,
                    {
                        "type": "transcript",
                        "utterance": record,
                        "latency_ms": asr_ms,
                        "provider": result.provider,
                        "key": start_ms,
                    },
                )

                if uses_llm:
                    if speed_mode:
                        # 屏幕上已经有首译，再推增量会叠在它后面；等完整结果再决定替换
                        try:
                            translated = await asyncio.to_thread(
                                engines.translator.translate, text, 20, tone
                            )
                        except Exception as exc:  # noqa: BLE001
                            logger.warning("精译失败（首译已在屏）：%s", exc)
                            translated = ""
                    else:
                        translated = await stream_translate(text, record["seq"], tone)
                    if translated and ABSTAIN in translated:
                        # 模型弃权：把已推出去的增量作废，让界面显示"未译"
                        logger.info("翻译弃权（seq=%s）：%s", record["seq"], text[:40])
                        translated = ""
                        await _broadcast(session_id,
                                         {"type": "translation", "seq": record["seq"], "target": ""})
                    if translated:
                        store.set_translation(db_path, session_id, record["seq"], translated)
                        # speed 模式下先显示的是 MT 译文：精译与它太像就别替换，
                        # 那种"改写几个字"的抖动比不修更烦人
                        if speed_mode and fallback_text:
                            similarity = difflib.SequenceMatcher(
                                None, fallback_text, translated
                            ).ratio()
                            if similarity >= 0.75:
                                continue
                        # 收尾的完整文本：客户端漏接 delta 时用它兜底（幂等覆盖）
                        await _broadcast(
                            session_id,
                            {"type": "translation", "seq": record["seq"], "target": translated},
                        )
                queue.task_done()
            stop.set()

        async def auto_summary() -> None:
            minutes = current.auto_summary_minutes
            if minutes <= 0:
                return
            while not stop.is_set():
                try:
                    await asyncio.wait_for(stop.wait(), timeout=minutes * 60)
                    return
                except asyncio.TimeoutError:
                    pass
                count = store.count_utterances(db_path, session_id)
                if count == 0:
                    continue
                try:
                    content = await asyncio.to_thread(
                        summarize,
                        engines.client,
                        current.resolved_summary_model(),
                        store.list_utterances(db_path, session_id),
                        store.get_note(db_path, session_id),
                    )
                except LLMError as exc:
                    await _broadcast(session_id, {"type": "error", "message": str(exc), "stage": "summary"})
                    continue
                record = store.add_summary(
                    db_path,
                    session_id,
                    content=content,
                    kind="auto",
                    model=current.resolved_summary_model(),
                    covers_upto=count,
                )
                await _broadcast(session_id, {"type": "summary", "summary": record})

        worker_task = asyncio.create_task(worker())
        summary_task = asyncio.create_task(auto_summary())
        partial_task = asyncio.create_task(partial_worker())

        try:
            while True:
                message = await websocket.receive()
                if message.get("type") == "websocket.disconnect":
                    break
                raw = message.get("bytes")
                if raw is not None:
                    # 帧头：<II> 8 字节（旧版，flags=0）或 <III> 12 字节（flags bit0=草稿）
                    if len(raw) >= 12:
                        start_ms, end_ms, flags = struct.unpack("<III", raw[:12])
                        pcm = raw[12:]
                    elif len(raw) > 8:
                        start_ms, end_ms = struct.unpack("<II", raw[:8])
                        flags = 0
                        pcm = raw[8:]
                    else:
                        continue
                    if len(pcm) < current.sample_rate // 2:  # <0.25 秒，丢弃
                        continue
                    if flags & 1:
                        # 草稿帧：不入库不排队，直接刷新"最新草稿"，由
                        # partial_worker 立即转写——YouTube 式边说边出字。
                        if len(pcm) < current.sample_rate:  # 草稿至少 0.5 秒，太短没意义
                            continue
                        latest_partial["pcm"] = pcm
                        latest_partial["start_ms"] = start_ms
                        latest_partial["end_ms"] = end_ms
                        latest_partial["seq_id"] += 1
                        continue
                    if queue.full():
                        await _broadcast(session_id, {"type": "status", "message": "处理不过来，丢弃一段"})
                        continue
                    await queue.put((pcm, start_ms, end_ms))
                    continue

                text_frame = message.get("text")
                if text_frame:
                    if '"ping"' in text_frame:
                        await _broadcast(session_id, {"type": "pong"})
                    elif '"flush"' in text_frame:
                        await queue.join()
                        await _broadcast(session_id, {"type": "flushed"})
                    elif '"tone"' in text_frame:
                        try:
                            tone_frame = json.loads(text_frame)
                        except ValueError:
                            tone_frame = {}
                        tone = str(tone_frame.get("tone") or "casual")
                        _TONE[session_id] = tone
                        await _broadcast(session_id, {"type": "tone", "mode": tone})
                    elif '"translation_priority"' in text_frame:
                        try:
                            prio_frame = json.loads(text_frame)
                        except ValueError:
                            prio_frame = {}
                        prio = str(prio_frame.get("translation_priority") or "quality")
                        _TRANSLATION_PRIORITY[session_id] = prio
                        await _broadcast(session_id, {"type": "translation_priority", "mode": prio})
                    elif '"output_mode"' in text_frame:
                        # 仅原文模式：本会话完全不做翻译，省掉整条 LLM 调用
                        try:
                            parsed_frame = json.loads(text_frame)
                        except ValueError:
                            parsed_frame = {}
                        mode = str(parsed_frame.get("output_mode") or "bilingual")
                        _OUTPUT_MODES[session_id] = mode
                        await _broadcast(session_id, {"type": "output_mode", "mode": mode})
        except WebSocketDisconnect:
            pass
        finally:
            stop.set()
            await queue.put(None)
            for task in (worker_task, summary_task, partial_task):
                task.cancel()
            await asyncio.gather(worker_task, summary_task, partial_task, return_exceptions=True)
            _HUBS.get(session_id, set()).discard(websocket)
            if not _HUBS.get(session_id):
                _HUBS.pop(session_id, None)
                _OUTPUT_MODES.pop(session_id, None)
                _TRANSLATION_PRIORITY.pop(session_id, None)
                _TONE.pop(session_id, None)
                _SPEAKERS.drop(session_id)

    return app



def _quote(text: str) -> str:
    from urllib.parse import quote

    return quote(text)


async def _broadcast(session_id: str, payload: Dict[str, Any]) -> None:
    """把一条消息发给这节课的**所有**连接。

    掉线的连接在这里摘除而不是触发整组失败——一个没关干净的旧标签页
    不该把正在上课的那个页面带崩。
    """
    for socket in list(_HUBS.get(session_id, ())):
        try:
            await socket.send_json(payload)
        except Exception:  # noqa: BLE001
            _HUBS.get(session_id, set()).discard(socket)

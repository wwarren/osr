"""Microsoft Memora as a library: one memory store per workspace.

Memora extracts facts from text, gives each an index phrase and cue phrases,
merges a fact into the one it updates, and searches all of them. This module
uses its prompts, extraction, update decision, search and retrieval policy
unchanged, and replaces what is unsafe in a shared service (tested against the
pinned commit in tests/memora/test_memora.py):

 - its chat and embedding clients (models.py), and with them Torch,
   Transformers and Azure;
 - storing: Memora drops a new fact whose index is taken, deletes the old fact
   of an update before it has the new one, and merges with a candidate the
   model did not name;
 - deleting: Memora stops at a cue that is already gone;
 - its word index, which it builds once and never again;
 - its output: it logs and prints the memories themselves.
"""

import importlib.util
import logging
import os
import re
import sys
import threading
import time
import types
from collections import OrderedDict

import chromadb
from omegaconf import OmegaConf

from .errors import MemoraError, Permanent, Transient
from .models import ChatModel, EmbeddingModel


def _import_memora():
    """Make `memora` importable without its __init__ (which loads its terminal
    browser) and with this service's two model clients."""
    spec = importlib.util.find_spec("memora")
    if spec is None:
        raise ImportError("Memora's src directory is not on the Python path")
    package = types.ModuleType("memora")
    package.__path__ = list(spec.submodule_search_locations)
    sys.modules["memora"] = package
    for module, name, replacement in (("llm", "ChatCompletionModel", ChatModel),
                                      ("embedding", "BaseEmbeddingModel", EmbeddingModel)):
        stand_in = types.ModuleType("memora.utils." + module)
        setattr(stand_in, name, replacement)
        sys.modules[stand_in.__name__] = stand_in
    # Nothing Memora says may reach the journal: it quotes the memories.
    quiet = logging.getLogger("memora")
    quiet.addHandler(logging.NullHandler())
    quiet.propagate = False
    quiet.setLevel(logging.CRITICAL + 1)


_import_memora()

from memora.builder.chat_memory_builder import ChatMemoryBuilder  # noqa: E402
from memora.core.memory import AgentMemory, QueryMode  # noqa: E402
from memora.core.memory_entry import MemoryEntry  # noqa: E402
from memora.db_clients.chromadb_client import ChromaDBClient  # noqa: E402
from memora.retriever.prompted_policy_retriever import PromptedPolicyRetriever  # noqa: E402
from memora.utils.memory import generate_history  # noqa: E402

PRIMARY = {"linked_memory": {"$eq": ""}}
WORKSPACES_INDEXED = 64         # word indexes kept in memory
ID_LENGTH = 16                  # hex digits of a record's SHA-256 shown to callers
MEMORY_ID = re.compile(r"[0-9a-f]{%d}" % ID_LENGTH)


def phrase(text, limit=200):
    """TEXT as one index phrase. Memora joins phrases with "||"."""
    return " ".join((text or "").replace("||", " ").split())[:limit].strip()


def segments(text, size):
    """TEXT in parts of at most SIZE characters, split at a paragraph, line,
    sentence or word where there is one."""
    parts = []
    text = text.strip()
    while len(text) > size:
        for mark in ("\n\n", "\n", ". ", " "):
            cut = text.rfind(mark, size // 2, size)
            if cut >= 0:
                cut += len(mark)
                break
        else:
            cut = size
        parts.append(text[:cut].strip())
        text = text[cut:].strip()
    return [part for part in [*parts, text] if part]


class Memory(AgentMemory):
    """One workspace. Writes are ordered so that a crash leaves at worst a cue
    too many, never a fact missing; reading skips such cues."""

    def __init__(self, cfg, workspace):
        super().__init__(cfg, workspace)
        self.lock = threading.RLock()

    def _changed(self):
        """Drop the word index; the next search builds it again."""
        with self.lock:
            self._store._bm25_indices.clear()
            self._store._bm25_doc_ids.clear()

    release = _changed

    def query(self, context, top_k=5, *args, enhance_query=False, **options):
        with self.lock:
            return super().query(context, top_k, *args, enhance_query=enhance_query, **options)

    def _cues(self, entry):
        """ENTRY's cues that can be stored: one that names a fact would replace it."""
        cues = []
        for cue in map(phrase, entry.get_cue_indices()):
            taken = self.get(cue) if cue else None
            if cue and cue != entry.index and cue not in cues and not (taken and taken.is_primary_index()):
                cues.append(cue)
        return cues[:10]

    def _unlink(self, cue, index):
        entry = self.get(cue)
        if entry is None or entry.is_primary_index():
            return
        others = [linked for linked in entry.get_linked_memories() if linked != index]
        if others:
            self._store.upsert(cue, "", {"linked_memory": "||".join(others)})
        else:
            self._store.delete(cue)

    def _write(self, entry):
        cues = self._cues(entry)
        entry.cue_indices = "||".join(cues)
        self._store.upsert(entry.index, entry.value, entry.get_metadata())
        for cue in cues:
            known = self.get(cue)
            linked = known.get_linked_memories() if known else []
            if entry.index not in linked:
                self._store.upsert(cue, "", {"linked_memory": "||".join([*linked, entry.index])})
        return cues

    def add(self, entry):
        with self.lock:
            taken = self.get(entry.index)
            if taken is not None and taken.is_primary_index():
                raise ValueError("this index is taken")
            self._write(entry)
            self._changed()

    def replace(self, old, new):
        """NEW in OLD's place; NEW is stored before anything of OLD goes."""
        with self.lock:
            cues = self._write(new)
            for cue in old.get_cue_indices():
                if cue not in cues or new.index != old.index:
                    self._unlink(cue, old.index)
            if new.index != old.index:
                self._store.delete(old.index)
            self._changed()

    def delete(self, key):
        with self.lock:
            entry = self.get(key)
            if entry is None or entry.is_cue_index():
                return False
            self._store.delete(entry.index)
            for cue in entry.get_cue_indices():
                self._unlink(cue, entry.index)
            self._changed()
            return True

    def count(self):
        return len(self._store.collection.get(where=PRIMARY, include=[])["ids"])

    def all(self):
        """Every fact, the newest first."""
        found = self._store.collection.get(where=PRIMARY, include=["metadatas"])
        entries = [MemoryEntry.from_dict(dict(data)) for data in found["metadatas"]]
        return sorted(entries, key=lambda entry: (entry.creation_time or "", entry.index), reverse=True)

    def by_id(self, memory_id):
        with self.lock:
            ids = [i for i in self._store.collection.get(where=PRIMARY, include=[])["ids"] if i.startswith(memory_id)]
            if len(ids) != 1:
                return None
            return MemoryEntry.from_dict(dict(self._store.collection.get(ids=ids, include=["metadatas"])["metadatas"][0]))


class Builder(ChatMemoryBuilder):
    """Memora's extraction and update decision, with safe storing."""

    def _check(self):
        """Raise what Memora swallowed, before anything is stored on its account."""
        failure, self._model_client.failure = self._model_client.failure, None
        if failure:
            raise failure

    def generate_memory_entries(self, content, *args, **options):
        # The text itself: Memora would put a Python dict's repr in the prompt.
        entries = super().generate_memory_entries(content["text"] if isinstance(content, dict) else content, *args, **options)
        self._check()
        return entries

    def _query_update_candidates(self, entry):
        # Memora means to leave this text's own facts out; its query drops that condition.
        return [found for found in super()._query_update_candidates(entry) if found.creation_time != entry.creation_time]

    def _decide_memory_update(self, new_entry, update_candidates):
        decision = super()._decide_memory_update(new_entry, update_candidates)
        self._check()
        number, value = decision.get("best_candidate_index"), (decision.get("updated_value") or "").strip()
        if decision["should_update"] and number is None and len(update_candidates) == 1:
            number = 0
        if not (decision["should_update"] and value and number is not None and 0 <= number < len(update_candidates)):
            return {"should_update": False}
        best = update_candidates[number]
        return {"should_update": True, "best_candidate": best, "updated_value": value,
                "updated_index": phrase(decision.get("updated_index")) or best.index}

    def _free(self, index):
        name, number = index, 2
        while (taken := self.agent_memory.get(name)) is not None and taken.is_primary_index():
            name, number = f"{index} ({number})", number + 1
        return name

    def upsert_memory_entry(self, entry):
        entry.index, entry.value = phrase(entry.index), entry.value.strip()
        if not entry.index or not entry.value:
            return
        same = self.agent_memory.get(entry.index)
        candidates = self._query_update_candidates(entry)
        if same is not None and same.is_primary_index():
            if same.value == entry.value:
                self._build_stats["duplicate"] += 1
                return
            if same.creation_time != entry.creation_time:
                same.score = 1.0
                candidates = [same, *(c for c in candidates if c.index != same.index)]
        decision = self._decide_memory_update(entry, candidates) if candidates else {"should_update": False}
        if decision["should_update"]:
            self.update_memory(entry, decision)
            self._build_stats["update"] += 1
        else:
            entry.index = self._free(entry.index)
            self.agent_memory.add(entry)
            self._build_stats["new"] += 1

    def update_memory(self, entry, update_decision):
        best, index = update_decision["best_candidate"], update_decision["updated_index"]
        taken = self.agent_memory.get(index)
        if index != best.index and taken is not None and taken.is_primary_index():
            index = best.index
        cues = best.get_cue_indices()
        if self.cfg.memory.enable_cue_index:
            cues = self.cue_index_generator.generate_cue_indices(update_decision["updated_value"], index) or cues
            self._check()
        self.agent_memory.replace(best, MemoryEntry(
            memory_type="factual", index=index, value=update_decision["updated_value"], creation_time=entry.creation_time,
            timestamp=entry.timestamp, cue_indices="||".join(cues), history=generate_history(entry, best)))


class Engine:
    """The workspaces. Chroma's files belong to one process: this one."""

    def __init__(self, settings):
        self.settings = settings
        ChatModel.settings = EmbeddingModel.settings = settings
        path = os.path.abspath(settings.chroma_dir)
        # Memora's client for this path, made here to switch Chroma's telemetry off.
        self.chroma = ChromaDBClient._clients[path] = chromadb.PersistentClient(
            path=path, settings=chromadb.Settings(anonymized_telemetry=False))
        self.cfg = OmegaConf.create({
            "memory": {"persist_path": path, "db_type": "chromadb", "distance": "cosine", "collection_name": "mem",
                       "query_score_threshold": settings.query_threshold, "update_score_threshold": settings.update_threshold,
                       "top_k": 10, "cue_top_k": 10, "enable_cue_index": settings.cue_index,
                       "enable_hybrid_search": settings.hybrid_search, "hybrid_search_method": "bm25", "hybrid_top_k": 10,
                       "bm25_score_threshold": 0.4, "multimodal_support": False, "enable_episodic_memory": False},
            "retrieval": {"enable_llm_filter": False, "enable_relaxed_frontier": False}, "eval": {"max_workers": 2},
            "llm": {"model": settings.chat_model}, "openai": {}})
        self.open, self.lock = OrderedDict(), threading.Lock()

    def memory(self, workspace):
        with self.lock:
            if workspace not in self.open:
                self.open[workspace] = Memory(self.cfg, workspace)
            self.open.move_to_end(workspace)
            memory = self.open[workspace]
            idle = list(self.open.values())[-WORKSPACES_INDEXED - 1] if len(self.open) > WORKSPACES_INDEXED else None
        if idle:
            idle.release()
        return memory

    def remember(self, workspace, text, date):
        """Extract TEXT's facts, as said on DATE, and store them. (new, updated, already known)"""
        memory = self.memory(workspace)
        if memory.count() >= self.settings.max_memories:
            raise Permanent(f"this memory is full ({self.settings.max_memories} entries); forget some first")
        builder = Builder(self.cfg, memory, ChatModel())
        builder.build(text, {"timestamp": date})
        stats = builder._build_stats
        return stats["new"], stats["update"], stats["duplicate"]

    def recall(self, workspace, query, limit, deep):
        """(memories, whether the deep search ran)"""
        memory = self.memory(workspace)
        if deep:
            model = ChatModel(deadline=time.monotonic() + self.settings.deep_timeout)
            try:
                found = PromptedPolicyRetriever(self.cfg, memory, model, self.settings.deep_steps).retrieve(query, top_k=limit)
                # Memora stops at its first failed decision and returns what it has.
                return found[:limit], model.failure is None
            except Transient:
                raise
            except Exception as exc:            # the policy answered with something Memora cannot use
                logging.getLogger("osr-memora").warning("deep recall failed (%s); using the plain search", type(exc).__name__)
        mode = QueryMode.BOTH if self.settings.cue_index else QueryMode.PRIMARY_ONLY
        return memory.query(query, limit, query_mode=mode, enable_hybrid_search=self.settings.hybrid_search), False

    def drop(self, workspace):
        with self.lock:
            self.open.pop(workspace, None)
            name = f"{self.cfg.memory.collection_name}_{workspace}"
            if name in [getattr(c, "name", c) for c in self.chroma.list_collections()]:
                self.chroma.delete_collection(name)


def record_id(index):
    from memora.utils.misc import index_to_id
    return index_to_id(index)[:ID_LENGTH]


def missing():
    return MemoraError(404, "not_found", "No such memory; list or recall memories for current IDs")

"""What Memora calls for chat and embeddings, in place of its own clients.

Memora's utils/llm.py and utils/embedding.py know Azure, api.openai.com and
models loaded into the process with Transformers. These two classes take their
names (engine.py) and speak to this CT's loopback endpoints instead.
"""

import http.client
import json
import re
import time
import urllib.error
import urllib.request

from pydantic import ValidationError

from .errors import Permanent, Transient

OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
THINKING = re.compile(r"^\s*<think>.*?</think>", re.S)
FENCE = re.compile(r"^```[A-Za-z]*\s*\n(.*?)\n?```\s*$", re.S)
# The local embedding model has a 2048-token window; an index is one phrase.
EMBEDDING_CHARS = 2000


class Rejected(Permanent):
    """The model server refused the request itself (HTTP 400, 413 or 422)."""


def post(url, body, timeout):
    request = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json"})
    try:
        with OPENER.open(request, timeout=timeout) as response:
            return json.load(response)
    except urllib.error.HTTPError as exc:
        exc.close()
        if exc.code in (400, 413, 422):
            raise Rejected(f"the model server refused the request (HTTP {exc.code})") from None
        raise Transient(f"the model server answered HTTP {exc.code}") from None
    except (OSError, ValueError, http.client.HTTPException) as exc:
        raise Transient(f"the model server did not answer ({type(exc).__name__})") from None


def plain(text):
    """A reply without a reasoning model's thoughts or a Markdown code fence."""
    text = THINKING.sub("", text or "").strip()
    fenced = FENCE.match(text)
    return fenced[1].strip() if fenced else text


class ChatModel:
    """Memora's ChatCompletionModel. Memora catches every exception of some
    calls and carries on without them; `failure` keeps the last one that a
    retry may cure, for the caller to raise once Memora returns."""

    settings = None

    def __init__(self, cfg=None, token_usage_callback=None, deadline=None):
        self.deadline = deadline
        self.failure = None

    def invoke(self, input, prompt_args=None, response_format=None, source="", temperature=None, **_):
        messages = input if isinstance(input, list) else \
            [{"role": "user", "content": input.format(**prompt_args) if prompt_args else input}]
        try:
            if response_format is None:
                # Memora's retrieval policy parses this itself and asks for JSON.
                shape = {"type": "json_object"} if source == "PromptedPolicyRetriever" else None
                return plain(self._ask(messages, shape, temperature))
            return self._structured(messages, response_format, temperature)
        except Transient as exc:
            self.failure = exc
            raise

    def _structured(self, messages, model, temperature):
        schema = model.model_json_schema()
        # In words too: a server may ignore response_format without saying so.
        messages = [*messages, {"role": "user", "content": "Reply with one JSON object and nothing else. It must match this "
                                "JSON schema:\n" + json.dumps(schema, separators=(",", ":"))}]
        shapes = [{"type": "json_object"}]
        if self.settings.structured_output == "json_schema":
            shapes.insert(0, {"type": "json_schema", "json_schema": {"name": model.__name__, "schema": schema}})
        problem = "invalid JSON"
        for attempt in range(2):
            try:
                text = self._ask(messages, shapes[0], temperature)
            except Rejected:
                if len(shapes) == 1:
                    raise
                shapes.pop(0)                   # no JSON-schema support there
                text = self._ask(messages, shapes[0], temperature)
            try:
                return model.model_validate_json(plain(text))
            except ValidationError as exc:
                problem = exc.errors()[0]["type"]
            temperature = 0.3 * (attempt + 1)   # the same answer again would not help
        raise Permanent(f"the chat model did not return the requested JSON ({problem})")

    def _ask(self, messages, shape, temperature):
        timeout = self.settings.chat_timeout
        if self.deadline is not None:
            timeout = min(timeout, self.deadline - time.monotonic())
            if timeout <= 0:
                raise Transient("the time for this search is over")
        body = {"model": self.settings.chat_model, "messages": messages, "stream": False,
                "max_tokens": self.settings.max_output_tokens, "temperature": 0 if temperature is None else temperature}
        if shape:
            body["response_format"] = shape
        try:
            return post(self.settings.chat_url + "/chat/completions", body, timeout)["choices"][0]["message"].get("content") or ""
        except (KeyError, IndexError, TypeError, AttributeError):
            raise Transient("the model server sent an answer without a message") from None


class EmbeddingModel:
    """Memora's BaseEmbeddingModel."""

    settings = None

    def __init__(self, cfg=None, client=None):
        pass

    def generate_embeddings(self, input):
        s = self.settings
        body = {"model": s.embedding_model, "input": [text[:EMBEDDING_CHARS] for text in input], "encoding_format": "float"}
        answer = post(s.embedding_url + "/embeddings", body, s.embedding_timeout)
        try:
            vectors = [row["embedding"] for row in sorted(answer["data"], key=lambda row: row.get("index", 0))]
        except (KeyError, TypeError, AttributeError):
            vectors = []
        if len(vectors) != len(input):
            raise Transient("the embedding server sent an incomplete answer")
        return vectors

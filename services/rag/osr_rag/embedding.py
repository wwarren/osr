"""Client of the configured /v1/embeddings endpoint."""

import http.client
import json
import math
import urllib.error
import urllib.request

from .config import VECTOR_DIMENSIONS
from .errors import Permanent, Transient


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    # A redirect would carry the key and the text to a host nobody configured.
    def redirect_request(self, *args, **kwargs):
        return None


class Embedder:
    def __init__(self, settings):
        self.settings = settings
        # The endpoint is configured by address: no proxy from the environment.
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)

    @property
    def model(self):
        return self.settings.embedding_model

    def _call(self, inputs, timeout):
        headers = {"Content-Type": "application/json"}
        if self.settings.embedding_key:
            headers["Authorization"] = "Bearer " + self.settings.embedding_key
        body = json.dumps({"model": self.model, "input": inputs, "encoding_format": "float"}).encode()
        request = urllib.request.Request(self.settings.embedding_url + "/embeddings", body, headers)
        try:
            with self.opener.open(request, timeout=timeout) as response:
                reply = json.loads(response.read())
        except urllib.error.HTTPError as exc:
            exc.close()
            # Never the reply's text: some servers repeat the input in it.
            message = f"the embedding endpoint answered HTTP {exc.code}"
            if exc.code in (408, 429) or exc.code >= 500:
                raise Transient(message) from None
            raise Permanent(message) from None
        except (OSError, http.client.HTTPException, ValueError) as exc:
            raise Transient(f"the embedding endpoint did not answer ({type(exc).__name__})") from exc
        try:
            rows = sorted(reply["data"], key=lambda row: row["index"])
            vectors = [[float(x) for x in row["embedding"]] for row in rows]
            indexes = [row["index"] for row in rows]
        except (KeyError, TypeError, ValueError) as exc:
            raise Permanent("the embedding endpoint sent no usable vectors") from exc
        if indexes != list(range(len(inputs))):
            raise Permanent("the embedding endpoint sent another number of vectors than asked for")
        for vector in vectors:
            if len(vector) != VECTOR_DIMENSIONS:
                raise Permanent(f"the embedding endpoint sent {len(vector)} dimensions; "
                                f"this index holds {VECTOR_DIMENSIONS}")
            if not all(map(math.isfinite, vector)) or not any(vector):
                raise Permanent("the embedding endpoint sent an unusable vector")
        return vectors

    def documents(self, texts):
        vectors = []
        for start in range(0, len(texts), self.settings.embedding_batch):
            vectors += self._call(texts[start:start + self.settings.embedding_batch], self.settings.embedding_timeout)
        return vectors

    def query(self, text):
        instruction = self.settings.query_instruction
        if instruction and instruction != "none":
            text = f"Instruct: {instruction}\nQuery:{text}"
        return self._call([text], self.settings.query_timeout)[0]


def literal(vector):
    """VECTOR as pgvector's text form."""
    return "[" + ",".join(f"{x:.8g}" for x in vector) + "]"

"""Text extraction. PDF and DOCX parsing runs in a child process with limits:
those parsers read untrusted bytes, and a hostile file may use up only the child.
"""

import io
import json
import re
import resource
import subprocess
import sys
import zipfile
from dataclasses import dataclass, field
from html.parser import HTMLParser
from pathlib import PurePosixPath
from xml.etree import ElementTree

from . import dates
from .errors import Permanent

PDF = "application/pdf"
DOCX = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
MARKDOWN, HTML, TEXT, CODE = "text/markdown", "text/html", "text/plain", "text/x-source"
MIME_TYPES = (MARKDOWN, TEXT, HTML, PDF, DOCX, CODE)
EXTENSIONS = {
    ".md": MARKDOWN, ".markdown": MARKDOWN, ".mdx": MARKDOWN, ".html": HTML, ".htm": HTML, ".xhtml": HTML,
    ".pdf": PDF, ".docx": DOCX, ".txt": TEXT, ".text": TEXT, ".rst": TEXT, ".log": TEXT, ".csv": TEXT,
}
LANGUAGES = {
    ".py": "python", ".sh": "shell", ".bash": "shell", ".js": "javascript", ".mjs": "javascript", ".ts": "typescript",
    ".tsx": "typescript", ".jsx": "javascript", ".go": "go", ".rs": "rust", ".c": "c", ".h": "c", ".cc": "cpp",
    ".cpp": "cpp", ".hpp": "cpp", ".java": "java", ".kt": "kotlin", ".rb": "ruby", ".php": "php", ".pl": "perl",
    ".lua": "lua", ".sql": "sql", ".css": "css", ".yml": "yaml", ".yaml": "yaml", ".toml": "toml", ".ini": "ini",
    ".conf": "ini", ".cfg": "ini", ".service": "ini", ".json": "json", ".xml": "xml", ".swift": "swift",
    ".cs": "csharp", ".tf": "terraform", ".ps1": "powershell",
}
LANGUAGE_NAMES = {"dockerfile": "dockerfile", "makefile": "make"}
# Part of a document's index revision: raise it when the output changes, so
# that a sync indexes unchanged sources again.
PARSER_REVISION = 1
MAX_UNPACKED = 200 * 1024 * 1024
MAX_TEXT = 20 * 1024 * 1024


@dataclass
class Extracted:
    text: str
    markdown: bool = False          # headings and fences in text mean structure
    title: str = ""
    created: int | None = None
    modified: int | None = None
    date_type: str | None = None
    facts: dict = field(default_factory=dict)


def mime_of(name):
    """The type a file NAME stands for, or None when this service has no reader."""
    path = PurePosixPath(name.lower())
    if path.suffix in EXTENSIONS:
        return EXTENSIONS[path.suffix]
    if path.suffix in LANGUAGES or path.name in LANGUAGE_NAMES:
        return CODE
    return TEXT if path.name in ("license", "readme", "changelog", "notice", "authors") else None


def language_of(name):
    path = PurePosixPath(name.lower())
    return LANGUAGES.get(path.suffix) or LANGUAGE_NAMES.get(path.name)


def clean(text):
    """LF line ends, and none of the characters PostgreSQL text cannot hold."""
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    return "".join(c for c in text if c in "\n\t" or (c >= " " and not "\ud800" <= c <= "\udfff" and c != "\x7f"))


def one_line(text, limit=300):
    return re.sub(r"\s+", " ", clean(str(text or ""))).strip()[:limit]


def decode(data):
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return data.decode("utf-16", "replace")
    if b"\0" in data[:65536]:
        raise Permanent("the file is binary, not text")
    try:
        return data.decode("utf-8-sig")
    except UnicodeDecodeError:
        return data.decode("latin-1")


class _Html(HTMLParser):
    SKIP = {"script", "style", "template", "noscript", "svg", "iframe", "object", "nav", "footer"}
    BLOCK = {"p", "div", "section", "article", "main", "header", "ul", "ol", "table", "tr", "blockquote",
             "dl", "dt", "dd", "figure", "figcaption", "form", "aside", "details", "summary"}
    CREATED = ("article:published_time", "datepublished", "date", "dc.date", "dcterms.created", "dc.date.issued")
    MODIFIED = ("article:modified_time", "og:updated_time", "datemodified", "last-modified", "dcterms.modified")

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.out, self.skip, self.pre, self.heading = [], 0, 0, None
        self.title, self.in_title, self.meta = [], False, {}

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self.skip += 1
        elif tag == "title":
            self.in_title = True
        elif tag == "meta":
            values = {k: v or "" for k, v in attrs}
            name = (values.get("property") or values.get("name") or values.get("itemprop") or
                    values.get("http-equiv") or "").lower()
            if name:
                self.meta.setdefault(name, values.get("content", ""))
        elif self.skip:
            return
        elif re.fullmatch("h[1-6]", tag):
            self.heading, self.out = [], self.out + ["\n\n"]
        elif tag == "pre":
            self.pre += 1
            self.out.append("\n\n```\n")
        elif tag == "li":
            self.out.append("\n- ")
        elif tag == "br":
            self.out.append("\n")
        elif tag in ("td", "th"):
            self.out.append(" | ")
        elif tag in self.BLOCK:
            self.out.append("\n\n" if tag != "tr" else "\n")

    def handle_endtag(self, tag):
        if tag in self.SKIP:
            self.skip = max(0, self.skip - 1)
        elif tag == "title":
            self.in_title = False
        elif self.skip:
            return
        elif re.fullmatch("h[1-6]", tag) and self.heading is not None:
            text = one_line("".join(self.heading))
            self.heading = None
            if text:
                self.out.append("#" * int(tag[1]) + " " + text + "\n\n")
        elif tag == "pre" and self.pre:
            self.pre -= 1
            self.out.append("\n```\n\n")
        elif tag in self.BLOCK:
            self.out.append("\n")

    def handle_data(self, data):
        if self.in_title:
            self.title.append(data)
        elif self.skip:
            return
        elif self.heading is not None:
            self.heading.append(data)
        else:
            self.out.append(data if self.pre else re.sub(r"\s+", " ", data))

    def date(self, names):
        return next((d for d in (dates.parse(self.meta.get(n)) for n in names) if d), None)


def from_html(data):
    page = _Html()
    page.feed(decode(data))
    page.close()
    text = re.sub(r"[ \t]+\n", "\n", "".join(page.out))
    return Extracted(re.sub(r"\n{3,}", "\n\n", text).strip(), True, one_line("".join(page.title)),
                     page.date(page.CREATED), page.date(page.MODIFIED), dates.HTML)


def from_pdf(data):
    from pypdf import PdfReader
    from pypdf.errors import PyPdfError
    try:
        reader = PdfReader(io.BytesIO(data))
        if reader.is_encrypted and not reader.decrypt(""):
            raise Permanent("the PDF needs a password")
        pages = []
        for number, page in enumerate(reader.pages, 1):
            text = (page.extract_text() or "").strip()
            if text:
                # A page is the only structure a PDF reliably has to cite.
                pages.append(f"# Page {number}\n\n" + re.sub(r"(?m)^(#|```)", r" \1", text))
        info = reader.metadata or {}
        facts = {"pages": len(reader.pages)}
        return Extracted("\n\n".join(pages), True, one_line(info.get("/Title")), dates.parse(info.get("/CreationDate")),
                         dates.parse(info.get("/ModDate")), dates.DOCUMENT, facts)
    except (PyPdfError, ValueError, KeyError, TypeError, AttributeError, IndexError) as exc:
        raise Permanent(f"the PDF cannot be read ({type(exc).__name__})") from exc


def _xml(archive, name):
    data = archive.read(name)
    if b"<!DOCTYPE" in data or b"<!ENTITY" in data:
        raise Permanent("the DOCX declares XML entities")
    return ElementTree.fromstring(data)


def from_docx(data):
    w = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            if sum(item.file_size for item in archive.infolist()) > MAX_UNPACKED:
                raise Permanent("the DOCX unpacks to too much data")
            body = _xml(archive, "word/document.xml").find(w + "body")
            core = _xml(archive, "docProps/core.xml") if "docProps/core.xml" in archive.namelist() else None
    except (zipfile.BadZipFile, KeyError, ElementTree.ParseError, NotImplementedError, RuntimeError) as exc:
        raise Permanent(f"the DOCX cannot be read ({type(exc).__name__})") from exc

    def words(node):
        out = []
        for item in node.iter():
            if item.tag == w + "t":
                out.append(item.text or "")
            elif item.tag == w + "tab":
                out.append("\t")
            elif item.tag in (w + "br", w + "cr"):
                out.append("\n")
        return "".join(out).strip()

    parts = []
    for node in body if body is not None else ():
        if node.tag == w + "p":
            text = words(node)
            style = node.find(f"{w}pPr/{w}pStyle")
            level = re.fullmatch(r"(?i)heading\s*([1-6])|(title)", style.get(w + "val", "") if style is not None else "")
            if text and level:
                text = "#" * int(level.group(1) or 1) + " " + one_line(text)
            parts.append(text)
        elif node.tag == w + "tbl":
            parts.append("\n".join(" | ".join(one_line(words(cell), 5000) for cell in row.iter(w + "tc"))
                                   for row in node.iter(w + "tr")))
    fields = {item.tag.rsplit("}", 1)[-1]: item.text for item in core} if core is not None else {}
    return Extracted("\n\n".join(p for p in parts if p), True, one_line(fields.get("title")),
                     dates.parse(fields.get("created")), dates.parse(fields.get("modified")), dates.DOCUMENT)


READERS = {PDF: from_pdf, DOCX: from_docx}


def _child(mime, data, timeout):
    try:
        done = subprocess.run([sys.executable, "-m", "osr_rag.extract", mime], input=data,
                              capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        raise Permanent("reading the file took too long") from exc
    if done.returncode == 3:
        raise Permanent(done.stdout.decode("utf-8", "replace")[:300])
    if done.returncode:
        raise Permanent("the file could not be read (its reader stopped: too large or damaged)")
    return Extracted(**json.loads(done.stdout))


def extract(name, mime, data, timeout=120):
    """Extracted text and metadata of DATA, or Permanent."""
    if mime in READERS:
        result = _child(mime, data, timeout)
    elif mime == HTML:
        result = from_html(data)
    elif mime in (MARKDOWN, TEXT, CODE):
        result = Extracted(decode(data), markdown=mime == MARKDOWN)
    else:
        raise Permanent(f"no reader for {mime}")
    result.text = clean(result.text)
    if len(result.text) > MAX_TEXT:
        raise Permanent("the document has too much text")
    if not result.text.strip():
        raise Permanent("the document has no text (a scan needs OCR first)")
    if not result.title and result.markdown:
        heading = re.search(r"(?m)^#\s+(.+?)\s*#*$", result.text)
        if heading and mime == MARKDOWN:
            result.title = one_line(heading.group(1))
    result.title = result.title or one_line(PurePosixPath(name).name) or "Untitled"
    if language_of(name):
        result.facts["language"] = language_of(name)
    result.facts["mime_type"] = mime
    return result


def main():
    resource.setrlimit(resource.RLIMIT_AS, (2 * 1024 ** 3, 2 * 1024 ** 3))
    resource.setrlimit(resource.RLIMIT_CPU, (300, 300))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    data = sys.stdin.buffer.read()
    try:
        result = READERS[sys.argv[1]](data)
    except Permanent as exc:
        sys.stdout.write(str(exc))
        sys.exit(3)
    sys.stdout.write(json.dumps(result.__dict__))


if __name__ == "__main__":
    main()

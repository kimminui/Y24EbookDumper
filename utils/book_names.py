"""Stable book names with collision protection for capture and export paths."""

from contextlib import contextmanager
import fcntl
import json
from pathlib import Path
import re
import unicodedata
from uuid import uuid4


def safe_title(title):
    name = unicodedata.normalize("NFC", title or "")
    name = re.sub(r'[\x00-\x1f\x7f/\\:*?"<>|]', " ", name)
    name = " ".join(name.split()).strip(" .")
    if not name:
        name = "제목 없는 책"
    if re.fullmatch(r"CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]", name, flags=re.I):
        name = "_" + name
    while len(name.encode("utf-8")) > 180:
        name = name[:-1]
    return name.rstrip(" .")


def _write_json(path, value):
    temporary = path.with_name(path.name + "." + uuid4().hex + ".tmp")
    try:
        temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2), encoding="utf-8")
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


@contextmanager
def _locked(path):
    with path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)


def session_info(directory):
    directory = Path(directory).resolve()
    with _locked(directory / ".session.lock"):
        path = directory / ".session.json"
        if not path.exists():
            _write_json(path, {"id": uuid4().hex, "original_directory": str(directory)})
        return json.loads(path.read_text(encoding="utf-8"))


def rename_capture(directory, title):
    """Caller must hold the capture writer's lock while moving its directory."""
    directory = Path(directory).resolve()
    session_info(directory)
    name = safe_title(title)
    if directory.name == name:
        return directory
    with _locked(directory.parent / ".capture-names.lock"):
        index = 1
        while True:
            target = directory.parent / (name if index == 1 else f"{name} ({index})")
            if target == directory:
                return directory
            try:
                target.mkdir()
            except FileExistsError:
                index += 1
                continue
            try:
                # POSIX rename replaces the empty directory reserved above.
                directory.rename(target)
            except Exception:
                target.rmdir()
                raise
            return target


def output_path(directory, output_dir, title):
    """Reserve a title for this session, allowing repeated updates to that file."""
    directory = Path(directory).resolve()
    output_dir = Path(output_dir).resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    session = session_info(directory)
    registry_path = output_dir / ".epub-names.json"
    with _locked(output_dir / ".epub-names.lock"):
        registry = json.loads(registry_path.read_text(encoding="utf-8")) if registry_path.exists() else {}
        # Adopt legacy session-named exports, so successful updates can retire them.
        own_captures = {str(directory), session["original_directory"]}
        for report_path in output_dir.glob("*.report.json"):
            try:
                report = json.loads(report_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if report.get("session_id") == session["id"] or report.get("capture") in own_captures:
                name = report_path.name[:-len(".report.json")] + ".epub"
                if registry.get(name, session["id"]) == session["id"]:
                    registry[name] = session["id"]
        name = safe_title(title)
        index = 1
        while True:
            filename = (name if index == 1 else f"{name} ({index})") + ".epub"
            owner = registry.get(filename)
            if owner == session["id"]:
                break
            if owner is None and not (output_dir / filename).exists() and not (output_dir / filename).with_suffix(".report.json").exists():
                registry[filename] = session["id"]
                break
            index += 1
        previous = [output_dir / key for key, owner in registry.items() if owner == session["id"] and key != filename]
        _write_json(registry_path, registry)
    return output_dir / filename, previous, session["id"]


def retire_previous(output, previous, session_id):
    """Remove superseded names only after the new EPUB and report were saved."""
    output = Path(output)
    registry_path = output.parent / ".epub-names.json"
    with _locked(output.parent / ".epub-names.lock"):
        registry = json.loads(registry_path.read_text(encoding="utf-8"))
        for path in previous:
            if path.parent == output.parent and registry.get(path.name) == session_id:
                path.unlink(missing_ok=True)
                path.with_suffix(".report.json").unlink(missing_ok=True)
                del registry[path.name]
        _write_json(registry_path, registry)

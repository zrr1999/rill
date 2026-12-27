"""Regular-file reads and atomic output for repository scripts."""

from contextlib import contextmanager, suppress
import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile

MAX_METADATA_BYTES = 32 * 1024 * 1024


def _identity(metadata: os.stat_result) -> tuple[int, ...]:
    return (metadata.st_dev, metadata.st_ino, metadata.st_size,
            metadata.st_mtime_ns, metadata.st_ctime_ns)


@contextmanager
def _regular_file(path: Path, *, follow_symlinks: bool):
    # Opening a FIFO must not wait for a writer.
    flags = os.O_RDONLY | os.O_CLOEXEC | os.O_NONBLOCK
    if not follow_symlinks:
        flags |= os.O_NOFOLLOW
    with os.fdopen(os.open(path, flags), "rb") as source:
        before = os.fstat(source.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError(f"File must be a regular file: {path}")
        yield source, before.st_size
        if _identity(before) != _identity(os.fstat(source.fileno())):
            raise ValueError(f"File changed while it was being read: {path}")


def sha256(path: Path) -> str:
    with _regular_file(path, follow_symlinks=True) as (source, _):
        return hashlib.file_digest(source, "sha256").hexdigest()


def read_regular_file(path: Path, *, max_bytes: int = MAX_METADATA_BYTES,
                      follow_symlinks: bool = False) -> bytes:
    with _regular_file(path, follow_symlinks=follow_symlinks) as (source, size):
        if size > max_bytes:
            raise ValueError(f"File exceeds the {max_bytes}-byte limit: {path}")
        data = source.read(size + 1)
        if len(data) != size:
            raise ValueError(f"File changed while it was being read: {path}")
        return data


def _unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key: {key}")
        result[key] = value
    return result


def read_json(path: Path, *, follow_symlinks: bool = False):
    data = read_regular_file(path, follow_symlinks=follow_symlinks)
    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=_unique_keys)
    except (ValueError, RecursionError) as error:
        raise ValueError(f"Invalid JSON in {path}: {error}") from error


def atomic_write(path: Path, content: str | bytes, *, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(content.encode("utf-8") if isinstance(content, str) else content)
            output.flush()
            os.fchmod(output.fileno(), mode)
            os.fsync(output.fileno())
        os.replace(temporary, path)
    except BaseException:
        with suppress(OSError):
            os.unlink(temporary)
        raise


def write_json(path: Path, value: object, *, sort_keys: bool = True) -> None:
    atomic_write(path, json.dumps(value, ensure_ascii=False, indent=2, sort_keys=sort_keys) + "\n")

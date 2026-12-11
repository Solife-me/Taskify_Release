"""Open a prepared attachment without following links or reopening it by path."""

import os
import stat
from pathlib import Path


def read_prepared_file(directory: Path, path: str, limit: int) -> bytes:
    source = Path(path)
    if source.parent != directory or source.name in ("", ".", ".."):
        raise ValueError(f"Save the file directly in this chat's attachment folder first: {directory}")
    if source.name.casefold() in {".env", ".envrc"} or source.name.casefold().startswith(".env."):
        raise ValueError("Environment and credential files cannot be sent as attachments")

    directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    root_fd = os.open(directory.parent, directory_flags)
    try:
        directory_fd = os.open(directory.name, directory_flags, dir_fd=root_fd)
        try:
            fd = os.open(source.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory_fd)
            with os.fdopen(fd, "rb") as attachment:
                info = os.fstat(attachment.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.geteuid():
                    raise ValueError("Attachments must be regular files owned by Hermes without filesystem links")
                if not 0 < info.st_size <= limit:
                    raise ValueError("The attachment is empty or exceeds the file size limit")
                payload = attachment.read(info.st_size + 1)
                if len(payload) != info.st_size:
                    raise ValueError("Finish writing the attachment before sending it")
        finally:
            os.close(directory_fd)
    finally:
        os.close(root_fd)
    return payload

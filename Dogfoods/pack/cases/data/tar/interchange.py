# Why: both ZIP methods and a missing seek must work with another writer.
# What: a small streaming archive, plus a copy with a changed stored byte.
# How: run python interchange.py. Use fixed fields and the Python standard
# library so regenerating the fixture needs no Mk executable.

import io
from pathlib import Path
import zipfile


class Pipe(io.BytesIO):
    def seek(self, *args):
        raise io.UnsupportedOperation("sequential output")


def image():
    out = Pipe()
    with zipfile.ZipFile(out, "w") as archive:
        for name, data, kind in [
            ("site/", b"", zipfile.ZIP_STORED),
            ("site/hello.txt", b"hello\n", zipfile.ZIP_STORED),
            ("site/notes.txt", b"book" * 4097, zipfile.ZIP_DEFLATED),
        ]:
            item = zipfile.ZipInfo(name, (2024, 8, 25, 14, 5, 12))
            item.create_system = 3
            item.external_attr = (0o40755 if name.endswith("/") else 0o100644) << 16
            archive.writestr(item, data, compress_type=kind)
        archive.comment = b"end of fixture"
    return out.getvalue()


if __name__ == "__main__":
    dest = Path(__file__).resolve().parent
    wire = image()
    (dest / "stream.zip").write_bytes(wire)
    (dest / "changed.zip").write_bytes(wire.replace(b"hello\n", b"Hello\n"))

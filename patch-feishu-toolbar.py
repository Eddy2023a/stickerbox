"""Build a local messenger.asar with the StickerBox chat-toolbar link."""
import hashlib
import json
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

archive, destination = map(Path, sys.argv[1:3])
key = Path(sys.argv[3]).read_bytes().strip()
if len(key) != 64 or any(character not in b"0123456789abcdef" for character in key):
    raise SystemExit("Invalid local shortcut key.")
script = Path(__file__).with_name("feishu-toolbar.js").read_bytes().replace(b"__STICKERBOX_SHORTCUT_KEY__", key)
data = archive.read_bytes()
_, header_size, _, json_size = struct.unpack_from("<4I", data)
header = json.loads(data[16:16 + json_size])
payload = memoryview(data)[8 + header_size:]
entries = header["files"]["common"]["files"]
bundle = entries["f6455b0c3e.js"]

def content(entry):
    offset = int(entry["offset"])
    return payload[offset:offset + entry["size"]]

original = bytes(content(bundle))
if b"local-stickerbox-shortcut" in original:
    raise SystemExit("The StickerBox shortcut is already present.")
anchor = b"j.k.registerSome([{type:n.Y.FORMAT,module:c.t},{type:n.Y.BURNTIME,module:D},{type:n.Y.EMOJI,module:d}"
if original.count(anchor) != 1:
    raise SystemExit("Cannot uniquely identify this version's chat toolbar.")
replacement = original.replace(anchor, script + b"\n" + anchor.replace(b"module:c.t", b"module:stickerBoxFormatModule"), 1)
with tempfile.TemporaryDirectory() as directory:
    check = Path(directory) / "chat.mjs"
    check.write_bytes(replacement)
    subprocess.run(["node", "--check", str(check)], check=True)

def packed_entries(files):
    for entry in files.values():
        if "offset" in entry:
            yield entry
        if "files" in entry:
            yield from packed_entries(entry["files"])

blocks = []
offset = 0
for entry in sorted(packed_entries(header["files"]), key=lambda entry: int(entry["offset"])):
    block = content(entry)
    if entry is bundle:
        block = replacement
        block_size = entry["integrity"]["blockSize"]
        entry["integrity"].update(
            hash=hashlib.sha256(block).hexdigest(),
            blocks=[hashlib.sha256(block[i:i + block_size]).hexdigest()
                    for i in range(0, len(block), block_size)],
        )
    entry.update(offset=str(offset), size=len(block))
    blocks.append(block)
    offset += len(block)

encoded = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode()
padded = (len(encoded) + 3) & ~3
with destination.open("xb") as output:
    output.write(struct.pack("<4I", 4, padded + 8, padded + 4, len(encoded)))
    output.write(encoded)
    output.write(bytes(padded - len(encoded)))
    for block in blocks:
        output.write(block)

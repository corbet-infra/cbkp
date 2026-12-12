# The dedup tag of one off-site item: HMAC-SHA256 under the machine-held dedup key of
#   "corbet-offsite-v2" 0x00 <item name> 0x00 <the item's plaintext bytes>
# printed as 64 hex digits. The key is read from a file (never an argument: argv is world-readable in /proc); the plaintext is
# streamed. Usage: python3 -I tag.py KEYFILE ITEM PLAINTEXT_FILE
import hashlib
import hmac
import sys

key_file, item, plain = sys.argv[1:4]
with open(key_file, "rb") as fh:
    key = fh.read()
if len(key) != 32:
    sys.exit("tag.py: the dedup key must be exactly 32 bytes")
mac = hmac.new(key, b"corbet-offsite-v2\0" + item.encode() + b"\0", hashlib.sha256)
with open(plain, "rb") as fh:
    for block in iter(lambda: fh.read(1 << 20), b""):
        mac.update(block)
print(mac.hexdigest())

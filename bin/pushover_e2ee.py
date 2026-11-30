#!/usr/bin/python3
"""Sends a Pushover notification, end-to-end encrypted.

Pushover's scheme (https://pushover.net/api#e2ee): each of message, title,
url and url_title is encrypted on its own, and the request says encrypted=1.

  1. gzip the plaintext;
  2. a random 16-byte IV;
  3. AES-256-CBC with PKCS7 padding, the 256-bit key and the IV;
  4. HMAC-SHA256 over IV + ciphertext, with the same key;
  5. base64 of IV + ciphertext + HMAC.

The key is the 64-hex-character key entered in the Pushover apps. Other
parameters, such as priority, are not encrypted.

infra-run imports this; by hand, with the settings in
~/.config/infra/notify.json (roles/control writes it from the vault):

  pushover_e2ee.py --title "Test" "Hello from Pi"
"""

import argparse
import base64
import gzip
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

# PUSHOVER_API_URL replaces it in tests.
API_URL = os.environ.get("PUSHOVER_API_URL", "https://api.pushover.net/1/messages.json")
ENCRYPTED_FIELDS = ("message", "title", "url", "url_title")


def parse_key(hex_key):
    key = bytes.fromhex(hex_key.strip())
    if len(key) != 32:
        raise ValueError("the E2EE key must be 64 hex characters (256 bits)")
    return key


def encrypt_field(key, text):
    """Encrypts one field as Pushover's apps expect it."""
    # Imported here so that the rest (and infra-run) works without it.
    from cryptography.hazmat.primitives import hashes, hmac, padding
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

    data = gzip.compress(text.encode("utf-8"), compresslevel=9, mtime=0)
    iv = os.urandom(16)
    padder = padding.PKCS7(128).padder()
    padded = padder.update(data) + padder.finalize()
    encryptor = Cipher(algorithms.AES(key), modes.CBC(iv)).encryptor()
    ciphertext = encryptor.update(padded) + encryptor.finalize()
    mac = hmac.HMAC(key, hashes.SHA256())
    mac.update(iv + ciphertext)
    return base64.b64encode(iv + ciphertext + mac.finalize()).decode("ascii")


def decrypt_field(key, value):
    """The reverse of encrypt_field (for tests): checks the HMAC first."""
    from cryptography.hazmat.primitives import hashes, hmac, padding
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

    raw = base64.b64decode(value)
    iv, ciphertext, tag = raw[:16], raw[16:-32], raw[-32:]
    mac = hmac.HMAC(key, hashes.SHA256())
    mac.update(iv + ciphertext)
    mac.verify(tag)
    decryptor = Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()
    padded = decryptor.update(ciphertext) + decryptor.finalize()
    unpadder = padding.PKCS7(128).unpadder()
    return gzip.decompress(unpadder.update(padded) + unpadder.finalize()).decode("utf-8")


def build_request(settings, message, title=None, url=None, url_title=None, priority=0):
    """The form fields of one notification, encrypted fields encrypted."""
    key = parse_key(settings["e2ee_key"])
    fields = {"message": message, "title": title, "url": url, "url_title": url_title}
    form = {"token": settings["token"], "user": settings["user"], "encrypted": "1", "priority": str(priority)}
    for name in ENCRYPTED_FIELDS:
        if fields[name]:
            form[name] = encrypt_field(key, fields[name])
    return form


def send(settings, message, title=None, url=None, url_title=None, priority=0, attempts=3, timeout=30):
    """Sends one notification. Raises after the last failed attempt."""
    body = urllib.parse.urlencode(build_request(settings, message, title, url, url_title, priority)).encode()
    last_error = None
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(urllib.request.Request(API_URL, data=body), timeout=timeout) as response:
                reply = json.load(response)
            if reply.get("status") == 1:
                return reply
            last_error = RuntimeError(f"Pushover refused the message: {reply.get('errors')}")
        except urllib.error.HTTPError as error:
            # 4xx is a bad request or credentials: retrying will not help.
            detail = error.read().decode("utf-8", "replace")[:300]
            if 400 <= error.code < 500:
                raise RuntimeError(f"Pushover refused the message ({error.code}): {detail}") from None
            last_error = RuntimeError(f"Pushover answered {error.code}: {detail}")
        except (urllib.error.URLError, OSError) as error:
            last_error = error
        if attempt + 1 < attempts:
            time.sleep(5 * (attempt + 1))
    raise RuntimeError(f"could not send to Pushover: {last_error}")


def load_settings(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)["pushover"]


def main():
    parser = argparse.ArgumentParser(description="Send an end-to-end encrypted Pushover notification.")
    parser.add_argument("message")
    parser.add_argument("--title")
    parser.add_argument("--url")
    parser.add_argument("--url-title")
    parser.add_argument("--priority", type=int, default=0, choices=range(-2, 2))
    parser.add_argument(
        "--config",
        default=os.environ.get("INFRA_CONFIG_DIR", str(Path.home() / ".config/infra")) + "/notify.json",
        help="JSON with a pushover object: token, user, e2ee_key (default: %(default)s)",
    )
    args = parser.parse_args()
    try:
        send(load_settings(args.config), args.message, args.title, args.url, args.url_title, args.priority)
    except (OSError, KeyError, ValueError, RuntimeError) as error:
        print(f"pushover_e2ee: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

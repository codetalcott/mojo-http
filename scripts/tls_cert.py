#!/usr/bin/env python3
"""Make a throwaway certificate and key for the TLS tests and smokes.

    python3 scripts/tls_cert.py KIND DIR

writes DIR/cert.pem and DIR/key.pem and prints DIR. KIND is one of:

  valid     self-signed for localhost and 127.0.0.1, valid for two days
  expired   valid 2020-01-01 to 2020-01-02 (the refusal's arm)
  future    valid from 2099-01-01 (the not-yet-valid refusal's arm)
  mismatch  a valid certificate beside a key that is not its own
  encrypted a valid certificate beside its own key, encrypted with the
            passphrase `m0-test` (the refusal that must not ask for it)
  small     valid, but on a 512-bit RSA key, which every OpenSSL security
            level above 0 refuses (the key-size refusal's arm)

Uses the `openssl` command on PATH (`$OPENSSL` names another): OpenSSL 3
and 4 and macOS's LibreSSL all make these. The dated kinds go through
`openssl ca -selfsign`, because `req -days` takes no date in the past:
OpenSSL 3 refuses a negative count, and LibreSSL ignores it and writes a
certificate valid for thirty days.

Nothing here is a secret: each key is made for one run and thrown away
with its directory.
"""

import os
import subprocess
import sys
from pathlib import Path

CONFIG = """\
[ ca ]
default_ca = m0
[ m0 ]
database = db/index.txt
serial = db/serial
new_certs_dir = db
default_md = sha256
policy = any
copy_extensions = none
[ any ]
commonName = supplied
[ req ]
distinguished_name = dn
prompt = no
[ dn ]
CN = localhost
[ ext ]
subjectAltName = DNS:localhost, IP:127.0.0.1
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
"""

DATES = {
    "expired": ("20200101000000Z", "20200102000000Z"),
    "future": ("20990101000000Z", "20990102000000Z"),
}


def _openssl(d: Path, *args: str) -> None:
    exe = os.environ.get("OPENSSL", "openssl")
    p = subprocess.run([exe, *args], cwd=d, capture_output=True, text=True)
    if p.returncode != 0:
        sys.exit(f"tls_cert: {exe} {' '.join(args)} failed:\n{p.stdout}{p.stderr}")


def make(kind: str, d: Path) -> None:
    d.mkdir(parents=True, exist_ok=True)
    (d / "m0-cert.cnf").write_text(CONFIG)
    if kind in ("valid", "mismatch", "encrypted", "small"):
        bits = "512" if kind == "small" else "2048"
        _openssl(d, "req", "-x509", "-newkey", "rsa:" + bits, "-nodes",
                 "-config", "m0-cert.cnf", "-extensions", "ext", "-days", "2",
                 "-keyout", "key.pem", "-out", "cert.pem")
        if kind == "mismatch":
            _openssl(d, "genrsa", "-out", "key.pem", "2048")
        elif kind == "encrypted":
            _openssl(d, "pkey", "-in", "key.pem", "-aes256",
                     "-passout", "pass:m0-test", "-out", "key-encrypted.pem")
            (d / "key-encrypted.pem").replace(d / "key.pem")
    elif kind in DATES:
        start, end = DATES[kind]
        db = d / "db"
        db.mkdir(exist_ok=True)
        (db / "index.txt").write_text("")
        (db / "serial").write_text("01\n")
        _openssl(d, "req", "-new", "-newkey", "rsa:2048", "-nodes",
                 "-config", "m0-cert.cnf", "-keyout", "key.pem", "-out", "req.pem")
        _openssl(d, "ca", "-batch", "-config", "m0-cert.cnf", "-selfsign",
                 "-keyfile", "key.pem", "-in", "req.pem", "-out", "cert.pem",
                 "-startdate", start, "-enddate", end)
    else:
        sys.exit(f"tls_cert: unknown kind {kind!r}: valid, expired, future, mismatch,"
                 " encrypted or small")


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        sys.exit("usage: tls_cert.py valid|expired|future|mismatch|encrypted|small DIR")
    make(argv[1], Path(argv[2]))
    print(argv[2])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

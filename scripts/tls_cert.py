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
  small-ca  a chain: a valid certificate, then its CA's, on a 512-bit key
            (the CA's key-size refusal's arm)
  sha1      a valid certificate its CA signed with SHA-1, which an OpenSSL
            that asks refuses at every level above 0 (the digest refusal's
            arm; 3.5.8, 3.6.4, 4.0.2 and later do not ask)
  sha1-ca   a chain: a valid certificate, then its CA's, signed with SHA-1
            by a root left out of the file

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
[ ca_ext ]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign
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


def _named(d: Path, cn: str) -> str:
    """The configuration with `cn` as the subject. In the file and not by
    `-subj`, which LibreSSL ignores under `prompt = no`: every certificate
    was then `localhost`, its issuer too, and OpenSSL does not ask the
    digest of one that looks self-signed."""
    (d / "m0-named.cnf").write_text(CONFIG.replace("CN = localhost", "CN = " + cn))
    return "m0-named.cnf"


def _root(d: Path, bits: str) -> None:
    """A self-signed CA: DIR/root.pem and DIR/root-key.pem."""
    _openssl(d, "req", "-x509", "-newkey", "rsa:" + bits, "-nodes", "-sha256",
             "-config", _named(d, "m0 test root"),
             "-extensions", "ca_ext", "-days", "2",
             "-keyout", "root-key.pem", "-out", "root.pem")


def _issue(d: Path, cn: str, ext: str, digest: str, issuer: tuple[str, str],
           key: str, out: str) -> None:
    """A certificate on a new 2048-bit key, signed by `issuer` (its
    certificate and key) with `digest`."""
    _openssl(d, "req", "-new", "-newkey", "rsa:2048", "-nodes",
             "-config", _named(d, cn), "-keyout", key, "-out", "req.pem")
    _openssl(d, "x509", "-req", "-in", "req.pem", "-CA", issuer[0],
             "-CAkey", issuer[1], "-set_serial", "2", "-days", "2", "-" + digest,
             "-extfile", "m0-cert.cnf", "-extensions", ext, "-out", out)


def _chained(kind: str, d: Path) -> None:
    root = ("root.pem", "root-key.pem")
    _root(d, "512" if kind == "small-ca" else "2048")
    if kind == "sha1":
        _issue(d, "localhost", "ext", "sha1", root, "key.pem", "cert.pem")
        return
    ca = root
    if kind == "sha1-ca":
        ca = ("ca.pem", "ca-key.pem")
        _issue(d, "m0 test CA", "ca_ext", "sha1", root, ca[1], ca[0])
    _issue(d, "localhost", "ext", "sha256", ca, "key.pem", "leaf.pem")
    (d / "cert.pem").write_text((d / "leaf.pem").read_text() + (d / ca[0]).read_text())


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
    elif kind in ("small-ca", "sha1", "sha1-ca"):
        _chained(kind, d)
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
                 " encrypted, small, small-ca, sha1 or sha1-ca")


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        sys.exit("usage: tls_cert.py valid|expired|future|mismatch|encrypted|small|"
                 "small-ca|sha1|sha1-ca DIR")
    make(argv[1], Path(argv[2]))
    print(argv[2])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

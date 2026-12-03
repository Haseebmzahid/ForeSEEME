"""Create or validate the per-workstation TLS identity for the USB evaluation."""

import argparse
import ipaddress
import json
import ssl
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import HTTPSHandler, ProxyHandler, Request, build_opener

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID


def prepare(directory: Path) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    private_key = directory / "key.pem"
    certificate = directory / "cert.pem"
    loopback = ipaddress.ip_address("127.0.0.1")
    now = datetime.now(timezone.utc)
    if not private_key.exists() and not certificate.exists():
        key = ec.generate_private_key(ec.SECP256R1())
        subject = x509.Name([
            x509.NameAttribute(NameOID.COMMON_NAME, "ForeSeeMe USB evaluation"),
        ])
        leaf = (
            x509.CertificateBuilder()
            .subject_name(subject)
            .issuer_name(subject)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(minutes=5))
            .not_valid_after(now + timedelta(days=365))
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(loopback)]), critical=False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .sign(key, hashes.SHA256())
        )
        with private_key.open("xb") as output:
            output.write(key.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            ))
        with certificate.open("xb") as output:
            output.write(leaf.public_bytes(serialization.Encoding.PEM))
    elif not private_key.is_file() or not certificate.is_file():
        raise SystemExit("Incomplete USB TLS identity. Recover the original pair before proceeding.")

    leaf = x509.load_pem_x509_certificate(certificate.read_bytes())
    subject_alts = leaf.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
    if subject_alts.get_values_for_type(x509.IPAddress) != [loopback]:
        raise SystemExit("USB TLS certificate does not match the loopback address.")
    if not leaf.not_valid_before_utc <= now < leaf.not_valid_after_utc:
        raise SystemExit("USB TLS certificate is outside its validity period.")
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(certificate, private_key)


def check(directory: Path) -> None:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.load_verify_locations(directory / "cert.pem")
    opener = build_opener(ProxyHandler({}), HTTPSHandler(context=context))
    origin = "https://127.0.0.1:8766"
    try:
        with opener.open(f"{origin}/healthz", timeout=5) as response:
            if response.status != 200 or json.load(response) != {"status": "ok"}:
                raise SystemExit("Unexpected USB API health response.")
    except URLError as error:
        if isinstance(error.reason, ConnectionRefusedError):
            raise SystemExit(
                "The USB API is not listening. Start the launcher in another window "
                "and wait for Uvicorn to report that it is running on port 8766."
            ) from None
        raise SystemExit("Could not verify the USB HTTPS health endpoint.") from None
    for path in ("admin/session/bind", "passkeys/status"):
        try:
            with opener.open(Request(f"{origin}/v1/{path}", method="POST"), timeout=5):
                raise SystemExit("An unauthenticated USB admin request was accepted.")
        except HTTPError as error:
            if error.code != 401 or json.load(error).get("detail") != {"code": "token_required"}:
                raise SystemExit("Unexpected response to an unauthenticated USB admin request.")
    print("Pinned USB HTTPS health passed. Unauthenticated admin requests were denied.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    (check if args.check else prepare)(args.directory)

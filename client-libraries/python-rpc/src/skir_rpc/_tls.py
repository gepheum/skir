import os
import ssl
import tempfile
from dataclasses import dataclass


@dataclass(frozen=True)
class TlsServerOptions:
    """TLS / mTLS configuration for `RpcServer`."""

    cert: str | bytes
    """PEM-encoded server certificate chain (file path or PEM bytes/str)."""

    key: str | bytes
    """PEM-encoded server private key (file path or PEM bytes/str)."""

    ca: str | bytes | None = None
    """Optional PEM-encoded CA bundle for verifying client certificates (mTLS)."""

    require_client_cert: bool = False
    """When `True`, requires and verifies a client TLS certificate (mutual TLS)."""


@dataclass(frozen=True)
class TlsClientOptions:
    """TLS / mTLS configuration for `StreamingRpcClient`."""

    ca: str | bytes | None = None
    """Optional PEM-encoded CA bundle used to verify the server's certificate."""

    cert: str | bytes | None = None
    """Optional PEM-encoded client certificate for mutual TLS (mTLS)."""

    key: str | bytes | None = None
    """Optional PEM-encoded client private key for mutual TLS (mTLS)."""

    server_name_override: str | None = None
    """Optional SNI / hostname verification override."""

    insecure_skip_verify: bool = False
    """Disable server certificate verification (for local testing only)."""


def build_server_ssl_context(tls: TlsServerOptions) -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_alpn_protocols(["h2", "http/1.1"])

    _load_cert_chain_pem_or_path(ctx, tls.cert, tls.key)

    if tls.ca is not None:
        _load_ca_pem_or_path(ctx, tls.ca)

    if tls.require_client_cert:
        ctx.verify_mode = ssl.CERT_REQUIRED
    elif tls.ca is not None:
        ctx.verify_mode = ssl.CERT_OPTIONAL

    return ctx


def build_client_ssl_context(tls: TlsClientOptions | None) -> ssl.SSLContext:
    ctx = ssl.create_default_context(ssl.Purpose.SERVER_AUTH)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_alpn_protocols(["h2"])

    if tls is not None:
        if tls.insecure_skip_verify:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        elif tls.ca is not None:
            _load_ca_pem_or_path(ctx, tls.ca)

        if tls.cert is not None:
            _load_cert_chain_pem_or_path(ctx, tls.cert, tls.key)

    return ctx


def _is_pem_data(val: str | bytes) -> bool:
    if isinstance(val, bytes):
        return b"-----BEGIN " in val
    return "-----BEGIN " in val


def _load_ca_pem_or_path(ctx: ssl.SSLContext, ca: str | bytes) -> None:
    if _is_pem_data(ca):
        cadata = ca.decode("ascii") if isinstance(ca, bytes) else ca
        ctx.load_verify_locations(cadata=cadata)
    else:
        path = ca.decode("utf-8") if isinstance(ca, bytes) else ca
        ctx.load_verify_locations(cafile=path)


def _load_cert_chain_pem_or_path(
    ctx: ssl.SSLContext,
    cert: str | bytes,
    key: str | bytes | None,
) -> None:
    if not _is_pem_data(cert) and (key is None or not _is_pem_data(key)):
        cert_path = cert.decode("utf-8") if isinstance(cert, bytes) else cert
        key_path = key.decode("utf-8") if isinstance(key, bytes) else key
        ctx.load_cert_chain(certfile=cert_path, keyfile=key_path)
        return

    cert_bytes = cert if isinstance(cert, bytes) else cert.encode("utf-8")
    key_bytes = (
        (key if isinstance(key, bytes) else key.encode("utf-8"))
        if key is not None
        else b""
    )
    with tempfile.NamedTemporaryFile(mode="wb", delete=False) as tmp:
        tmp_path = tmp.name
        tmp.write(cert_bytes)
        if not cert_bytes.endswith(b"\n"):
            tmp.write(b"\n")
        if key_bytes:
            tmp.write(key_bytes)
            if not key_bytes.endswith(b"\n"):
                tmp.write(b"\n")
    try:
        ctx.load_cert_chain(certfile=tmp_path)
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

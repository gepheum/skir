#define CAML_NAME_SPACE
#include <caml/mlvalues.h>
#include <caml/memory.h>
#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/threads.h>

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <zlib.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <openssl/pem.h>
#include <openssl/bio.h>

/* ============================================================================
   zlib compression / decompression (gzip & deflate with bomb protection)
   ============================================================================ */

CAMLprim value skir_zlib_compress(value v_input, value v_wbits) {
  CAMLparam2(v_input, v_wbits);
  CAMLlocal1(v_out);

  size_t in_len = caml_string_length(v_input);
  int wbits = Int_val(v_wbits);

  unsigned char *in_copy = NULL;
  if (in_len > 0) {
    in_copy = (unsigned char *)malloc(in_len);
    if (!in_copy) caml_failwith("skir_zlib_compress: out of memory");
    memcpy(in_copy, String_val(v_input), in_len);
  }

  caml_release_runtime_system();

  z_stream zs;
  memset(&zs, 0, sizeof(zs));
  int rc = deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, wbits, 8, Z_DEFAULT_STRATEGY);
  if (rc != Z_OK) {
    free(in_copy);
    caml_acquire_runtime_system();
    caml_failwith("skir_zlib_compress: deflateInit2 failed");
  }

  size_t cap = deflateBound(&zs, (uLong)in_len) + 64;
  unsigned char *out_buf = (unsigned char *)malloc(cap);
  if (!out_buf) {
    deflateEnd(&zs);
    free(in_copy);
    caml_acquire_runtime_system();
    caml_failwith("skir_zlib_compress: out of memory");
  }

  zs.next_in = in_copy;
  zs.avail_in = (uInt)in_len;
  zs.next_out = out_buf;
  zs.avail_out = (uInt)cap;

  rc = deflate(&zs, Z_FINISH);
  size_t out_len = zs.total_out;
  deflateEnd(&zs);
  free(in_copy);

  caml_acquire_runtime_system();

  if (rc != Z_STREAM_END) {
    free(out_buf);
    caml_failwith("skir_zlib_compress: deflate failed");
  }

  v_out = caml_alloc_initialized_string(out_len, (const char *)out_buf);
  free(out_buf);
  CAMLreturn(v_out);
}

CAMLprim value skir_zlib_decompress(value v_input, value v_wbits, value v_max_bytes) {
  CAMLparam3(v_input, v_wbits, v_max_bytes);
  CAMLlocal1(v_out);

  size_t in_len = caml_string_length(v_input);
  int wbits = Int_val(v_wbits);
  size_t max_bytes = (size_t)Long_val(v_max_bytes);

  unsigned char *in_copy = NULL;
  if (in_len > 0) {
    in_copy = (unsigned char *)malloc(in_len);
    if (!in_copy) caml_failwith("skir_zlib_decompress: out of memory");
    memcpy(in_copy, String_val(v_input), in_len);
  }

  caml_release_runtime_system();

  z_stream zs;
  memset(&zs, 0, sizeof(zs));
  int rc = inflateInit2(&zs, wbits);
  if (rc != Z_OK) {
    free(in_copy);
    caml_acquire_runtime_system();
    caml_failwith("DECOMPRESS_ERROR: inflateInit2 failed");
  }

  zs.next_in = in_copy;
  zs.avail_in = (uInt)in_len;

  size_t cap = in_len < 1024 ? 1024 : (in_len * 2);
  if (cap > max_bytes + 1) cap = max_bytes + 1;
  if (cap < 64) cap = 64;

  unsigned char *out_buf = (unsigned char *)malloc(cap);
  if (!out_buf) {
    inflateEnd(&zs);
    free(in_copy);
    caml_acquire_runtime_system();
    caml_failwith("skir_zlib_decompress: out of memory");
  }

  size_t total = 0;
  int limit_exceeded = 0;

  while (1) {
    if (total >= cap) {
      size_t new_cap = cap * 2;
      if (new_cap > max_bytes + 1) new_cap = max_bytes + 1;
      if (new_cap <= cap) {
        limit_exceeded = 1;
        break;
      }
      unsigned char *tmp = (unsigned char *)realloc(out_buf, new_cap);
      if (!tmp) {
        inflateEnd(&zs);
        free(out_buf);
        free(in_copy);
        caml_acquire_runtime_system();
        caml_failwith("skir_zlib_decompress: out of memory");
      }
      out_buf = tmp;
      cap = new_cap;
    }

    zs.next_out = out_buf + total;
    zs.avail_out = (uInt)(cap - total);

    rc = inflate(&zs, Z_NO_FLUSH);
    total = zs.total_out;

    if (total > max_bytes) {
      limit_exceeded = 1;
      break;
    }
    if (rc == Z_STREAM_END) {
      break;
    }
    if (rc != Z_OK) {
      break;
    }
    if (zs.avail_in == 0 && zs.avail_out > 0) {
      rc = Z_BUF_ERROR;
      break;
    }
  }

  inflateEnd(&zs);
  free(in_copy);

  caml_acquire_runtime_system();

  if (limit_exceeded) {
    free(out_buf);
    caml_failwith("LIMIT_EXCEEDED");
  }
  if (rc != Z_STREAM_END) {
    free(out_buf);
    caml_failwith("DECOMPRESS_ERROR");
  }

  v_out = caml_alloc_initialized_string(total, (const char *)out_buf);
  free(out_buf);
  CAMLreturn(v_out);
}

/* ============================================================================
   TCP MSG_PEEK helper for h2c "PRI " prior-knowledge detection
   ============================================================================ */

CAMLprim value skir_tcp_peek4(value v_fd) {
  CAMLparam1(v_fd);
  CAMLlocal1(v_out);
  int fd = Int_val(v_fd);
  char buf[4];
  ssize_t n = 0;

  caml_release_runtime_system();
  /* Peek up to 4 bytes without consuming them from the socket buffer. */
  do {
    n = recv(fd, buf, 4, MSG_PEEK);
  } while (n < 0 && errno == EINTR);
  caml_acquire_runtime_system();

  if (n <= 0) {
    v_out = caml_alloc_string(0);
  } else {
    v_out = caml_alloc_initialized_string((size_t)n, buf);
  }
  CAMLreturn(v_out);
}

/* ============================================================================
   OpenSSL TLS / mTLS + ALPN bindings
   ============================================================================ */

#define Ssl_ctx_val(v) (*((SSL_CTX **)Data_custom_val(v)))
#define Ssl_val(v) (*((SSL **)Data_custom_val(v)))

static void finalize_ssl_ctx(value v) {
  SSL_CTX *ctx = Ssl_ctx_val(v);
  if (ctx) {
    SSL_CTX_free(ctx);
    Ssl_ctx_val(v) = NULL;
  }
}

static struct custom_operations ssl_ctx_ops = {
  "skir_rpc.ssl_ctx",
  finalize_ssl_ctx,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

static void finalize_ssl(value v) {
  SSL *ssl = Ssl_val(v);
  if (ssl) {
    SSL_free(ssl);
    Ssl_val(v) = NULL;
  }
}

static struct custom_operations ssl_ops = {
  "skir_rpc.ssl",
  finalize_ssl,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

static void fail_openssl(const char *prefix) {
  unsigned long err = ERR_get_error();
  char err_buf[256];
  if (err != 0) {
    ERR_error_string_n(err, err_buf, sizeof(err_buf));
  } else {
    snprintf(err_buf, sizeof(err_buf), "unknown OpenSSL error (errno=%d)", errno);
  }
  char full[384];
  snprintf(full, sizeof(full), "%s: %s", prefix, err_buf);
  caml_failwith(full);
}

static int is_pem_string(const char *s, size_t len) {
  return len >= 10 && strstr(s, "-----BEGIN") != NULL;
}

static int load_cert_chain_mem(SSL_CTX *ctx, const char *pem, size_t len) {
  BIO *bio = BIO_new_mem_buf(pem, (int)len);
  if (!bio) return 0;
  X509 *cert = PEM_read_bio_X509_AUX(bio, NULL, NULL, NULL);
  if (!cert) {
    BIO_free(bio);
    return 0;
  }
  int ok = SSL_CTX_use_certificate(ctx, cert);
  X509_free(cert);
  if (!ok) {
    BIO_free(bio);
    return 0;
  }
  X509 *ca = NULL;
  while ((ca = PEM_read_bio_X509(bio, NULL, NULL, NULL)) != NULL) {
    if (!SSL_CTX_add_extra_chain_cert(ctx, ca)) {
      X509_free(ca);
      BIO_free(bio);
      return 0;
    }
  }
  ERR_clear_error();
  BIO_free(bio);
  return 1;
}

static int load_private_key_mem(SSL_CTX *ctx, const char *pem, size_t len) {
  BIO *bio = BIO_new_mem_buf(pem, (int)len);
  if (!bio) return 0;
  EVP_PKEY *pkey = PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL);
  BIO_free(bio);
  if (!pkey) return 0;
  int ok = SSL_CTX_use_PrivateKey(ctx, pkey);
  EVP_PKEY_free(pkey);
  return ok;
}

static int load_ca_certs_mem(SSL_CTX *ctx, const char *pem, size_t len) {
  BIO *bio = BIO_new_mem_buf(pem, (int)len);
  if (!bio) return 0;
  X509_STORE *store = SSL_CTX_get_cert_store(ctx);
  if (!store) {
    BIO_free(bio);
    return 0;
  }
  int count = 0;
  X509 *cert = NULL;
  while ((cert = PEM_read_bio_X509(bio, NULL, NULL, NULL)) != NULL) {
    X509_STORE_add_cert(store, cert);
    X509_free(cert);
    count++;
  }
  ERR_clear_error();
  BIO_free(bio);
  return count > 0;
}

static int alpn_select_cb(
    SSL *ssl,
    const unsigned char **out,
    unsigned char *outlen,
    const unsigned char *in,
    unsigned int inlen,
    void *arg) {
  (void)ssl;
  (void)arg;
  /* Prefer "h2", fallback to "http/1.1" */
  static const unsigned char server_protos[] = "\x02h2\x08http/1.1";
  if (SSL_select_next_proto(
          (unsigned char **)out, outlen,
          server_protos, sizeof(server_protos) - 1,
          in, inlen) == OPENSSL_NPN_NEGOTIATED) {
    return SSL_TLSEXT_ERR_OK;
  }
  return SSL_TLSEXT_ERR_NOACK;
}

CAMLprim value skir_tls_server_ctx_create(
    value v_cert, value v_key, value v_ca_opt, value v_require_client_cert) {
  CAMLparam4(v_cert, v_key, v_ca_opt, v_require_client_cert);
  CAMLlocal1(v_ctx);

  SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
  if (!ctx) fail_openssl("SSL_CTX_new");

  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);

  const char *cert_s = String_val(v_cert);
  size_t cert_len = caml_string_length(v_cert);
  int cert_ok = is_pem_string(cert_s, cert_len)
      ? load_cert_chain_mem(ctx, cert_s, cert_len)
      : (SSL_CTX_use_certificate_chain_file(ctx, cert_s) == 1);
  if (!cert_ok) {
    SSL_CTX_free(ctx);
    fail_openssl("load server certificate");
  }

  const char *key_s = String_val(v_key);
  size_t key_len = caml_string_length(v_key);
  int key_ok = is_pem_string(key_s, key_len)
      ? load_private_key_mem(ctx, key_s, key_len)
      : (SSL_CTX_use_PrivateKey_file(ctx, key_s, SSL_FILETYPE_PEM) == 1);
  if (!key_ok) {
    SSL_CTX_free(ctx);
    fail_openssl("load server private key");
  }

  if (Is_block(v_ca_opt)) {
    value v_ca = Field(v_ca_opt, 0);
    const char *ca_s = String_val(v_ca);
    size_t ca_len = caml_string_length(v_ca);
    int ca_ok = is_pem_string(ca_s, ca_len)
        ? load_ca_certs_mem(ctx, ca_s, ca_len)
        : (SSL_CTX_load_verify_locations(ctx, ca_s, NULL) == 1);
    if (!ca_ok) {
      SSL_CTX_free(ctx);
      fail_openssl("load server CA");
    }
  }

  if (Bool_val(v_require_client_cert)) {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);
  } else {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
  }

  SSL_CTX_set_alpn_select_cb(ctx, alpn_select_cb, NULL);

  v_ctx = caml_alloc_custom(&ssl_ctx_ops, sizeof(SSL_CTX *), 0, 1);
  Ssl_ctx_val(v_ctx) = ctx;
  CAMLreturn(v_ctx);
}

CAMLprim value skir_tls_client_ctx_create(
    value v_ca_opt, value v_cert_opt, value v_key_opt, value v_insecure) {
  CAMLparam4(v_ca_opt, v_cert_opt, v_key_opt, v_insecure);
  CAMLlocal1(v_ctx);

  SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
  if (!ctx) fail_openssl("SSL_CTX_new");

  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);

  if (Is_block(v_ca_opt)) {
    value v_ca = Field(v_ca_opt, 0);
    const char *ca_s = String_val(v_ca);
    size_t ca_len = caml_string_length(v_ca);
    int ca_ok = is_pem_string(ca_s, ca_len)
        ? load_ca_certs_mem(ctx, ca_s, ca_len)
        : (SSL_CTX_load_verify_locations(ctx, ca_s, NULL) == 1);
    if (!ca_ok) {
      SSL_CTX_free(ctx);
      fail_openssl("load client CA");
    }
  } else {
    SSL_CTX_set_default_verify_paths(ctx);
  }

  if (Is_block(v_cert_opt) && Is_block(v_key_opt)) {
    value v_cert = Field(v_cert_opt, 0);
    value v_key = Field(v_key_opt, 0);
    const char *cert_s = String_val(v_cert);
    size_t cert_len = caml_string_length(v_cert);
    int cert_ok = is_pem_string(cert_s, cert_len)
        ? load_cert_chain_mem(ctx, cert_s, cert_len)
        : (SSL_CTX_use_certificate_chain_file(ctx, cert_s) == 1);
    if (!cert_ok) {
      SSL_CTX_free(ctx);
      fail_openssl("load client certificate");
    }
    const char *key_s = String_val(v_key);
    size_t key_len = caml_string_length(v_key);
    int key_ok = is_pem_string(key_s, key_len)
        ? load_private_key_mem(ctx, key_s, key_len)
        : (SSL_CTX_use_PrivateKey_file(ctx, key_s, SSL_FILETYPE_PEM) == 1);
    if (!key_ok) {
      SSL_CTX_free(ctx);
      fail_openssl("load client private key");
    }
  }

  if (Bool_val(v_insecure)) {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
  } else {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
  }

  static const unsigned char client_protos[] = "\x02h2";
  SSL_CTX_set_alpn_protos(ctx, client_protos, sizeof(client_protos) - 1);

  v_ctx = caml_alloc_custom(&ssl_ctx_ops, sizeof(SSL_CTX *), 0, 1);
  Ssl_ctx_val(v_ctx) = ctx;
  CAMLreturn(v_ctx);
}

CAMLprim value skir_tls_accept(value v_ctx, value v_fd) {
  CAMLparam2(v_ctx, v_fd);
  CAMLlocal1(v_ssl);

  SSL_CTX *ctx = Ssl_ctx_val(v_ctx);
  int fd = Int_val(v_fd);
  SSL *ssl = SSL_new(ctx);
  if (!ssl) fail_openssl("SSL_new");
  SSL_set_fd(ssl, fd);

  caml_release_runtime_system();
  int rc = SSL_accept(ssl);
  caml_acquire_runtime_system();

  if (rc != 1) {
    SSL_free(ssl);
    fail_openssl("SSL_accept");
  }

  v_ssl = caml_alloc_custom(&ssl_ops, sizeof(SSL *), 0, 1);
  Ssl_val(v_ssl) = ssl;
  CAMLreturn(v_ssl);
}

CAMLprim value skir_tls_connect(value v_ctx, value v_fd, value v_sni, value v_verify_host) {
  CAMLparam4(v_ctx, v_fd, v_sni, v_verify_host);
  CAMLlocal1(v_ssl);

  SSL_CTX *ctx = Ssl_ctx_val(v_ctx);
  int fd = Int_val(v_fd);
  const char *sni = String_val(v_sni);
  int verify_host = Bool_val(v_verify_host);

  SSL *ssl = SSL_new(ctx);
  if (!ssl) fail_openssl("SSL_new");
  SSL_set_fd(ssl, fd);
  if (sni[0] != '\0') {
    SSL_set_tlsext_host_name(ssl, sni);
    if (verify_host) {
      X509_VERIFY_PARAM *param = SSL_get0_param(ssl);
      if (X509_VERIFY_PARAM_set1_ip_asc(param, sni) != 1) {
        X509_VERIFY_PARAM_set1_host(param, sni, strlen(sni));
      }
    }
  }

  caml_release_runtime_system();
  int rc = SSL_connect(ssl);
  caml_acquire_runtime_system();

  if (rc != 1) {
    SSL_free(ssl);
    fail_openssl("SSL_connect");
  }

  v_ssl = caml_alloc_custom(&ssl_ops, sizeof(SSL *), 0, 1);
  Ssl_val(v_ssl) = ssl;
  CAMLreturn(v_ssl);
}

CAMLprim value skir_tls_alpn(value v_ssl) {
  CAMLparam1(v_ssl);
  CAMLlocal1(v_out);
  SSL *ssl = Ssl_val(v_ssl);
  const unsigned char *data = NULL;
  unsigned int len = 0;
  SSL_get0_alpn_selected(ssl, &data, &len);
  if (data && len > 0) {
    v_out = caml_alloc_initialized_string(len, (const char *)data);
  } else {
    v_out = caml_alloc_string(0);
  }
  CAMLreturn(v_out);
}

CAMLprim value skir_tls_peer_cert_subject(value v_ssl) {
  CAMLparam1(v_ssl);
  CAMLlocal2(v_str, v_some);
  SSL *ssl = Ssl_val(v_ssl);
  X509 *cert = SSL_get1_peer_certificate(ssl);
  if (!cert) {
    CAMLreturn(Val_none);
  }
  char buf[512];
  const X509_NAME *subj = X509_get_subject_name(cert);
  if (subj) {
    X509_NAME_oneline(subj, buf, sizeof(buf));
  } else {
    buf[0] = '\0';
  }
  X509_free(cert);
  v_str = caml_copy_string(buf);
  v_some = caml_alloc_small(1, 0);
  Field(v_some, 0) = v_str;
  CAMLreturn(v_some);
}

CAMLprim value skir_tls_read(value v_ssl, value v_buf, value v_off, value v_len) {
  CAMLparam4(v_ssl, v_buf, v_off, v_len);
  SSL *ssl = Ssl_val(v_ssl);
  int off = Int_val(v_off);
  int len = Int_val(v_len);
  if (len <= 0) CAMLreturn(Val_int(0));

  char *tmp = (char *)malloc((size_t)len);
  if (!tmp) caml_failwith("skir_tls_read: out of memory");

  caml_release_runtime_system();
  int n = SSL_read(ssl, tmp, len);
  int err_code = (n <= 0) ? SSL_get_error(ssl, n) : 0;
  caml_acquire_runtime_system();

  if (n > 0) {
    memcpy(Bytes_val(v_buf) + off, tmp, (size_t)n);
    free(tmp);
    CAMLreturn(Val_int(n));
  }
  free(tmp);
  if (err_code == SSL_ERROR_ZERO_RETURN || (err_code == SSL_ERROR_SYSCALL && n == 0)) {
    CAMLreturn(Val_int(0));
  }
  fail_openssl("SSL_read");
  CAMLreturn(Val_int(0));
}

CAMLprim value skir_tls_write(value v_ssl, value v_buf, value v_off, value v_len) {
  CAMLparam4(v_ssl, v_buf, v_off, v_len);
  SSL *ssl = Ssl_val(v_ssl);
  int off = Int_val(v_off);
  int len = Int_val(v_len);
  if (len <= 0) CAMLreturn(Val_int(0));

  char *tmp = (char *)malloc((size_t)len);
  if (!tmp) caml_failwith("skir_tls_write: out of memory");
  memcpy(tmp, String_val(v_buf) + off, (size_t)len);

  caml_release_runtime_system();
  int written = 0;
  int failed = 0;
  while (written < len) {
    int n = SSL_write(ssl, tmp + written, len - written);
    if (n <= 0) {
      failed = 1;
      break;
    }
    written += n;
  }
  caml_acquire_runtime_system();

  free(tmp);
  if (failed) {
    fail_openssl("SSL_write");
  }
  CAMLreturn(Val_int(written));
}

CAMLprim value skir_tls_pending(value v_ssl) {
  CAMLparam1(v_ssl);
  SSL *ssl = Ssl_val(v_ssl);
  int n = ssl ? SSL_pending(ssl) : 0;
  CAMLreturn(Val_int(n));
}

CAMLprim value skir_tls_shutdown(value v_ssl) {
  CAMLparam1(v_ssl);
  SSL *ssl = Ssl_val(v_ssl);
  if (ssl) {
    caml_release_runtime_system();
    SSL_shutdown(ssl);
    caml_acquire_runtime_system();
  }
  CAMLreturn(Val_unit);
}

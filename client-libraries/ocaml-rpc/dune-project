(lang dune 3.0)
(name skir_rpc)
(generate_opam_files true)

(authors "Gepheum")
(maintainers "hello@skir.build")
(license MIT)
(homepage "https://skir.build")
(documentation "https://skir.build/docs/skirrpc")
(source (github gepheum/skir-ocaml-rpc))

(package
 (name skir_rpc)
 (synopsis "HTTP/2 and streaming SkirRPC server and client for OCaml (gRPC alternative)")
 (description "Batteries-included HTTP/2 (h2/h2c) + HTTP/1.1 SkirRPC server (Rpc_server) and multiplexed streaming client (Streaming_rpc_client) for OCaml with unary, server, client, and bidirectional streaming, TLS/mTLS, gzip/deflate compression, interceptors, dns:/// load balancing, health checks, and built-in RPC Studio.")
 (tags (skir skirrpc rpc http2 streaming grpc tls mtls ocaml))
 (depends
  (ocaml (>= 4.14))
  (dune (>= 3.0))
  (skir_client (>= 0.1))))

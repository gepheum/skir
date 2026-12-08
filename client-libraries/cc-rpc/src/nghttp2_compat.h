#ifndef SKIR_RPC_SRC_NGHTTP2_COMPAT_H_
#define SKIR_RPC_SRC_NGHTTP2_COMPAT_H_

#include <nghttp2/nghttp2.h>

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#include "absl/strings/string_view.h"

namespace skir {
namespace rpc {
namespace internal {

#if defined(NGHTTP2_VERSION_NUM) && NGHTTP2_VERSION_NUM >= 0x013b00
using Nghttp2Ssize = nghttp2_ssize;
using Nghttp2DataProvider = nghttp2_data_provider2;

inline Nghttp2Ssize Nghttp2MemSend(nghttp2_session *session,
                                   const uint8_t **data_ptr) {
  return ::nghttp2_session_mem_send2(session, data_ptr);
}

inline Nghttp2Ssize Nghttp2MemRecv(nghttp2_session *session, const uint8_t *in,
                                   size_t inlen) {
  return ::nghttp2_session_mem_recv2(session, in, inlen);
}

inline int Nghttp2SubmitResponse(nghttp2_session *session, int32_t stream_id,
                                 const nghttp2_nv *nva, size_t nvlen,
                                 const Nghttp2DataProvider *data_prd) {
  return ::nghttp2_submit_response2(session, stream_id, nva, nvlen, data_prd);
}

inline int32_t Nghttp2SubmitRequest(nghttp2_session *session,
                                    const nghttp2_priority_spec *pri_spec,
                                    const nghttp2_nv *nva, size_t nvlen,
                                    const Nghttp2DataProvider *data_prd,
                                    void *stream_user_data) {
  return ::nghttp2_submit_request2(session, pri_spec, nva, nvlen, data_prd,
                                   stream_user_data);
}
#else
using Nghttp2Ssize = ssize_t;
using Nghttp2DataProvider = nghttp2_data_provider;

inline Nghttp2Ssize Nghttp2MemSend(nghttp2_session *session,
                                   const uint8_t **data_ptr) {
  return ::nghttp2_session_mem_send(session, data_ptr);
}

inline Nghttp2Ssize Nghttp2MemRecv(nghttp2_session *session, const uint8_t *in,
                                   size_t inlen) {
  return ::nghttp2_session_mem_recv(session, in, inlen);
}

inline int Nghttp2SubmitResponse(nghttp2_session *session, int32_t stream_id,
                                 const nghttp2_nv *nva, size_t nvlen,
                                 const Nghttp2DataProvider *data_prd) {
  return ::nghttp2_submit_response(session, stream_id, nva, nvlen, data_prd);
}

inline int32_t Nghttp2SubmitRequest(nghttp2_session *session,
                                    const nghttp2_priority_spec *pri_spec,
                                    const nghttp2_nv *nva, size_t nvlen,
                                    const Nghttp2DataProvider *data_prd,
                                    void *stream_user_data) {
  return ::nghttp2_submit_request(session, pri_spec, nva, nvlen, data_prd,
                                  stream_user_data);
}
#endif

// Owns backing storage for a vector of `nghttp2_nv` header entries.
struct NvStorage {
  std::vector<std::pair<std::string, std::string>> owned;
  std::vector<nghttp2_nv> nvs;

  void Add(absl::string_view name, absl::string_view value) {
    owned.emplace_back(std::string(name), std::string(value));
  }

  const nghttp2_nv *Build() {
    nvs.clear();
    nvs.reserve(owned.size());
    for (auto &[k, v] : owned) {
      nghttp2_nv nv{};
      nv.name = reinterpret_cast<uint8_t *>(k.data());
      nv.namelen = k.size();
      nv.value = reinterpret_cast<uint8_t *>(v.data());
      nv.valuelen = v.size();
      nv.flags = NGHTTP2_NV_FLAG_NONE;
      nvs.push_back(nv);
    }
    return nvs.data();
  }

  size_t size() const { return owned.size(); }
};

} // namespace internal
} // namespace rpc
} // namespace skir

#endif // SKIR_RPC_SRC_NGHTTP2_COMPAT_H_

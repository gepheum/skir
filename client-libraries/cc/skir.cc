#include "skir.h"

#include <algorithm>
#include <cerrno>
#include <cstdint>
#include <cstring>
#include <limits>
#include <string>
#include <type_traits>
#include <utility>
#include <variant>

#ifndef _WIN32
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>
#endif

#include "absl/log/die_if_null.h"
#include "absl/log/log.h"
#include "absl/status/status.h"
#include "absl/strings/ascii.h"
#include "absl/strings/escaping.h"
#include "absl/strings/numbers.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_join.h"
#include "absl/strings/str_split.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"

namespace skir_internal {
namespace {

inline const char *cast(const uint8_t *ptr) { return (const char *)ptr; }

inline const uint8_t *cast(const char *ptr) { return (const uint8_t *)ptr; }

inline int64_t ClampUnixMillis(int64_t unix_millis) {
  return std::min<int64_t>(std::max<int64_t>(unix_millis, -8640000000000000),
                           8640000000000000);
}

static constexpr char kHexDigits[] = "0123456789ABCDEF";

enum class NullTerminated { kFalse = false, kTrue = true };

namespace copy_utf8_codepoint {
struct ToString {
  template <typename Char> inline static void Push(Char c, std::string &out) {
    out += static_cast<char>(c);
  }
  inline static void PopN(size_t n, std::string &out) {
    out.resize(out.length() - n);
  }
  inline static void OnError(const char *pos, const char *end,
                             size_t continuation_bytes, std::string &out) {
    // Push the replacement character: � (u+FFFD)
    out += "�";
  }
};

struct ToDebugString {
  template <typename Char> inline static void Push(Char c, std::string &out) {
    out += static_cast<char>(c);
  }
  inline static void PopN(size_t n, std::string &out) {
    out.resize(out.length() - n);
  }
  inline static void OnError(const char *pos, const char *end,
                             size_t continuation_bytes, std::string &out) {
    // Escape all the chars in the invalid sequence.
    for (const char *back_pos = pos - continuation_bytes - 1; back_pos < pos;
         ++back_pos) {
      const uint8_t back_byte = static_cast<uint8_t>(*back_pos);
      out += {'\\', 'x', kHexDigits[(back_byte >> 4) & 0x0F],
              kHexDigits[back_byte & 0x0F]};
    }
  }
};

struct ToByteSink {
  template <typename Char> inline static void Push(Char c, ByteSink &out) {
    out.PushUnsafe(static_cast<uint8_t>(c));
  }
  inline static void PopN(size_t n, ByteSink &out) { out.PopN(n); }
  inline static void OnError(const char *pos, const char *end,
                             size_t continuation_bytes, ByteSink &out) {
    // Push the replacement character: � (u+FFFD). It's possible that we need
    // more capacity.
    out.Prepare((end - pos) + 3);
    out.PushUnsafe(0xEF);
    out.PushUnsafe(0xBF);
    out.PushUnsafe(0xBD);
  }
};
} // namespace copy_utf8_codepoint

// Copy the non-ASCII-7 codepoint at pos - 1 to out.
// The first_byte is expected to be greater than 127.
template <typename Sink, NullTerminated kNullTerminated, typename Out>
inline void CopyUtf8Codepoint(uint8_t first_byte, const char *&pos,
                              const char *end, Out &out) {
  // The first byte of the UTF-8 sequence for a non-ASCII-7 codepoint,
  // assuming the input string is a well-formed UTF-8 string.

  // Push byte and all the continuation bytes that follow. If the input
  // string happens to not be a well-formed UTF-8 string, we'll remove the
  // chars we have pushed.
  Sink::Push(first_byte, out);

  // Total number of continuation bytes actually read.
  size_t continuation_bytes = 0;

  // From https://github.com/chansen/c-utf8-valid/blob/master/utf8_valid.h
  uint32_t v = first_byte;

  for (;;) {
    if (kNullTerminated == NullTerminated::kFalse && pos == end) {
      break;
    }
    const uint8_t continuation_byte = static_cast<uint8_t>(*pos);
    if ((continuation_byte & 0xC0) == 0x80) {
      Sink::Push(continuation_byte, out);
      ++continuation_bytes;
      v = (v << 8) | continuation_byte;
      ++pos;
    } else {
      // Not a continuation byte.
      break;
    }
  }

  // Validate the UTF-8 sequence we just read.
  if ((first_byte & 0xE0) == 0xC0) {
    // 1 continuation byte expected
    if (continuation_bytes != 1)
      goto utf8_error;
    // Ensure that the top 4 bits is not zero
    v = v & 0x1E00;
    if (v == 0)
      goto utf8_error;
  } else if ((first_byte & 0xF0) == 0xE0) {
    // 2 continuation bytes expected
    if (continuation_bytes != 2)
      goto utf8_error;
    // Ensure that the top 5 bits is not zero and not a surrogate
    v = v & 0x0F2000;
    if (v == 0 || v == 0x0D2000)
      goto utf8_error;
  } else if ((first_byte & 0xF8) == 0xF0) {
    // 3 continuation bytes expected
    if (continuation_bytes != 3)
      goto utf8_error;
    // Ensure that the top 5 bits is not zero and not out of range
    v = v & 0x07300000;
    if (v == 0 || v > 0x04000000)
      goto utf8_error;
  } else {
    goto utf8_error;
  }

  return;

utf8_error:
  // Remove the last (continuation_bytes + 1) chars from the output.
  Sink::PopN(continuation_bytes + 1, out);
  Sink::OnError(pos, end, continuation_bytes, out);
}

template <NullTerminated kNullTerminated>
inline void EscapeJsonString(const char *pos, const char *end,
                             std::string &out) {
  while (kNullTerminated == NullTerminated::kTrue || pos < end) {
    const uint8_t byte = static_cast<uint8_t>(*pos++);
    if (byte < 0x80) {
      if (byte < 0x20) {
        // A non-printable character.
        switch (byte) {
        case '\0':
          // \0 may indicate the end of the string, but it can also be part of
          // the string's contents.
          if (kNullTerminated == NullTerminated::kTrue && pos > end) {
            // The end of the input string was reached.
            return;
          } else {
            out += {'\\', 'u', '0', '0', '0', '0'};
            break;
          }
        case '\b':
          out += {'\\', 'b'};
          break;
        case '\f':
          out += {'\\', 'f'};
          break;
        case '\n':
          out += {'\\', 'n'};
          break;
        case '\r':
          out += {'\\', 'r'};
          break;
        case '\t':
          out += {'\\', 't'};
          break;
        default:
          out += {'\\',
                  'u',
                  '0',
                  '0',
                  kHexDigits[(byte >> 4) & 0x0F],
                  kHexDigits[byte & 0x0F]};
        }
      } else {
        // A printable character.
        switch (byte) {
        case '"':
          out += {'\\', '"'};
          break;
        case '\\':
          out += {'\\', '\\'};
          break;
        default:
          out += byte;
        }
      }
    } else {
      CopyUtf8Codepoint<copy_utf8_codepoint::ToString, kNullTerminated>(
          byte, pos, end, out);
    }
  }
}

inline void EscapeJsonString(const std::string &input, std::string &out) {
  const char *c_str = input.c_str();
  EscapeJsonString<NullTerminated::kTrue>(c_str, c_str + input.length(), out);
}

inline void CopyUtf8String(const std::string &input, ByteSink &out) {
  const char *input_pos = input.c_str();
  const char *input_end = input_pos + input.length();
  uint8_t *out_pos = out.pos();
  for (;;) {
    const int8_t c = static_cast<int8_t>(*(input_pos++));
    if (c <= 0) {
      if (c == 0) {
        // The input string is guaranteed to end with \0, but \0 can also be
        // found within the string.
        if (input_pos > input_end) {
          // The end of the input string was reached.
          out.set_pos(out_pos);
          return;
        } else {
          *(out_pos++) = 0;
        }
      } else {
        out.set_pos(out_pos);
        CopyUtf8Codepoint<copy_utf8_codepoint::ToByteSink,
                          NullTerminated::kTrue>(c, input_pos, input_end, out);
        out_pos = out.pos();
      }
    } else {
      *(out_pos++) = c;
    }
  }
}

inline void EscapeDebugString(const std::string &input, std::string &out) {
  const char *pos = input.c_str();
  const char *input_end = pos + input.length() + 1;
  for (;;) {
    const uint8_t byte = static_cast<uint8_t>(*(pos++));
    if (byte < 0x80) {
      if (byte < 0x20) {
        // A non-printable character.
        switch (byte) {
        case '\0':
          // The input string is guaranteed to end with \0, but \0 can also be
          // found within the string.
          if (pos == input_end) {
            // The end of the input string was reached.
            return;
          } else {
            out += {'\\', '0'};
            break;
          }
        case '\a':
          out += {'\\', 'a'};
          break;
        case '\b':
          out += {'\\', 'b'};
          break;
        case '\f':
          out += {'\\', 'f'};
          break;
        case '\n':
          out += {'\\', 'n'};
          break;
        case '\r':
          out += {'\\', 'r'};
          break;
        case '\t':
          out += {'\\', 't'};
          break;
        case '\v':
          out += {'\\', 'v'};
          break;
        default:
          out += {'\\', 'x', kHexDigits[(byte >> 4) & 0x0F],
                  kHexDigits[byte & 0x0F]};
        }
      } else {
        // A printable character.
        switch (byte) {
        case '"':
          out += {'\\', '"'};
          break;
        case '\\':
          out += {'\\', '\\'};
          break;
        default:
          out += byte;
        }
      }
    } else {
      CopyUtf8Codepoint<copy_utf8_codepoint::ToDebugString,
                        NullTerminated::kTrue>(byte, pos, input_end, out);
    }
  }
}

inline bool IsDigit(char c) { return '0' <= c && c <= '9'; }

int HexDigitToInt(char c) {
  if ('0' <= c && c <= '9') {
    return c - '0';
  } else if ('A' <= c && c <= 'F') {
    return c - 'A' + 10;
  } else if ('a' <= c && c <= 'f') {
    return c - 'a' + 10;
  }
  return -1;
}

inline absl::Status ParseIntStatus(const char *str, const char *str_end) {
  return *str_end == '\0' && str_end != str
             ? absl::OkStatus()
             : absl::UnknownError("can't parse number from JSON string");
}
template <typename number>
inline absl::Status TryParseNumber(const char *str, number &out) {
  int64_t n = 0;
  const absl::Status status = TryParseNumber(str, n);
  out = static_cast<number>(n);
  return status;
}
template <>
inline absl::Status TryParseNumber<long>(const char *str, long &out) {
  char *str_end = nullptr;
  out = std::strtol(str, &str_end, 10);
  return ParseIntStatus(str, str_end);
}
template <>
inline absl::Status TryParseNumber<long long>(const char *str, long long &out) {
  char *str_end = nullptr;
  out = std::strtoll(str, &str_end, 10);
  return ParseIntStatus(str, str_end);
}
template <>
inline absl::Status TryParseNumber<unsigned long>(const char *str,
                                                  unsigned long &out) {
  char *str_end = nullptr;
  out = std::strtoul(str, &str_end, 10);
  return ParseIntStatus(str, str_end);
}
template <>
inline absl::Status
TryParseNumber<unsigned long long>(const char *str, unsigned long long &out) {
  char *str_end = nullptr;
  out = std::strtoull(str, &str_end, 10);
  return ParseIntStatus(str, str_end);
}
template <typename number>
inline bool TryParseSpecialNumber(const std::string &str, number &out) {
  constexpr bool kIsFloatOrDouble =
      std::is_same<number, float>::value || std::is_same<number, double>::value;
  if (kIsFloatOrDouble) {
    if (str == "NaN") {
      out = std::numeric_limits<number>::quiet_NaN();
      return true;
    } else if (str == "Infinity") {
      out = std::numeric_limits<number>::infinity();
      return true;
    } else if (str == "-Infinity") {
      out = -std::numeric_limits<number>::infinity();
      return true;
    }
  }
  return false;
}

template <char kSign>
inline JsonTokenType ParseFractionalPart(char c, const char *token_start,
                                         JsonTokenizer::State &s,
                                         uint64_t integral_part) {
  switch (c) {
  case '.': {
    if (!IsDigit(s.NextCharOrNull())) {
      s.PushErrorAtPosition("digit");
      return JsonTokenType::kError;
    }
    while (IsDigit(c = s.NextCharOrNull())) {
    }
    break;
  }
  case 'E':
  case 'e': {
    c = s.NextCharOrNull();
    goto parse_exponential_part;
  }
  default:
    if (integral_part == 0) {
      return JsonTokenType::kZero;
    }
    if (kSign == '-') {
      s.int_value = -integral_part;
      return JsonTokenType::kSignedInteger;
    } else {
      s.uint_value = integral_part;
      return JsonTokenType::kUnsignedInteger;
    }
  }
  switch (c) {
  case 'E':
  case 'e': {
    c = s.NextCharOrNull();
    break;
  }
  default:
    goto parse_float;
  }
parse_exponential_part:
  switch (c) {
  case '+':
  case '-':
    c = s.NextCharOrNull();
  }
  if (!IsDigit(c)) {
    s.PushErrorAtPosition("digit");
    return JsonTokenType::kError;
  }
  while (IsDigit(s.NextCharOrNull())) {
  }
parse_float:
  const absl::string_view substr(token_start, s.pos - token_start);
  if (!absl::SimpleAtod(substr, &s.float_value)) {
    LOG(ERROR) << "can't parse \"" << substr << "\" as float";
  }
  return JsonTokenType::kFloat;
}

inline bool ParseUnicodeEscapeSequence(JsonTokenizer::State &s,
                                       std::string &out) {
  int codepoint = 0;
  if (s.chars_left() < 4)
    return false;
  for (int i = 0; i < 4; ++i) {
    codepoint = (codepoint << 4) | HexDigitToInt(s.pos[i]);
    if (codepoint < 0) {
      return false;
    }
  }
  s.pos += 4;

  if (0xD800 <= codepoint && codepoint <= 0xDBFF) {
    // We got a high surrogate. Read the low surrogate.
    if (s.chars_left() < 6 || s.pos[0] != '\\' || s.pos[1] != 'u') {
      return false;
    }
    int lo_code_unit = 0;
    for (int i = 2; i < 6; ++i) {
      lo_code_unit = (lo_code_unit << 4) | HexDigitToInt(s.pos[i]);
      if (lo_code_unit < 0) {
        return false;
      }
    }
    s.pos += 6;
    codepoint =
        ((codepoint - 0xD800) << 10) + (lo_code_unit - 0xDC00) + 0x10000;
  }

  // Now write the codepoint in UTF-8.
  if (codepoint <= 0x7F) {
    out += static_cast<char>(codepoint);
  } else if (codepoint <= 0x7FF) {
    out += 0xC0 | (codepoint >> 6);
    out += 0x80 | (codepoint & 0x3F);
  } else if (codepoint <= 0xFFFF) {
    if (0xD800 <= codepoint && codepoint <= 0xDFFF) {
      return false;
    }
    out += 0xE0 | (codepoint >> 12);
    out += 0x80 | ((codepoint >> 6) & 0x3F);
    out += 0x80 | (codepoint & 0x3F);
  } else if (codepoint <= 0x10FFFF) {
    // Four-byte encoding
    out += 0xF0 | (codepoint >> 18);
    out += 0x80 | ((codepoint >> 12) & 0x3F);
    out += 0x80 | ((codepoint >> 6) & 0x3F);
    out += 0x80 | (codepoint & 0x3F);
  } else {
    return false;
  }
  return true;
}

inline JsonTokenType ParseString(JsonTokenizer::State &s) {
  // pos[0] == '"'
  ++s.pos;
  std::string value;
  for (;;) {
    if (s.pos == s.end) {
      s.PushError("error while parsing JSON: unterminated string literal");
      return JsonTokenType::kError;
    }
    const uint8_t byte = static_cast<uint8_t>(*s.pos++);
    if (byte < 0x80) {
      // ASCII-7 codepoint.
      switch (byte) {
      case '"': {
        s.string_value = std::move(value);
        return JsonTokenType::kString;
      }
      case '\\': {
        if (s.pos == s.end) {
          s.PushErrorAtPosition("escape sequence");
          return JsonTokenType::kError;
        }
        const char escape_char = *s.pos++;
        switch (escape_char) {
        case '"':
        case '\'':
        case '\\':
        case '/': {
          value += escape_char;
          break;
        }
        case 'b': {
          value += '\b';
          break;
        }
        case 'f': {
          value += '\f';
          break;
        }
        case 'n': {
          value += '\n';
          break;
        }
        case 'r': {
          value += '\r';
          break;
        }
        case 't': {
          value += '\t';
          break;
        }
        case 'u': {
          if (!ParseUnicodeEscapeSequence(s, value)) {
            s.PushError("error while parsing JSON: invalid unicode escape "
                        "sequence");
            return JsonTokenType::kError;
          }
          break;
        }
        default: {
          s.PushError("error while parsing JSON: invalid escape sequence");
          return JsonTokenType::kError;
        }
        }
        break;
      }
      default: {
        value += byte;
        break;
      }
      }
    } else {
      CopyUtf8Codepoint<copy_utf8_codepoint::ToString, NullTerminated::kFalse>(
          byte, s.pos, s.end, value);
    }
  }
}

inline JsonTokenType NextImpl(JsonTokenizer::State &state) {
  for (;;) {
    if (state.pos == state.end) {
      return JsonTokenType::kStrEnd;
    }
    switch (*state.pos) {
    case '\t':
    case '\n':
    case '\r': {
      ++state.pos;
      break;
    }
    case ' ': {
      // Very common for whitespaces to come together.
      while (*(++state.pos) == ' ') {
      }
      break;
    }
    case '[':
    case ']':
    case '{':
    case '}':
    case ',':
    case ':': {
      state.token_begin = state.pos;
      return static_cast<JsonTokenType>(*state.pos++);
    }
    case 't': {
      state.token_begin = state.pos;
      if (state.chars_left() < 4 || state.pos[1] != 'r' ||
          state.pos[2] != 'u' || state.pos[3] != 'e') {
        state.PushErrorAtPosition("JSON token");
        return JsonTokenType::kError;
      }
      state.pos += 4;
      return JsonTokenType::kTrue;
    }
    case 'f': {
      state.token_begin = state.pos;
      if (state.chars_left() < 5 || state.pos[1] != 'a' ||
          state.pos[2] != 'l' || state.pos[3] != 's' || state.pos[4] != 'e') {
        state.PushErrorAtPosition("JSON token");
        return JsonTokenType::kError;
      }
      state.pos += 5;
      return JsonTokenType::kFalse;
    }
    case 'n': {
      state.token_begin = state.pos;
      if (state.chars_left() < 4 || state.pos[1] != 'u' ||
          state.pos[2] != 'l' || state.pos[3] != 'l') {
        state.PushErrorAtPosition("JSON token");
        return JsonTokenType::kError;
      }
      state.pos += 4;
      return JsonTokenType::kNull;
    }
    case '-': {
      state.token_begin = state.pos;
      const char *token_start = state.pos;
      char digit = state.NextCharOrNull();
      if (!IsDigit(digit)) {
        state.PushErrorAtPosition("digit");
        return JsonTokenType::kError;
      }
      uint64_t integral_part = digit - '0';
      while (IsDigit(digit = state.NextCharOrNull())) {
        integral_part = integral_part * 10 + (digit - '0');
      }
      return ParseFractionalPart<'-'>(digit, token_start, state, integral_part);
    }
    case '0':
    case '1':
    case '2':
    case '3':
    case '4':
    case '5':
    case '6':
    case '7':
    case '8':
    case '9': {
      state.token_begin = state.pos;
      const char *token_start = state.pos;
      char digit = *token_start;
      uint64_t integral_part = digit - '0';
      while (IsDigit(digit = state.NextCharOrNull())) {
        integral_part = integral_part * 10 + (digit - '0');
      }
      return ParseFractionalPart<'+'>(digit, token_start, state, integral_part);
    }
    case '"': {
      state.token_begin = state.pos;
      return ParseString(state);
    }
    case '\0': {
      return JsonTokenType::kStrEnd;
    }
    default: {
      state.PushErrorAtPosition("JSON token");
      return JsonTokenType::kError;
    }
    }
  }
}

template <typename number> inline number FloatToNumber(double value) {
  if constexpr (std::is_same_v<number, bool>) {
    return static_cast<bool>(value);
  } else if constexpr (std::is_same_v<number, double>) {
    return value;
  } else if constexpr (std::is_same_v<number, float>) {
    if (value > std::numeric_limits<float>::max()) {
      return std::numeric_limits<float>::infinity();
    }
    if (value < -std::numeric_limits<float>::max()) {
      return -std::numeric_limits<float>::infinity();
    }
    return static_cast<float>(value);
  } else if constexpr (std::is_same_v<number, int32_t>) {
    if (std::isnan(value))
      return 0;
    if (value >= 2147483647.0)
      return std::numeric_limits<int32_t>::max();
    if (value <= -2147483648.0)
      return std::numeric_limits<int32_t>::min();
    return static_cast<int32_t>(value);
  } else if constexpr (std::is_same_v<number, uint32_t>) {
    if (std::isnan(value) || value <= 0.0)
      return 0;
    if (value >= 4294967295.0)
      return std::numeric_limits<uint32_t>::max();
    return static_cast<uint32_t>(value);
  } else if constexpr (std::is_same_v<number, int64_t>) {
    if (std::isnan(value))
      return 0;
    if (value >= 9223372036854775808.0)
      return std::numeric_limits<int64_t>::max();
    if (value <= -9223372036854775808.0)
      return std::numeric_limits<int64_t>::min();
    return static_cast<int64_t>(value);
  } else if constexpr (std::is_same_v<number, uint64_t>) {
    if (std::isnan(value) || value <= 0.0)
      return 0;
    if (value >= 18446744073709551616.0)
      return std::numeric_limits<uint64_t>::max();
    return static_cast<uint64_t>(value);
  }
}

template <typename number>
inline void ParseJsonNumber(JsonTokenizer &tokenizer, number &out) {
  switch (tokenizer.state().token_type) {
  case JsonTokenType::kTrue:
    tokenizer.Next();
    out = static_cast<number>(true);
    break;
  case JsonTokenType::kFalse:
  case JsonTokenType::kZero:
    tokenizer.Next();
    // Zero is the default for any numeric type.
    break;
  case JsonTokenType::kUnsignedInteger:
    out = static_cast<number>(tokenizer.state().uint_value);
    tokenizer.Next();
    break;
  case JsonTokenType::kSignedInteger:
    out = static_cast<number>(tokenizer.state().int_value);
    tokenizer.Next();
    break;
  case JsonTokenType::kFloat:
    out = FloatToNumber<number>(tokenizer.state().float_value);
    tokenizer.Next();
    break;
  case JsonTokenType::kString: {
    const std::string &string_value = tokenizer.state().string_value;
    if (TryParseSpecialNumber(string_value, out)) {
      tokenizer.Next();
      break;
    }
    if (false) {
      // To remove the "unused function" warnings.
      (void)TryParseNumber<long>;
      (void)TryParseNumber<long long>;
      (void)TryParseNumber<unsigned long>;
      (void)TryParseNumber<unsigned long long>;
    }
    const absl::Status status = TryParseNumber(string_value.c_str(), out);
    if (!status.ok()) {
      tokenizer.mutable_state().status = status;
    }
    tokenizer.Next();
    break;
  }
  default:
    tokenizer.mutable_state().PushUnexpectedTokenError("number");
  }
}

inline void AppendWiredUint8(uint8_t value, ByteSink &out) {
  out.Push(235, value);
}

template <int kWire = 232>
inline void AppendWiredUint16(uint16_t value, ByteSink &out) {
  static_assert(kWire == 232 || kWire == 236);
  out.Push(kWire, value & 0xFF, value >> 8);
}

template <int kWire = 233>
inline void AppendWiredUint32(uint32_t value, ByteSink &out) {
  static_assert(kWire == 233 || kWire == 237 || kWire == 240);
  out.Push(kWire, value & 0xFF, value >> 8, value >> 16, value >> 24);
}

inline void AppendWiredInt32(int32_t value, ByteSink &out) {
  AppendWiredUint32<237>(static_cast<uint32_t>(value), out);
}

inline void AppendWiredFloat32(float value, ByteSink &out) {
  union {
    float f;
    uint32_t i;
  } u;
  u.f = value;
  AppendWiredUint32<240>(u.i, out);
}

template <int kWire = 234>
inline void AppendWiredUint64(uint64_t value, ByteSink &out) {
  static_assert(kWire == 234 || kWire == 238 || kWire == 239 || kWire == 241);
  out.Push(kWire, value & 0xFF, value >> 8, value >> 16, value >> 24,
           value >> 32, value >> 40, value >> 48, value >> 56);
}

template <int kWire = 238>
inline void AppendWiredInt64(int64_t value, ByteSink &out) {
  AppendWiredUint64<kWire>(static_cast<uint64_t>(value), out);
}

inline void AppendWiredFloat64(double value, ByteSink &out) {
  union {
    double f;
    uint64_t i;
  } u;
  u.f = value;
  AppendWiredUint64<241>(u.i, out);
}

template <int kWire>
inline void AppendLengthPrefix(size_t length, ByteSink &out) {
  static_assert(kWire == 245 || kWire == 250);
  constexpr bool kPrepareLengthBytes = (kWire == 245);
  if (kWire == 250 && length < 4) {
    out.Prepare(1 + (kPrepareLengthBytes ? length : 0));
    out.PushUnsafe((kWire - 4) + length);
  } else if (length < 232) {
    out.Prepare(2 + (kPrepareLengthBytes ? length : 0));
    out.PushUnsafe(kWire, length);
  } else if (length < 65536) {
    out.Prepare(4 + (kPrepareLengthBytes ? length : 0));
    out.PushUnsafe(kWire, 232, length & 0xFF, length >> 8);
  } else if (length < 4294967296) {
    out.Prepare(6 + (kPrepareLengthBytes ? length : 0));
    out.PushUnsafe(kWire, 233, length & 0xFF, length >> 8, length >> 16,
                   length >> 24);
  } else {
    LOG(FATAL) << "overflow error while encoding skir value; length: "
               << length;
  }
}

inline uint16_t ReadUint16(ByteSource &source) {
  const uint8_t *pos = source.pos;
  const uint16_t result =
      static_cast<uint16_t>(pos[0]) | static_cast<uint16_t>(pos[1] << 8);
  source.pos += 2;
  return result;
};

inline uint32_t ReadUint32(ByteSource &source) {
  const uint8_t *pos = source.pos;
  const uint32_t result = static_cast<uint32_t>(pos[0]) |       //
                          static_cast<uint32_t>(pos[1]) << 8 |  //
                          static_cast<uint32_t>(pos[2]) << 16 | //
                          static_cast<uint32_t>(pos[3]) << 24;
  source.pos = pos + 4;
  return result;
};

inline uint64_t ReadUint64(ByteSource &source) {
  const uint8_t *pos = source.pos;
  const uint64_t result = static_cast<uint64_t>(pos[0]) |       //
                          static_cast<uint64_t>(pos[1]) << 8 |  //
                          static_cast<uint64_t>(pos[2]) << 16 | //
                          static_cast<uint64_t>(pos[3]) << 24 | //
                          static_cast<uint64_t>(pos[4]) << 32 | //
                          static_cast<uint64_t>(pos[5]) << 40 | //
                          static_cast<uint64_t>(pos[6]) << 48 | //
                          static_cast<uint64_t>(pos[7]) << 56;
  source.pos += 8;
  return result;
};

template <typename number>
inline void ParseNumberWithWire(uint8_t wire, ByteSource &source, number &out) {
  constexpr bool kIsFloatOrDouble =
      std::is_same<number, float>::value || std::is_same<number, double>::value;
  if (wire < 232) {
    if (wire != 0) {
      out = static_cast<number>(wire);
    }
    return;
  }
  switch (static_cast<uint8_t>(wire - 232)) {
  case 0: {
    // 232
    if (source.num_bytes_left() < 2) {
      return source.RaiseError();
    }
    out = static_cast<number>(ReadUint16(source));
    break;
  }
  case 1: {
    // 233
    if (source.num_bytes_left() < 4) {
      return source.RaiseError();
    }
    out = static_cast<number>(ReadUint32(source));
    break;
  }
  case 2: {
    // 234
    if (source.num_bytes_left() < 8) {
      return source.RaiseError();
    }
    out = static_cast<number>(ReadUint64(source));
    break;
  }
  case 3: {
    // 235
    if (source.num_bytes_left() < 1) {
      return source.RaiseError();
    }
    out = static_cast<number>(*(source.pos++) - 256);
    break;
  }
  case 4: {
    // 236
    if (source.num_bytes_left() < 2) {
      return source.RaiseError();
    }
    out = static_cast<number>(ReadUint16(source) - 65536);
    break;
  }
  case 5: {
    // 237
    if (source.num_bytes_left() < 4) {
      return source.RaiseError();
    }
    out = static_cast<number>(static_cast<int32_t>(ReadUint32(source)));
    break;
  }
  case 6:
  case 7: {
    // 238, 239
    if (source.num_bytes_left() < 8) {
      return source.RaiseError();
    }
    out = static_cast<number>(static_cast<int64_t>(ReadUint64(source)));
    break;
  }
  case 8: {
    // 240
    if (source.num_bytes_left() < 4) {
      return source.RaiseError();
    }
    union {
      float f;
      uint32_t i;
    } u;
    u.i = ReadUint32(source);
    if (!kIsFloatOrDouble && !std::isfinite(u.f)) {
      return source.RaiseError();
    }
    out = FloatToNumber<number>(u.f);
    break;
  }
  case 9: {
    // 241
    if (source.num_bytes_left() < 8) {
      return source.RaiseError();
    }
    union {
      double f;
      uint64_t i;
    } u;
    u.i = ReadUint64(source);
    if (!kIsFloatOrDouble && !std::isfinite(u.f)) {
      return source.RaiseError();
    }
    out = FloatToNumber<number>(u.f);
    break;
  }
  default: {
    source.RaiseError();
  }
  }
}

template <typename number>
inline void ParseNumber(ByteSource &source, number &out) {
  return ParseNumberWithWire(source.ReadWire(), source, out);
}

inline void SkipValues(ByteSource &source, size_t n) {
  for (size_t i = 0; i < n; ++i) {
    if (source.error)
      return;
    SkipValue(source);
  }
}

struct ReflectionStructOrEnum {
  std::string kind;
  std::string id;
  std::string doc;
  skir::keyed_items<::skir::reflection::Field, ::skir::reflection::get_name>
      fields;
  skir::keyed_items<::skir::reflection::Variant, ::skir::reflection::get_name>
      variants;
  std::vector<int> removed_numbers;
};

template <typename FieldOrVariant>
void AppendFieldOrVariant(const FieldOrVariant &input, ReadableJson &out) {
  JsonObjectWriter(&out)
      .Write("name", input.name)
      .WriteEvenIfDefault("number", input.number)
      .Write("type", input.type)
      .Write("doc", input.doc);
}

template <typename FieldOrVariant>
void ParseFieldOrVariant(JsonTokenizer &tokenizer, FieldOrVariant &out) {
  if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
    static const auto *kParser =
        (new StructJsonObjectParser<FieldOrVariant>())
            ->AddField("name", &FieldOrVariant::name)
            ->AddField("number", &FieldOrVariant::number)
            ->AddField("type", &FieldOrVariant::type)
            ->AddField("doc", &FieldOrVariant::doc);
    kParser->Parse(tokenizer, out);
    return;
  }
  tokenizer.mutable_state().PushUnexpectedTokenError("'{'");
}
} // namespace

skir::service::RawResponse MakeOkJsonResponse(std::string data) {
  return {
      .data = std::move(data),
      .status_code = 200,
      .content_type = "application/json",
  };
}

skir::service::RawResponse MakeOkHtmlResponse(std::string data) {
  return {
      .data = std::move(data),
      .status_code = 200,
      .content_type = "text/html; charset=utf-8",
  };
}

std::string GetStudioHtml(absl::string_view studio_app_js_url) {
  const std::string escaped_url =
      absl::StrReplaceAll(studio_app_js_url, {{"&", "&amp;"},
                                              {"<", "&lt;"},
                                              {">", "&gt;"},
                                              {"\"", "&quot;"},
                                              {"'", "&#39;"}});
  return absl::StrCat(R"html(<!DOCTYPE html>

<html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>">
    <script src=")html",
                      escaped_url,
                      R"html("></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>
)html");
}

skir::service::RawResponse MakeBadRequestResponse(std::string data) {
  return {
      .data = std::move(data),
      .status_code = 400,
      .content_type = "text/plain; charset=utf-8",
  };
}

skir::service::RawResponse MakeNotFoundResponse(std::string data) {
  return {
      .data = std::move(data),
      .status_code = 404,
      .content_type = "text/plain; charset=utf-8",
  };
}

skir::service::RawResponse MakeServerErrorResponse(std::string data,
                                                   int status_code) {
  return {
      .data = std::move(data),
      .status_code = status_code,
      .content_type = "text/plain; charset=utf-8",
  };
}

JsonTokenType JsonTokenizer::Next() {
  if (!state_.status.ok())
    return JsonTokenType::kError;
  return state_.token_type = NextImpl(state_);
}

void JsonTokenizer::State::PushError(absl::string_view message) {
  // Only keep the first error pushed.
  if (status.ok()) {
    status = absl::UnknownError(message);
    token_type = JsonTokenType::kError;
  }
}

void JsonTokenizer::State::PushErrorAtPosition(absl::string_view expected) {
  const size_t position = pos - begin;
  PushError(absl::StrCat("error while parsing JSON at position ", position,
                         ": expected: ", expected));
}

void JsonTokenizer::State::PushUnexpectedTokenError(
    absl::string_view expected) {
  std::string actual_str;
  switch (token_type) {
  case JsonTokenType::kError:
    // Should not happen
    actual_str = "ERROR";
    break;
  case JsonTokenType::kTrue:
    actual_str = "true";
    break;
  case JsonTokenType::kFalse:
    actual_str = "false";
    break;
  case JsonTokenType::kNull:
    actual_str = "null";
    break;
  case JsonTokenType::kZero:
  case JsonTokenType::kUnsignedInteger:
  case JsonTokenType::kSignedInteger:
  case JsonTokenType::kFloat:
    actual_str = "number";
    break;
  case JsonTokenType::kString:
    actual_str = "string";
    break;
  case JsonTokenType::kLeftSquareBracket:
  case JsonTokenType::kRightSquareBracket:
  case JsonTokenType::kLeftCurlyBracket:
  case JsonTokenType::kRightCurlyBracket:
  case JsonTokenType::kComma:
  case JsonTokenType::kColon:
    actual_str = {'\'', static_cast<char>(token_type), '\''};
    break;
  case JsonTokenType::kStrEnd:
    actual_str = "end";
  }
  PushError(absl::StrCat("error while parsing JSON: expected: ", expected,
                         "; found: ", actual_str));
}

void SkipValue(JsonTokenizer &tokenizer) {
  // A stack of (']' | '}'). The element on the top of the stack corresponds to
  // the next expected closing bracket.
  std::string open_brackets;
  while (true) {
    if (!open_brackets.empty() && open_brackets.back() == '}') {
      if (tokenizer.state().token_type != JsonTokenType::kString) {
        tokenizer.mutable_state().PushUnexpectedTokenError("string");
        return;
      }
      if (tokenizer.Next() != JsonTokenType::kColon) {
        tokenizer.mutable_state().PushUnexpectedTokenError("':'");
        return;
      }
      tokenizer.Next();
    }
    switch (tokenizer.state().token_type) {
    case JsonTokenType::kTrue:
    case JsonTokenType::kFalse:
    case JsonTokenType::kNull:
    case JsonTokenType::kZero:
    case JsonTokenType::kUnsignedInteger:
    case JsonTokenType::kSignedInteger:
    case JsonTokenType::kFloat:
    case JsonTokenType::kString: {
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kLeftSquareBracket: {
      if (tokenizer.Next() == JsonTokenType::kRightSquareBracket) {
        tokenizer.Next();
        break;
      }
      open_brackets += ']';
      continue;
    }
    case JsonTokenType::kLeftCurlyBracket: {
      if (tokenizer.Next() == JsonTokenType::kRightCurlyBracket) {
        tokenizer.Next();
        break;
      }
      open_brackets += '}';
      continue;
    }
    default: {
      tokenizer.mutable_state().PushUnexpectedTokenError("value");
      return;
    }
    }
    while (!open_brackets.empty() &&
           open_brackets.back() ==
               static_cast<char>(tokenizer.state().token_type)) {
      tokenizer.Next();
      open_brackets.pop_back();
    }
    if (open_brackets.empty())
      return;
    if (tokenizer.state().token_type == JsonTokenType::kComma) {
      tokenizer.Next();
    } else {
      tokenizer.mutable_state().PushUnexpectedTokenError("','");
      return;
    }
  }
}

JsonArrayReader::JsonArrayReader(JsonTokenizer *tokenizer)
    : tokenizer_(*ABSL_DIE_IF_NULL(tokenizer)) {}

bool JsonArrayReader::NextElement() {
  if (zero_state_) {
    zero_state_ = false;
    if (tokenizer_.Next() == JsonTokenType::kRightSquareBracket) {
      tokenizer_.Next();
      return false;
    } else {
      return true;
    }
  }
  switch (tokenizer_.state().token_type) {
  case JsonTokenType::kComma: {
    tokenizer_.Next();
    return true;
  }
  case JsonTokenType::kRightSquareBracket: {
    tokenizer_.Next();
    return false;
  }
  default: {
    tokenizer_.mutable_state().PushUnexpectedTokenError("','");
    return false;
  }
  }
}

JsonObjectReader::JsonObjectReader(JsonTokenizer *tokenizer)
    : tokenizer_(*ABSL_DIE_IF_NULL(tokenizer)) {}

bool JsonObjectReader::NextEntry() {
  if (zero_state_) {
    tokenizer_.Next();
  }
  switch (tokenizer_.state().token_type) {
  case JsonTokenType::kRightCurlyBracket: {
    tokenizer_.Next();
    return false;
  }
  case JsonTokenType::kComma: {
    if (zero_state_) {
      tokenizer_.mutable_state().PushUnexpectedTokenError("string");
      return false;
    }
    tokenizer_.Next();
    break;
  }
  default: {
    if (!zero_state_) {
      tokenizer_.mutable_state().PushUnexpectedTokenError("','");
      return false;
    }
    zero_state_ = false;
  }
  }
  if (tokenizer_.state().token_type != JsonTokenType::kString) {
    tokenizer_.mutable_state().PushUnexpectedTokenError("string");
    return false;
  }
  name_ = std::move(tokenizer_.mutable_state().string_value);
  if (tokenizer_.Next() != JsonTokenType::kColon) {
    tokenizer_.mutable_state().PushUnexpectedTokenError("':'");
    return false;
  }
  tokenizer_.Next();
  return true;
}

void SkipValue(ByteSource &source) {
  for (size_t num_values_left = 1; num_values_left > 0; --num_values_left) {
    const uint8_t wire = source.ReadWire();
    if (source.error)
      return;
    if (wire < 232)
      continue;
    switch (static_cast<uint8_t>(wire - 232)) {
    case 0:
    case 4: {
      // 232, 236
      if (!source.TryAdvance(2))
        return;
      break;
    }
    case 1:
    case 5:
    case 8: {
      // 233, 237, 240
      if (!source.TryAdvance(4))
        return;
      break;
    }
    case 2:
    case 6:
    case 7:
    case 9: {
      // 234, 238, 239, 241
      if (!source.TryAdvance(8))
        return;
      break;
    }
    case 3: {
      // 235
      if (!source.TryAdvance(1))
        return;
      break;
    }
    case 11:
    case 13: {
      // 243, 245
      uint32_t length = 0;
      ParseNumber(source, length);
      if (!source.TryAdvance(length))
        return;
      break;
    }
    case 15:
    case 16:
    case 17: {
      // 247-249
      num_values_left += wire - 246;
      break;
    }
    case 18: {
      // 250
      uint32_t array_len = 0;
      ParseNumber(source, array_len);
      num_values_left += array_len;
      break;
    }
    case 19:
    case 20:
    case 21:
    case 22: {
      // 251-254
      ++num_values_left;
      break;
    }
    default:
      break;
    }
  }
}

absl::Status ExpectJsonDepthWithinLimit(absl::string_view json_code,
                                        int max_nesting_depth) {
  if (max_nesting_depth < 0) {
    return absl::InvalidArgumentError("max_nesting_depth must be non-negative");
  }
  const size_t limit = static_cast<size_t>(max_nesting_depth);
  size_t depth = 0;
  bool in_string = false;
  bool escaped = false;
  for (const char ch : json_code) {
    if (in_string) {
      if (escaped) {
        escaped = false;
      } else if (ch == '\\') {
        escaped = true;
      } else if (ch == '"') {
        in_string = false;
      }
    } else {
      switch (ch) {
      case '"':
        in_string = true;
        break;
      case '[':
      case '{':
        ++depth;
        if (depth > limit) {
          return absl::InvalidArgumentError(absl::StrCat(
              "maximum JSON nesting depth ", max_nesting_depth, " exceeded"));
        }
        break;
      case ']':
      case '}':
        if (depth == 0) {
          return absl::InvalidArgumentError("unmatched JSON closing delimiter");
        }
        --depth;
        break;
      default:
        break;
      }
    }
  }
  if (in_string || depth != 0) {
    return absl::InvalidArgumentError("unterminated JSON string or container");
  }
  return absl::OkStatus();
}

absl::Status ExpectBinaryDepthWithinLimit(absl::string_view binary_body,
                                          int max_nesting_depth) {
  if (max_nesting_depth < 0) {
    return absl::InvalidArgumentError("max_nesting_depth must be non-negative");
  }
  if (binary_body.empty()) {
    return absl::InvalidArgumentError("unexpected end of binary input");
  }
  const size_t limit = static_cast<size_t>(max_nesting_depth);
  ByteSource source(binary_body.data(), binary_body.length());
  std::vector<int64_t> remaining;
  remaining.push_back(1);
  while (!remaining.empty()) {
    if (remaining.back() == 0) {
      remaining.pop_back();
      continue;
    }
    --remaining.back();
    const uint8_t wire = source.ReadWire();
    if (source.error) {
      return absl::InvalidArgumentError("unexpected end of binary input");
    }
    int64_t children = 0;
    switch (wire) {
    case 232:
    case 236:
      if (!source.TryAdvance(2)) {
        return absl::InvalidArgumentError("unexpected end of binary input");
      }
      break;
    case 233:
    case 237:
    case 240:
      if (!source.TryAdvance(4)) {
        return absl::InvalidArgumentError("unexpected end of binary input");
      }
      break;
    case 234:
    case 238:
    case 239:
    case 241:
      if (!source.TryAdvance(8)) {
        return absl::InvalidArgumentError("unexpected end of binary input");
      }
      break;
    case 235:
      if (!source.TryAdvance(1)) {
        return absl::InvalidArgumentError("unexpected end of binary input");
      }
      break;
    case 243:
    case 245: {
      int64_t length = 0;
      ParseNumber(source, length);
      if (source.error) {
        return absl::InvalidArgumentError("unexpected end of binary input");
      }
      if (length < 0) {
        return absl::InvalidArgumentError("negative binary byte length");
      }
      if (static_cast<uint64_t>(length) > source.num_bytes_left() ||
          !source.TryAdvance(static_cast<size_t>(length))) {
        return absl::InvalidArgumentError("unexpected end of binary input");
      }
      break;
    }
    case 247:
    case 251:
    case 252:
    case 253:
    case 254:
      children = 1;
      break;
    case 248:
      children = 2;
      break;
    case 249:
      children = 3;
      break;
    case 250: {
      int64_t count = 0;
      ParseNumber(source, count);
      if (source.error) {
        return absl::InvalidArgumentError("unexpected end of binary input");
      }
      if (count < 0) {
        return absl::InvalidArgumentError("negative binary element count");
      }
      children = count;
      break;
    }
    default:
      break;
    }
    if (wire >= 246 && wire <= 254) {
      if (remaining.size() > limit) {
        return absl::InvalidArgumentError(absl::StrCat(
            "maximum binary nesting depth ", max_nesting_depth, " exceeded"));
      }
    }
    if (children > 0) {
      remaining.push_back(children);
    }
  }
  if (source.pos != source.end) {
    return absl::InvalidArgumentError("extra bytes after binary value");
  }
  return absl::OkStatus();
}

void AppendArrayPrefix(size_t length, ByteSink &out) {
  if (length < 4) {
    out.Push(246 + length);
  } else {
    AppendLengthPrefix<250>(length, out);
  }
}

void ParseArrayPrefix(ByteSource &source, uint32_t &length) {
  const uint8_t byte = source.ReadWire();
  switch (static_cast<uint8_t>(byte - 246)) {
  case 0: {
    // 246
    break;
  }
  case 1: {
    // 247
    length = 1;
    break;
  }
  case 2: {
    // 248
    length = 2;
    break;
  }
  case 3: {
    // 249
    length = 3;
    break;
  }
  case 4: {
    // 250
    ParseNumber(source, length);
    break;
  }
  case 10: {
    // 0
    break;
  }
  default: {
    source.RaiseError();
  }
  }
}

void BoolAdapter::Parse(JsonTokenizer &tokenizer, bool &out) {
  ParseJsonNumber(tokenizer, out);
}

void BoolAdapter::Parse(ByteSource &source, bool &out) {
  ParseNumber(source, out);
}

void Int32Adapter::Append(int32_t input, ByteSink &out) {
  if (input < 0) {
    if (input >= -256) {
      AppendWiredUint8(input + 256, out);
    } else if (input >= -65536) {
      AppendWiredUint16<236>(input + 65536, out);
    } else {
      AppendWiredInt32(input, out);
    }
  } else if (input < 232) {
    out.Push(input);
  } else if (input < 65536) {
    AppendWiredUint16(input, out);
  } else {
    AppendWiredUint32(input, out);
  }
}

void Int32Adapter::Parse(JsonTokenizer &tokenizer, int32_t &out) {
  ParseJsonNumber(tokenizer, out);
}

void Int32Adapter::Parse(ByteSource &source, int32_t &out) {
  ParseNumber(source, out);
}

void Int64Adapter::Append(int64_t input, ByteSink &out) {
  if (input < 0) {
    if (input >= -256) {
      AppendWiredUint8(input + 256, out);
    } else if (input >= -65536) {
      AppendWiredUint16<236>(input + 65536, out);
    } else if (input >= -2147483648) {
      AppendWiredInt32(input, out);
    } else {
      AppendWiredInt64(input, out);
    }
  } else if (input < 232) {
    out.Push(input);
  } else if (input < 65536) {
    AppendWiredUint16(input, out);
  } else if (input < 4294967296) {
    AppendWiredUint32(input, out);
  } else {
    AppendWiredInt64(input, out);
  }
}

void Int64Adapter::Parse(JsonTokenizer &tokenizer, int64_t &out) {
  ParseJsonNumber(tokenizer, out);
}

void Int64Adapter::Parse(ByteSource &source, int64_t &out) {
  ParseNumber(source, out);
}

void Hash64Adapter::Append(uint64_t input, ByteSink &out) {
  if (input < 232) {
    out.Push(input);
  } else if (input < 4294967296) {
    if (input < 65536) {
      AppendWiredUint16(input, out);
    } else {
      AppendWiredUint32(input, out);
    }
  } else {
    AppendWiredUint64(input, out);
  }
}

void Hash64Adapter::Parse(JsonTokenizer &tokenizer, uint64_t &out) {
  ParseJsonNumber(tokenizer, out);
}

void Hash64Adapter::Parse(ByteSource &source, uint64_t &out) {
  ParseNumber(source, out);
}

void Float32Adapter::Append(float input, ByteSink &out) {
  if (input == 0.0) {
    out.Push(0);
  } else {
    AppendWiredFloat32(input, out);
  }
}

void Float32Adapter::Parse(JsonTokenizer &tokenizer, float &out) {
  ParseJsonNumber(tokenizer, out);
}

void Float32Adapter::Parse(ByteSource &source, float &out) {
  ParseNumber(source, out);
}

void Float64Adapter::Append(double input, ByteSink &out) {
  if (input == 0.0) {
    out.Push(0);
  } else {
    AppendWiredFloat64(input, out);
  }
}

void Float64Adapter::Parse(JsonTokenizer &tokenizer, double &out) {
  ParseJsonNumber(tokenizer, out);
}

void Float64Adapter::Parse(ByteSource &source, double &out) {
  ParseNumber(source, out);
}

void TimestampAdapter::Append(absl::Time input, DenseJson &out) {
  absl::StrAppend(&out.out, ClampUnixMillis(absl::ToUnixMillis(input)));
}

void TimestampAdapter::Append(absl::Time input, ReadableJson &out) {
  const int64_t unix_millis = ClampUnixMillis(absl::ToUnixMillis(input));
  input = absl::FromUnixMillis(unix_millis);
  absl::StrAppend(
      &out.out, "{", *out.new_line, "  \"unix_millis\": ", unix_millis, ",",
      *out.new_line, "  \"formatted\": \"",
      absl::FormatTime("%Y-%m-%dT%H:%M:%E3SZ", input, absl::UTCTimeZone()),
      "\"", *out.new_line, "}");
}

void TimestampAdapter::Append(absl::Time input, DebugString &out) {
  const int64_t unix_millis = absl::ToUnixMillis(input); // Don't clamp
  input = absl::FromUnixMillis(unix_millis);
  absl::StrAppend(
      &out.out, "absl::FromUnixMillis(", unix_millis, " /* ",
      absl::FormatTime("%Y-%m-%dT%H:%M:%E3SZ", input, absl::UTCTimeZone()),
      " */)");
}

void TimestampAdapter::Append(absl::Time input, ByteSink &out) {
  const int64_t unix_millis = ClampUnixMillis(absl::ToUnixMillis(input));
  if (unix_millis != 0) {
    AppendWiredInt64<239>(unix_millis, out);
  } else {
    out.Push(0);
  }
}

void TimestampAdapter::Parse(JsonTokenizer &tokenizer, absl::Time &out) {
  if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
    bool has_unix_millis = false;
    JsonObjectReader object_reader(&tokenizer);
    while (object_reader.NextEntry()) {
      if (object_reader.name() == "unix_millis") {
        has_unix_millis = true;
        int64_t unix_millis = 0;
        ParseJsonNumber(tokenizer, unix_millis);
        out = absl::FromUnixMillis(ClampUnixMillis(unix_millis));
      } else {
        SkipValue(tokenizer);
      }
    }
    if (!has_unix_millis) {
      tokenizer.mutable_state().PushError(
          "object missing entry with name 'unix_millis'");
    }
  } else {
    int64_t unix_millis = 0;
    ParseJsonNumber(tokenizer, unix_millis);
    out = absl::FromUnixMillis(ClampUnixMillis(unix_millis));
  }
}

void TimestampAdapter::Parse(ByteSource &source, absl::Time &out) {
  int64_t unix_millis = 0;
  ParseNumber(source, unix_millis);
  out = absl::FromUnixMillis(ClampUnixMillis(unix_millis));
}

void StringAdapter::AppendJson(const std::string &input, std::string &out) {
  if (input.empty()) {
    out += {'"', '"'};
    return;
  }
  out += '"';
  skir_internal::EscapeJsonString(input, out);
  out += '"';
}

void StringAdapter::Append(const std::string &input, DebugString &out) {
  out.out += '"';
  EscapeDebugString(input, out.out);
  out.out += '"';
}

void StringAdapter::Append(const std::string &input, ByteSink &out) {
  if (input.empty()) {
    out.Push(242);
    return;
  }
  // We don't know the length of the UTF-8 string until we actually encode the
  // string. We just know that it's at most 3 times the length of the input
  // string.
  const uint64_t max_encoded_length = input.length() * static_cast<uint64_t>(3);

  const int prefix_length = max_encoded_length < 232     ? 2
                            : max_encoded_length < 65536 ? 4
                                                         : 6;

  // Prepare for the most-likely scenario: the input string does not contain
  // invalid UTF-8 sequences. We will call Prepare again otherwise.
  out.Prepare(prefix_length + input.length());

  // Write zero in place of the UTF-8 sequence length. We will override this
  // number later.
  if (max_encoded_length < 232) {
    out.Push(243, 0);
  } else if (max_encoded_length < 65536) {
    out.Push(243, 232, 0, 0);
  } else {
    out.Push(243, 233, 0, 0, 0, 0);
  }

  const size_t prefix_end_offset = out.length();
  CopyUtf8String(input, out);
  const size_t encoded_length = out.length() - prefix_end_offset;

  // Now we can actually write the encoded length to the prefix.
  uint8_t *data = out.data();
  if (max_encoded_length < 232) {
    data[prefix_end_offset - 1] = encoded_length;
  } else if (max_encoded_length < 65536) {
    data[prefix_end_offset - 2] = encoded_length & 0xFF;
    data[prefix_end_offset - 1] = encoded_length >> 8;
  } else {
    if (encoded_length < 4294967296) {
      data[prefix_end_offset - 4] = encoded_length & 0xFF;
      data[prefix_end_offset - 3] = encoded_length >> 8;
      data[prefix_end_offset - 2] = encoded_length >> 16;
      data[prefix_end_offset - 1] = encoded_length >> 24;
    } else {
      LOG(FATAL) << "overflow error while encoding skir value; length: "
                 << input.length();
    }
  }
}

void StringAdapter::Parse(JsonTokenizer &tokenizer, std::string &out) {
  switch (tokenizer.state().token_type) {
  case JsonTokenType::kString:
    out = std::move(tokenizer.mutable_state().string_value);
    tokenizer.Next();
    break;
  case JsonTokenType::kZero:
    tokenizer.Next();
    break;
  default:
    tokenizer.mutable_state().PushUnexpectedTokenError("string");
  }
}

void StringAdapter::Parse(ByteSource &source, std::string &out) {
  const uint8_t wire = source.ReadWire();
  if (wire == 243) {
    uint32_t length = 0;
    ParseNumber(source, length);
    if (source.num_bytes_left() < length) {
      return source.RaiseError();
    };
    out.reserve(length);
    out.append(cast(source.pos), length);
    source.pos += length;
  } else if (wire != 242 && wire != 0) {
    source.RaiseError();
  }
}

void BytesAdapter::Append(const skir::ByteString &input, DenseJson &out) {
  absl::StrAppend(&out.out, "\"", absl::Base64Escape(input.as_string()), "\"");
}

void BytesAdapter::Append(const skir::ByteString &input, ReadableJson &out) {
  absl::StrAppend(&out.out, "\"hex:", absl::BytesToHexString(input.as_string()),
                  "\"");
}

void BytesAdapter::Append(const skir::ByteString &input, DebugString &out) {
  out.out += "skir::ByteString({";
  const absl::string_view bytes = input.as_string();
  for (size_t i = 0; i < bytes.length(); ++i) {
    if (i != 0) {
      out.out += {',', ' '};
    }
    const uint8_t byte = static_cast<uint8_t>(bytes[i]);
    out.out += {'0', 'x', skir_internal::kHexDigits[byte >> 4],
                skir_internal::kHexDigits[byte & 0xf]};
  }
  out.out += "})";
}

void BytesAdapter::Append(const skir::ByteString &input, ByteSink &out) {
  if (input.empty()) {
    out.Push(244);
  } else {
    AppendLengthPrefix<245>(input.length(), out);
    out.PushNUnsafe(cast(input.as_string().data()), input.length());
  }
}

void BytesAdapter::Parse(JsonTokenizer &tokenizer, skir::ByteString &out) {
  switch (tokenizer.state().token_type) {
  case JsonTokenType::kString: {
    const std::string &string_value = tokenizer.state().string_value;
    std::string bytes;
    if (absl::StartsWith(string_value, "hex:")) {
      const absl::string_view hex_string =
          absl::string_view(string_value).substr(4);
      if (!absl::HexStringToBytes(hex_string, &bytes)) {
        tokenizer.mutable_state().PushError(
            "error while parsing JSON: not a hex string");
      }
    } else if (!absl::Base64Unescape(string_value, &bytes)) {
      tokenizer.mutable_state().PushError(
          "error while parsing JSON: not a Base64 string");
    }
    out = std::move(bytes);
    tokenizer.Next();
    break;
  }
  case JsonTokenType::kZero:
    tokenizer.Next();
    break;
  default:
    tokenizer.mutable_state().PushUnexpectedTokenError("Base64 string");
  }
}

void BytesAdapter::Parse(ByteSource &source, skir::ByteString &out) {
  const uint8_t wire = source.ReadWire();
  switch (wire) {
  case 0:
  case 244:
    break;
  case 245: {
    uint32_t length = 0;
    ParseNumber(source, length);
    if (source.num_bytes_left() < length) {
      return source.RaiseError();
    }
    const char *begin = cast(source.pos);
    out = absl::string_view(begin, length);
    source.pos += length;
    break;
  }
  default: {
    source.RaiseError();
  }
  }
}

// =============================================================================
// BEGIN serialization of type descriptors
// =============================================================================

void ReflectionTypeAdapter::Append(const skir::reflection::Type &input,
                                   ReadableJson &out) {
  absl::StrAppend(&out.out, "{", out.new_line.Indent());
  struct visitor {
    ReadableJson &out;
    void operator()(skir::reflection::PrimitiveType primitive) {
      absl::StrAppend(&out.out, "\"kind\": \"primitive\",", *out.new_line,
                      "\"value\": ");
      skir_internal::Append(primitive, out);
    }
    void operator()(const skir::reflection::OptionalType &optional) {
      absl::StrAppend(&out.out, "\"kind\": \"optional\",", *out.new_line,
                      "\"value\": ");
      skir_internal::Append(optional, out);
    }
    void operator()(const skir::reflection::ArrayType &array) {
      absl::StrAppend(&out.out, "\"kind\": \"array\",", *out.new_line,
                      "\"value\": ");
      skir_internal::Append(array, out);
    }
    void operator()(const skir::reflection::RecordType &record) {
      absl::StrAppend(&out.out, "\"kind\": \"record\",", *out.new_line,
                      "\"value\": ");
      skir_internal::Append(record, out);
    }
  };
  std::visit(visitor{out}, input);
  absl::StrAppend(&out.out, out.new_line.Dedent(), "}");
}

void ReflectionTypeAdapter::Parse(JsonTokenizer &tokenizer,
                                  skir::reflection::Type &out) {
  if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
    static const auto *kParser =
        (new EnumJsonObjectParser<skir::reflection::Type>())
            ->AddVariantAsVariant<skir::reflection::PrimitiveType>("primitive")
            ->AddVariantAsVariant<skir::reflection::OptionalType>("optional")
            ->AddVariantAsVariant<skir::reflection::ArrayType>("array")
            ->AddVariantAsVariant<skir::reflection::RecordType>("record");
    kParser->Parse(tokenizer, out);
  } else {
    tokenizer.mutable_state().PushUnexpectedTokenError("'}'");
  }
}

void ReflectionPrimitiveTypeAdapter::Append(
    skir::reflection::PrimitiveType input, ReadableJson &out) {
  switch (input) {
  case skir::reflection::PrimitiveType::kBool: {
    out.out += "\"bool\"";
    break;
  }
  case skir::reflection::PrimitiveType::kInt32: {
    out.out += "\"int32\"";
    break;
  }
  case skir::reflection::PrimitiveType::kInt64: {
    out.out += "\"int64\"";
    break;
  }
  case skir::reflection::PrimitiveType::kHash64: {
    out.out += "\"hash64\"";
    break;
  }
  case skir::reflection::PrimitiveType::kFloat32: {
    out.out += "\"float32\"";
    break;
  }
  case skir::reflection::PrimitiveType::kFloat64: {
    out.out += "\"float64\"";
    break;
  }
  case skir::reflection::PrimitiveType::kTimestamp: {
    out.out += "\"timestamp\"";
    break;
  }
  case skir::reflection::PrimitiveType::kString: {
    out.out += "\"string\"";
    break;
  }
  case skir::reflection::PrimitiveType::kBytes: {
    out.out += "\"bytes\"";
    break;
  }
  }
}

void ReflectionPrimitiveTypeAdapter::Parse(
    JsonTokenizer &tokenizer, skir::reflection::PrimitiveType &out) {
  static const auto *kMap =
      new ::absl::flat_hash_map<std::string, skir::reflection::PrimitiveType>({
          {"bool", skir::reflection::PrimitiveType::kBool},
          {"int32", skir::reflection::PrimitiveType::kInt32},
          {"int64", skir::reflection::PrimitiveType::kInt64},
          {"hash64", skir::reflection::PrimitiveType::kHash64},
          {"float32", skir::reflection::PrimitiveType::kFloat32},
          {"float64", skir::reflection::PrimitiveType::kFloat64},
          {"timestamp", skir::reflection::PrimitiveType::kTimestamp},
          {"string", skir::reflection::PrimitiveType::kString},
          {"bytes", skir::reflection::PrimitiveType::kBytes},
      });
  if (tokenizer.state().token_type == JsonTokenType::kString) {
    const auto it = kMap->find(tokenizer.state().string_value);
    if (it != kMap->cend()) {
      out = it->second;
      tokenizer.Next();
      return;
    }
  }
  // Error.
  std::vector<std::string> options;
  options.reserve(kMap->size());
  for (const auto &[option, _] : *kMap) {
    options.push_back(absl::StrCat("\"", option, "\""));
  }
  absl::c_sort(options);
  tokenizer.mutable_state().PushUnexpectedTokenError(
      absl::StrCat("one of: [", absl::StrJoin(options, ", "), "]"));
}

void ReflectionOptionalTypeAdapter::Append(
    const skir::reflection::OptionalType &input, ReadableJson &out) {
  TypeAdapter<skir::reflection::Type>::Append(*input.other, out);
}

void ReflectionOptionalTypeAdapter::Parse(JsonTokenizer &tokenizer,
                                          skir::reflection::OptionalType &out) {
  TypeAdapter<skir::reflection::Type>::Parse(tokenizer, *out.other);
}

void ReflectionRecordTypeAdapter::Append(
    const skir::reflection::RecordType &input, ReadableJson &out) {
  TypeAdapter<std::string>::Append(input.record_id, out);
}

void ReflectionRecordTypeAdapter::Parse(JsonTokenizer &tokenizer,
                                        skir::reflection::RecordType &out) {
  TypeAdapter<std::string>::Parse(tokenizer, out.record_id);
}

void ReflectionArrayTypeAdapter::Append(
    const skir::reflection::ArrayType &input, ReadableJson &out) {
  JsonObjectWriter(&out)
      .Write("item", input.item)
      .Write("key_extractor", input.key_extractor);
}

void ReflectionArrayTypeAdapter::Parse(JsonTokenizer &tokenizer,
                                       skir::reflection::ArrayType &out) {
  if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
    static const auto *kParser =
        (new StructJsonObjectParser<skir::reflection::ArrayType>())
            ->AddField("item", &skir::reflection::ArrayType::item)
            ->AddField("key_extractor",
                       &skir::reflection::ArrayType::key_extractor);
    kParser->Parse(tokenizer, out);
    return;
  }
  tokenizer.mutable_state().PushUnexpectedTokenError("'{'");
}

void ReflectionFieldAdapter::Append(const skir::reflection::Field &input,
                                    ReadableJson &out) {
  AppendFieldOrVariant(input, out);
}

void ReflectionFieldAdapter::Parse(JsonTokenizer &tokenizer,
                                   skir::reflection::Field &out) {
  ParseFieldOrVariant(tokenizer, out);
}

void ReflectionVariantAdapter::Append(const skir::reflection::Variant &input,
                                      ReadableJson &out) {
  AppendFieldOrVariant(input, out);
}

void ReflectionVariantAdapter::Parse(JsonTokenizer &tokenizer,
                                     skir::reflection::Variant &out) {
  ParseFieldOrVariant(tokenizer, out);
}

void ReflectionRecordAdapter::Append(const skir::reflection::Record &input,
                                     ReadableJson &out) {
  struct visitor {
    ReadableJson &out;

    void operator()(const skir::reflection::Struct &record) const {
      static const std::string *kKindStr = new std::string("struct");
      JsonObjectWriter(&out)
          .Write("kind", *kKindStr)
          .Write("id", record.id)
          .Write("doc", record.doc)
          .Write("fields", record.fields)
          .Write("removed_numbers", record.removed_numbers);
    }

    void operator()(const skir::reflection::Enum &record) const {
      static const std::string *kKindStr = new std::string("enum");
      JsonObjectWriter(&out)
          .Write("kind", *kKindStr)
          .Write("id", record.id)
          .Write("doc", record.doc)
          .Write("variants", record.variants)
          .Write("removed_numbers", record.removed_numbers);
    }
  };
  std::visit(visitor{out}, input);
}

void ReflectionRecordAdapter::Parse(JsonTokenizer &tokenizer,
                                    skir::reflection::Record &out) {
  if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
    static const auto *kParser =
        (new StructJsonObjectParser<::skir_internal::ReflectionStructOrEnum>())
            ->AddField("kind", &::skir_internal::ReflectionStructOrEnum::kind)
            ->AddField("id", &::skir_internal::ReflectionStructOrEnum::id)
            ->AddField("doc", &::skir_internal::ReflectionStructOrEnum::doc)
            ->AddField("fields",
                       &::skir_internal::ReflectionStructOrEnum::fields)
            ->AddField("variants",
                       &::skir_internal::ReflectionStructOrEnum::variants)
            ->AddField(
                "removed_numbers",
                &::skir_internal::ReflectionStructOrEnum::removed_numbers);
    ::skir_internal::ReflectionStructOrEnum struct_or_enum;
    kParser->Parse(tokenizer, struct_or_enum);
    if (struct_or_enum.kind == "struct") {
      skir::reflection::Struct record;
      record.id = std::move(struct_or_enum.id);
      record.doc = std::move(struct_or_enum.doc);
      record.fields = std::move(struct_or_enum.fields);
      record.removed_numbers = std::move(struct_or_enum.removed_numbers);
      out = std::move(record);
    } else {
      skir::reflection::Enum record;
      record.id = std::move(struct_or_enum.id);
      record.doc = std::move(struct_or_enum.doc);
      record.variants = std::move(struct_or_enum.variants);
      record.removed_numbers = std::move(struct_or_enum.removed_numbers);
      out = std::move(record);
    }
    return;
  }
  tokenizer.mutable_state().PushUnexpectedTokenError("'{'");
}

void ReflectionTypeDescriptorAdapter::Append(
    const skir::reflection::TypeDescriptor &input, ReadableJson &out) {
  JsonObjectWriter(&out)
      .Write("type", input.type)
      .WriteEvenIfDefault("records", input.records);
}

void ReflectionTypeDescriptorAdapter::Parse(
    JsonTokenizer &tokenizer, skir::reflection::TypeDescriptor &out) {
  if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
    static const auto *kParser =
        (new StructJsonObjectParser<skir::reflection::TypeDescriptor>())
            ->AddField("type", &skir::reflection::TypeDescriptor::type)
            ->AddField("records", &skir::reflection::TypeDescriptor::records);
    kParser->Parse(tokenizer, out);
    return;
  }
  tokenizer.mutable_state().PushUnexpectedTokenError("'{'");
}

// =============================================================================
// END serialization of type descriptors
// =============================================================================

void StructJsonObjectParserImpl::Parse(JsonTokenizer &tokenizer,
                                       void *out) const {
  JsonObjectReader object_reader(&tokenizer);
  while (object_reader.NextEntry()) {
    const auto it = fields_.find(object_reader.name());
    if (it == fields_.end()) {
      SkipValue(tokenizer);
      continue;
    }
    const Field *field = it->second.get();
    field->Parse(tokenizer, out);
  }
}

void EnumJsonObjectParserImpl::Parse(JsonTokenizer &tokenizer,
                                     void *out) const {
  JsonObjectReader object_reader(&tokenizer);
  bool kind_seen = false;
  bool value_seen = false;
  const Variant *variant = nullptr;
  // In the unlikely event "value" is seen before "kind", we need to rewind the
  // tokenizer to parse the value.
  std::unique_ptr<JsonTokenizer::State> value_state;
  while (object_reader.NextEntry()) {
    if (!kind_seen && object_reader.name() == "kind") {
      kind_seen = true;
      std::string kind;
      ::skir_internal::Parse(tokenizer, kind);
      const auto it = variants_.find(kind);
      if (it == variants_.end()) {
        continue;
      }
      variant = it->second.get();
      variant->OnKindMatch(out);
      if (value_state != nullptr) {
        // In this unlikely case, we need to rewind the tokenizer to parse the
        // value.
        if (!tokenizer.state().status.ok())
          return;
        JsonTokenizer::State tokenizer_state =
            std::move(tokenizer.mutable_state());
        tokenizer.mutable_state() = *std::move(value_state);
        variant->Parse(tokenizer, out);
        const absl::Status status = std::move(tokenizer.mutable_state().status);
        tokenizer.mutable_state() = std::move(tokenizer_state);
        if (!status.ok()) {
          tokenizer.mutable_state().status = status;
        }
      }
    } else if (!value_seen && object_reader.name() == "value") {
      value_seen = true;
      if (variant != nullptr) {
        variant->Parse(tokenizer, out);
      } else {
        if (!kind_seen) {
          value_state =
              std::make_unique<JsonTokenizer::State>(tokenizer.state());
        }
        SkipValue(tokenizer);
      }
    } else {
      SkipValue(tokenizer);
    }
  }
}

EnumJsonArrayParser::EnumJsonArrayParser(JsonTokenizer *tokenizer)
    : tokenizer_(*ABSL_DIE_IF_NULL(tokenizer)) {}

int EnumJsonArrayParser::ReadNumber() {
  int result = 0;
  switch (tokenizer_.Next()) {
  case JsonTokenType::kZero:
    break;
  case JsonTokenType::kUnsignedInteger:
    result = tokenizer_.state().uint_value;
    break;
  case JsonTokenType::kSignedInteger:
    result = tokenizer_.state().int_value;
    break;
  default:
    tokenizer_.mutable_state().PushUnexpectedTokenError("integer");
    return 0;
  }
  if (tokenizer_.Next() != JsonTokenType::kComma) {
    tokenizer_.mutable_state().PushUnexpectedTokenError("','");
  } else {
    tokenizer_.Next();
  }
  return result;
}

void EnumJsonArrayParser::Finish() {
  if (tokenizer_.state().token_type == JsonTokenType::kRightSquareBracket) {
    tokenizer_.Next();
  } else {
    tokenizer_.mutable_state().PushUnexpectedTokenError("']'");
  }
}

std::pair<bool, int32_t> ParseEnumPrefix(ByteSource &source) {
  const uint8_t wire = source.ReadWire();
  if (wire <= 238) {
    ::int32_t number = 0;
    ParseNumberWithWire(wire, source, number);
    return {false, number};
  }
  switch (static_cast<uint8_t>(wire - 248)) {
  case 0: {
    // 248
    ::int32_t number = 0;
    Int32Adapter::Parse(source, number);
    return {true, number};
  }
  case 2: {
    // 250
    uint32_t length = 0;
    ParseArrayPrefix(source, length);
    if (length != 2)
      break;
    ::int32_t number = 0;
    Int32Adapter::Parse(source, number);
    return {true, number};
  }
  case 3:
  case 4:
  case 5:
  case 6:
    // 251-254
    return {true, wire - 250};
  }
  source.RaiseError();
  return {false, 0};
}

void UnrecognizedValues::ParseFrom(JsonTokenizer &tokenizer) {
  // Each element in this stack is the index of an element in array_lengths_.
  std::vector<size_t> index_of_array_stack;
  while (true) {
    if (!index_of_array_stack.empty()) {
      uint32_t &array_length = array_lengths_[index_of_array_stack.back()];
      ++array_length;
    }
    switch (tokenizer.state().token_type) {
    case JsonTokenType::kTrue: {
      bytes_.Push(1);
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kZero:
    case JsonTokenType::kFalse: {
      bytes_.Push(0);
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kNull: {
      bytes_.Push(255);
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kUnsignedInteger: {
      Hash64Adapter::Append(tokenizer.state().uint_value, bytes_);
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kSignedInteger: {
      Int64Adapter::Append(tokenizer.state().int_value, bytes_);
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kFloat: {
      Float64Adapter::Append(tokenizer.state().float_value, bytes_);
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kString: {
      StringAdapter::Append(tokenizer.state().string_value, bytes_);
      tokenizer.Next();
      break;
    }
    case JsonTokenType::kLeftSquareBracket: {
      if (tokenizer.Next() == JsonTokenType::kRightSquareBracket) {
        bytes_.Push(246);
        tokenizer.Next();
        break;
      }
      bytes_.Push(250);
      const size_t index = array_lengths_.size();
      array_lengths_.push_back(0);
      index_of_array_stack.push_back(index);
      continue;
    }
    case JsonTokenType::kLeftCurlyBracket: {
      // Not supported.
      bytes_.Push(0);
      SkipValue(tokenizer);
      break;
    }
    default: {
      tokenizer.mutable_state().PushUnexpectedTokenError("value");
      return;
    }
    }
    while (!index_of_array_stack.empty() &&
           tokenizer.state().token_type == JsonTokenType::kRightSquareBracket) {
      tokenizer.Next();
      index_of_array_stack.pop_back();
    }
    if (index_of_array_stack.empty())
      return;
    if (tokenizer.state().token_type == JsonTokenType::kComma) {
      tokenizer.Next();
    } else {
      tokenizer.mutable_state().PushUnexpectedTokenError("','");
      return;
    }
  }
}

void UnrecognizedValues::ParseFrom(ByteSource &source) {
  for (size_t num_values_left = 1; num_values_left > 0; --num_values_left) {
    const uint8_t wire = source.ReadWire();
    switch (static_cast<uint8_t>(wire - 232)) {
    case 3: {
      // 235
      if (source.num_bytes_left() < 1)
        return source.RaiseError();
      ++source.pos;
      bytes_.PushRange(source.pos - 2, source.pos);
      break;
    }
    case 0:
    case 4: {
      // 232, 236
      if (source.num_bytes_left() < 2)
        return source.RaiseError();
      source.pos += 2;
      bytes_.PushRange(source.pos - 3, source.pos);
      break;
    }
    case 1:
    case 5:
    case 8: {
      // 233, 237, 240
      if (source.num_bytes_left() < 4)
        return source.RaiseError();
      source.pos += 4;
      bytes_.PushRange(source.pos - 5, source.pos);
      break;
    }
    case 2:
    case 6:
    case 7:
    case 9: {
      // 234, 238, 239, 241
      if (source.num_bytes_left() < 8)
        return source.RaiseError();
      source.pos += 8;
      bytes_.PushRange(source.pos - 9, source.pos);
      break;
    }
    case 11:
    case 13: {
      // 243, 245
      const uint8_t *start = source.pos - 1;
      uint32_t length = 0;
      ParseNumber(source, length);
      if (source.num_bytes_left() < length)
        return source.RaiseError();
      bytes_.PushRange(start, source.pos += length);
      break;
    }
    case 15:
    case 16:
    case 17: {
      // 247-249
      num_values_left += wire - 246;
      bytes_.Push(wire);
      break;
    }
    case 18: {
      // 250
      uint32_t array_len = 0;
      ParseNumber(source, array_len);
      num_values_left += array_len;
      array_lengths_.push_back(array_len);
      bytes_.Push(wire);
      break;
    }
    case 19:
    case 20:
    case 21:
    case 22: {
      // 251-254
      ++num_values_left;
      bytes_.Push(wire);
      break;
    }
    default: {
      if (wire == 0) {
        source.CheckEnd();
        if (source.error)
          return;
      }
      bytes_.Push(wire);
    }
    }
  }
}

void UnrecognizedValues::AppendTo(DenseJson &out) const {
  size_t index_of_array = 0;
  ByteSource source(bytes_.data(), bytes_.length());
  std::vector<uint32_t> num_left_stack;
  for (;;) {
    if (!num_left_stack.empty()) {
      --num_left_stack.back();
    }
    if (source.pos == source.end)
      break;
    const uint8_t byte = *source.pos;
    if (byte <= 234) {
      uint64_t number = 0;
      Hash64Adapter::Parse(source, number);
      Hash64Adapter::Append(number, out);
    } else {
      switch (static_cast<uint8_t>(byte - 235)) {
      case 0:
      case 1:
      case 2:
      case 3:
      case 4: {
        // 235-239
        int64_t number = 0;
        Int64Adapter::Parse(source, number);
        Int64Adapter::Append(number, out);
        break;
      }
      case 5:
      case 6: {
        // 240-241
        double number = 0.0;
        Float64Adapter::Parse(source, number);
        Float64Adapter::Append(number, out);
        break;
      }
      case 7:
      case 9: {
        // 242, 244
        ++source.pos;
        out.out += {'"', '"'};
        break;
      }
      case 8: {
        // 243
        ++source.pos;
        uint32_t length = 0;
        ParseNumber(source, length);
        out.out += '"';
        const char *begin = cast(source.pos);
        EscapeJsonString<NullTerminated::kFalse>(
            begin, cast(source.pos += length), out.out);
        out.out += '"';
        break;
      }
      case 10: {
        // 245
        ++source.pos;
        uint32_t length = 0;
        ParseNumber(source, length);
        out.out += '"';
        out.out +=
            absl::Base64Escape(absl::string_view(cast(source.pos), length));
        out.out += '"';
        source.pos += length;
        break;
      }
      case 11:
      case 12:
      case 13:
      case 14: {
        // 246-249
        ++source.pos;
        const uint32_t length = byte - 246;
        num_left_stack.push_back(length);
        out.out += '[';
        break;
      }
      case 15: {
        // 250
        ++source.pos;
        const uint32_t length = array_lengths_[index_of_array++];
        num_left_stack.push_back(length);
        out.out += '[';
        break;
      }
      case 16:
      case 17:
      case 18:
      case 19: {
        // 251-254
        ++source.pos;
        const int number = byte - 250;
        num_left_stack.push_back(1);
        absl::StrAppend(&out.out, "[", number);
        break;
      }
      case 20: {
        // 255
        ++source.pos;
        out.out += "null";
        break;
      }
      }
    }
    while (!num_left_stack.empty() && num_left_stack.back() == 0) {
      num_left_stack.pop_back();
      out.out += ']';
    }
    if (out.out.back() != '[' && source.pos < source.end) {
      out.out += ',';
    }
  }
}

void UnrecognizedValues::AppendTo(ByteSink &out) const {
  {
    size_t total_bytes = bytes_.length();
    for (const uint32_t array_length : array_lengths_) {
      total_bytes += array_length < 4       ? 0
                     : array_length < 232   ? 1
                     : array_length < 65536 ? 3
                                            : 5;
    }
    out.Prepare(total_bytes);
  }
  size_t index_of_array = 0;
  ByteSource source(bytes_.data(), bytes_.length());
  while (true) {
    if (source.pos == source.end)
      break;
    const uint8_t byte = *source.pos;
    if (byte < 232) {
      ++source.pos;
      out.PushUnsafe(byte);
    } else {
      switch (static_cast<uint8_t>(byte - 232)) {
      case 0:
      case 4: {
        // 232, 236
        const uint8_t *start = source.pos;
        out.PushRangeUnsafe(start, source.pos += 3);
        break;
      }
      case 1:
      case 5:
      case 8: {
        // 233, 237, 240
        const uint8_t *start = source.pos;
        out.PushRangeUnsafe(start, source.pos += 5);
        break;
      }
      case 2:
      case 6:
      case 7:
      case 9: {
        // 234, 238, 239, 241
        const uint8_t *start = source.pos;
        out.PushRangeUnsafe(start, source.pos += 9);
        break;
      }
      case 3: {
        // 235
        const uint8_t *start = source.pos;
        out.PushRangeUnsafe(start, source.pos += 2);
        break;
      }
      case 10:
      case 12:
      case 14:
      case 15:
      case 16:
      case 17:
      case 19:
      case 20:
      case 21:
      case 22:
      case 23: {
        // 242, 244, 246, 247, 248, 249, 251, 252, 253, 254, 255
        ++source.pos;
        out.PushUnsafe(byte);
        break;
      }
      case 11:
      case 13: {
        // 243, 245
        const uint8_t *start = source.pos++;
        uint32_t length = 0;
        ParseNumber(source, length);
        out.PushRangeUnsafe(start, source.pos += length);
        break;
      }
      case 18: {
        ++source.pos;
        const uint32_t length = array_lengths_[index_of_array++];
        AppendArrayPrefix(length, out);
        break;
      }
      }
    }
  }
}

void AppendUnrecognizedVariant(const UnrecognizedVariant *input,
                               DenseJson &out) {
  if (input == nullptr || input->format != UnrecognizedFormat::kDenseJson) {
    out.out += '0';
  } else if (input->value == nullptr) {
    absl::StrAppend(&out.out, input->number);
  } else {
    absl::StrAppend(&out.out, "[", input->number, ",");
    input->value->AppendTo(out);
    out.out += ']';
  }
}

void AppendUnrecognizedVariant(const UnrecognizedVariant *input,
                               ByteSink &out) {
  if (input == nullptr || input->format != UnrecognizedFormat::kBytes) {
    out.Push(0);
  } else {
    const int32_t number = input->number;
    if (input->value == nullptr) {
      Int32Adapter::Append(number, out);
    } else {
      if (1 <= number && number <= 4) {
        out.Push(number + 250);
      } else {
        out.Push(248);
        Int32Adapter::Append(number, out);
      }
      input->value->AppendTo(out);
    }
  }
}

void ParseUnrecognizedFields(JsonArrayReader &array_reader, size_t num_slots,
                             size_t num_slots_incl_removed,
                             std::shared_ptr<UnrecognizedFieldsData> &out) {
  JsonTokenizer &tokenizer = array_reader.tokenizer();
  if (tokenizer.keep_unrecognized_values()) {
    const size_t num_trailing_removed = num_slots_incl_removed - num_slots;
    for (size_t i = 0; i < num_trailing_removed; ++i) {
      SkipValue(tokenizer);
      if (!array_reader.NextElement())
        return;
    }

    out = std::make_shared<UnrecognizedFieldsData>();
    out->format = UnrecognizedFormat::kDenseJson;
    out->array_len = num_slots_incl_removed;
    do {
      out->values.ParseFrom(tokenizer);
      ++(out->array_len);
    } while (array_reader.NextElement());
  } else {
    do {
      SkipValue(tokenizer);
    } while (array_reader.NextElement());
  }
}

void ParseUnrecognizedFields(ByteSource &source, size_t array_len,
                             size_t num_slots, size_t num_slots_incl_removed,
                             std::shared_ptr<UnrecognizedFieldsData> &out) {
  if (array_len > num_slots_incl_removed && source.keep_unrecognized_values) {
    const size_t num_trailing_removed = num_slots_incl_removed - num_slots;
    SkipValues(source, num_trailing_removed);

    out = std::make_shared<UnrecognizedFieldsData>();
    out->format = UnrecognizedFormat::kBytes;
    out->array_len = array_len;
    for (size_t i = num_slots_incl_removed; i < array_len; ++i) {
      if (source.error)
        return;
      out->values.ParseFrom(source);
    }
  } else {
    SkipValues(source, array_len - num_slots);
  }
}

absl::Status RequestBody::Parse(absl::string_view request_body,
                                int max_nesting_depth) {
  if (const char first_char = (request_body.empty() ? '\0' : request_body[0]);
      first_char == '{' || first_char == ' ' || first_char == '\t' ||
      first_char == '\r' || first_char == '\n') {
    // A JSON object
    if (max_nesting_depth >= 0) {
      const int outer_limit =
          max_nesting_depth == std::numeric_limits<int>::max()
              ? std::numeric_limits<int>::max()
              : max_nesting_depth + 1;
      if (absl::Status depth_status =
              ExpectJsonDepthWithinLimit(request_body, outer_limit);
          !depth_status.ok()) {
        return depth_status;
      }
    }
    JsonTokenizer tokenizer(request_body.begin(), request_body.end(),
                            skir::UnrecognizedValuesPolicy::kDrop);
    if (tokenizer.Next() != JsonTokenType::kLeftCurlyBracket) {
      return absl::InvalidArgumentError("expected: JSON object");
    }
    JsonObjectReader object_reader(&tokenizer);
    while (object_reader.NextEntry()) {
      if (object_reader.name() == "method") {
        has_method = true;
        const JsonTokenType json_token_type = tokenizer.state().token_type;
        if (json_token_type == JsonTokenType::kString) {
          method_name = tokenizer.state().string_value;
        } else if (json_token_type == JsonTokenType::kZero) {
          method_number = 0;
        } else if (json_token_type == JsonTokenType::kUnsignedInteger ||
                   json_token_type == JsonTokenType::kSignedInteger) {
          method_number =
              tokenizer.state().token_type == JsonTokenType::kUnsignedInteger
                  ? static_cast<int64_t>(tokenizer.state().uint_value)
                  : tokenizer.state().int_value;
        } else {
          return absl::InvalidArgumentError(
              "'method' field must be a string or an integer");
        }
        tokenizer.Next();
      } else if (object_reader.name() == "request") {
        has_request = true;
        const char *absl_nullable request_data_begin =
            tokenizer.state().token_begin;
        SkipValue(tokenizer);
        const char *absl_nullable request_data_end =
            tokenizer.state().token_begin;
        request_data =
            request_data_begin != nullptr && request_data_end != nullptr
                ? absl::string_view(request_data_begin,
                                    request_data_end - request_data_begin)
                : absl::string_view();
      } else {
        SkipValue(tokenizer);
      }
    }
    return tokenizer.state().status;
  } else {
    const std::vector<absl::string_view> parts =
        absl::StrSplit(request_body, absl::MaxSplits(':', 3));
    if (parts.size() != 4) {
      return absl::InvalidArgumentError("invalid request format");
    }
    has_method = true;
    has_request = true;
    method_name = std::string(parts[0]);
    if (!parts[1].empty()) {
      int64_t parsed_num = 0;
      if (!absl::SimpleAtoi(parts[1], &parsed_num)) {
        return absl::InvalidArgumentError("can't parse method number");
      }
      method_number = parsed_num;
    } else {
      method_number = absl::nullopt;
    }
    readable = parts[2] == "readable";
    request_data = parts[3];
    return absl::OkStatus();
  }
}

void MethodDescriptorAdapter::Append(const MethodDescriptor &input,
                                     ReadableJson &out) {
  JsonObjectWriter(&out)
      .Write("method", input.name)
      .WriteEvenIfDefault("number", input.number)
      .Write("request_stream", input.request_stream)
      .Write("response_stream", input.response_stream)
      .Write("request", input.request_descriptor_json)
      .Write("response", input.response_descriptor_json)
      .Write("doc", input.doc);
}

void MethodListAdapter::Append(const MethodList &input, ReadableJson &out) {
  JsonObjectWriter(&out).WriteEvenIfDefault("methods", input.methods);
}

namespace {

absl::string_view PrimitiveTypeToName(skir::reflection::PrimitiveType prim) {
  switch (prim) {
  case skir::reflection::PrimitiveType::kBool:
    return "bool";
  case skir::reflection::PrimitiveType::kInt32:
    return "int32";
  case skir::reflection::PrimitiveType::kInt64:
    return "int64";
  case skir::reflection::PrimitiveType::kHash64:
    return "hash64";
  case skir::reflection::PrimitiveType::kFloat32:
    return "float32";
  case skir::reflection::PrimitiveType::kFloat64:
    return "float64";
  case skir::reflection::PrimitiveType::kTimestamp:
    return "timestamp";
  case skir::reflection::PrimitiveType::kString:
    return "string";
  case skir::reflection::PrimitiveType::kBytes:
    return "bytes";
  }
  return "unknown";
}

void AppendCompactReflectionTypeJson(const skir::reflection::Type &type,
                                     std::string &out) {
  struct Visitor {
    std::string &out;
    void operator()(skir::reflection::PrimitiveType prim) {
      absl::StrAppend(&out, "{\"kind\":\"primitive\",\"value\":\"",
                      PrimitiveTypeToName(prim), "\"}");
    }
    void operator()(const skir::reflection::RecordType &rec) {
      out += "{\"kind\":\"record\",\"value\":";
      StringAdapter::AppendJson(rec.record_id, out);
      out += '}';
    }
    void operator()(const skir::reflection::OptionalType &opt) {
      out += "{\"kind\":\"optional\",\"value\":";
      AppendCompactReflectionTypeJson(*opt.other, out);
      out += '}';
    }
    void operator()(const skir::reflection::ArrayType &arr) {
      out += "{\"kind\":\"array\",\"value\":{\"item\":";
      AppendCompactReflectionTypeJson(*arr.item, out);
      if (!arr.key_extractor.empty()) {
        out += ",\"key_extractor\":";
        StringAdapter::AppendJson(arr.key_extractor, out);
      }
      out += "}}";
    }
  };
  std::visit(Visitor{out}, type);
}

} // namespace

std::string GetTypeIdFromReflectionType(const skir::reflection::Type &type) {
  struct Visitor {
    std::string operator()(skir::reflection::PrimitiveType prim) const {
      return absl::StrCat("primitive:", PrimitiveTypeToName(prim));
    }
    std::string operator()(const skir::reflection::RecordType &rec) const {
      return absl::StrCat("record:", rec.record_id);
    }
    std::string operator()(const skir::reflection::OptionalType &opt) const {
      std::string out = "optional:";
      AppendCompactReflectionTypeJson(*opt.other, out);
      return out;
    }
    std::string operator()(const skir::reflection::ArrayType &arr) const {
      std::string out = "array:{\"item\":";
      AppendCompactReflectionTypeJson(*arr.item, out);
      if (!arr.key_extractor.empty()) {
        out += ",\"key_extractor\":";
        StringAdapter::AppendJson(arr.key_extractor, out);
      }
      out += '}';
      return out;
    }
  };
  return std::visit(Visitor{}, type);
}

skir::service::RawResponse
MakeRpcErrorRawResponse(const skir::service::RpcError &err) {
  skir::service::RawResponse resp =
      MakeServerErrorResponse(err.message(), err.http_status());
  resp.headers = err.headers();
  resp.headers.Set("x-skir-rpc-code", std::string(err.code_name()));
  if (!err.details().empty()) {
    resp.headers.Set("skir-status-details-bin",
                     skir::service::EncodeErrorDetailsBase64(err.details()));
  }
  return resp;
}

} // namespace skir_internal

namespace skir {
namespace reflection {

std::string TypeDescriptor::AsJson() const {
  skir_internal::ReadableJson json;
  skir_internal::Append(*this, json);
  return std::move(json).out;
}

absl::StatusOr<TypeDescriptor>
TypeDescriptor::FromJson(absl::string_view json) {
  skir_internal::JsonTokenizer tokenizer(json.begin(), json.end(),
                                         UnrecognizedValuesPolicy::kDrop);
  tokenizer.Next();
  TypeDescriptor result;
  skir_internal::Parse(tokenizer, result);
  if (tokenizer.state().token_type != skir_internal::JsonTokenType::kStrEnd) {
    tokenizer.mutable_state().PushUnexpectedTokenError("end");
  }
  const absl::Status status = tokenizer.state().status;
  if (!status.ok())
    return status;
  return result;
}

} // namespace reflection

namespace service {

namespace {

std::string NormalizeHeaderName(absl::string_view name) {
  return absl::AsciiStrToLower(absl::StripAsciiWhitespace(name));
}

} // namespace

HttpHeaders::HttpHeaders(
    std::initializer_list<std::pair<absl::string_view, absl::string_view>>
        init) {
  for (const auto &[k, v] : init) {
    Insert(k, v);
  }
}

HttpHeaders::HttpHeaders(
    const absl::flat_hash_map<std::string, std::string> &single_map) {
  for (const auto &[k, v] : single_map) {
    Insert(k, v);
  }
}

HttpHeaders::HttpHeaders(
    const absl::flat_hash_map<std::string, std::vector<std::string>>
        &multi_map) {
  for (const auto &[k, vals] : multi_map) {
    for (const std::string &v : vals) {
      Insert(k, v);
    }
  }
}

void HttpHeaders::Insert(absl::string_view name, absl::string_view value) {
  const std::string key = NormalizeHeaderName(name);
  if (key.empty()) {
    return;
  }
  map_[key].emplace_back(value);
}

HttpHeaders &HttpHeaders::Append(absl::string_view name,
                                 absl::string_view value) {
  Insert(name, value);
  return *this;
}

HttpHeaders &HttpHeaders::Set(absl::string_view name, absl::string_view value) {
  const std::string key = NormalizeHeaderName(name);
  if (!key.empty()) {
    map_[key] = {std::string(value)};
  }
  return *this;
}

HttpHeaders &HttpHeaders::Delete(absl::string_view name) {
  map_.erase(NormalizeHeaderName(name));
  return *this;
}

HttpHeaders &HttpHeaders::Erase(absl::string_view name) { return Delete(name); }

void HttpHeaders::Clear() { map_.clear(); }

bool HttpHeaders::Has(absl::string_view name) const {
  const auto it = map_.find(NormalizeHeaderName(name));
  return it != map_.cend() && !it->second.empty();
}

const std::vector<std::string> &HttpHeaders::Get(absl::string_view name) const {
  const auto it = map_.find(NormalizeHeaderName(name));
  if (it == map_.cend()) {
    static const auto *const kResult = new std::vector<std::string>();
    return *kResult;
  } else {
    return it->second;
  }
}

absl::string_view HttpHeaders::GetFirst(absl::string_view name) const {
  const std::vector<std::string> &values = Get(name);
  return values.empty() ? absl::string_view()
                        : absl::string_view(values.front());
}

absl::string_view HttpHeaders::GetLast(absl::string_view name) const {
  const std::vector<std::string> &values = Get(name);
  if (values.empty()) {
    return "";
  } else {
    return values.back();
  }
}

absl::optional<std::string>
HttpHeaders::GetJoined(absl::string_view name) const {
  const std::vector<std::string> &values = Get(name);
  if (values.empty()) {
    return absl::nullopt;
  }
  return absl::StrJoin(values, ", ");
}

HttpHeaders HttpHeaders::OverriddenWith(const HttpHeaders &overrides) const {
  HttpHeaders out = *this;
  for (const auto &[k, vals] : overrides.map_) {
    out.map_[k] = vals;
  }
  return out;
}

HttpHeaders HttpHeaders::MergedWith(const HttpHeaders &other) const {
  HttpHeaders out = *this;
  for (const auto &[k, vals] : other.map_) {
    auto &dst = out.map_[k];
    dst.insert(dst.end(), vals.begin(), vals.end());
  }
  return out;
}

// =============================================================================
// CancellationToken & CancellationSource
// =============================================================================

bool CancellationToken::IsCancelled() const {
  return state_ != nullptr && state_->cancelled.load(std::memory_order_acquire);
}

std::string CancellationToken::reason() const {
  if (state_ == nullptr) {
    return "";
  }
  std::lock_guard<std::mutex> lock(state_->mu);
  return state_->reason;
}

CancellationToken::CallbackId
CancellationToken::OnCancel(std::function<void()> callback) const {
  if (state_ == nullptr || !callback) {
    return 0;
  }
  bool invoke_now = false;
  CallbackId id = 0;
  {
    std::lock_guard<std::mutex> lock(state_->mu);
    if (state_->cancelled.load(std::memory_order_relaxed)) {
      invoke_now = true;
    } else {
      id = state_->next_id++;
      state_->callbacks.emplace_back(id, std::move(callback));
    }
  }
  if (invoke_now) {
    callback();
  }
  return id;
}

void CancellationToken::RemoveCallback(CallbackId id) const {
  if (state_ == nullptr || id == 0) {
    return;
  }
  std::lock_guard<std::mutex> lock(state_->mu);
  auto &cbs = state_->callbacks;
  cbs.erase(
      std::remove_if(cbs.begin(), cbs.end(),
                     [id](const auto &entry) { return entry.first == id; }),
      cbs.end());
}

void CancellationSource::Cancel(absl::string_view reason) const {
  if (state_ == nullptr) {
    return;
  }
  std::vector<std::pair<CancellationToken::CallbackId, std::function<void()>>>
      to_run;
  {
    std::lock_guard<std::mutex> lock(state_->mu);
    if (state_->cancelled.load(std::memory_order_relaxed)) {
      return;
    }
    state_->reason = std::string(reason);
    state_->cancelled.store(true, std::memory_order_release);
    to_run.swap(state_->callbacks);
  }
  for (auto &entry : to_run) {
    if (entry.second) {
      entry.second();
    }
  }
}

// =============================================================================
// RpcErrorCode & Wire Detail Packing
// =============================================================================

absl::string_view RpcErrorCodeToString(RpcErrorCode code) {
  switch (code) {
  case RpcErrorCode::kCancelled:
    return "cancelled";
  case RpcErrorCode::kUnknown:
    return "unknown";
  case RpcErrorCode::kInvalidArgument:
    return "invalid_argument";
  case RpcErrorCode::kDeadlineExceeded:
    return "deadline_exceeded";
  case RpcErrorCode::kNotFound:
    return "not_found";
  case RpcErrorCode::kAlreadyExists:
    return "already_exists";
  case RpcErrorCode::kPermissionDenied:
    return "permission_denied";
  case RpcErrorCode::kResourceExhausted:
    return "resource_exhausted";
  case RpcErrorCode::kFailedPrecondition:
    return "failed_precondition";
  case RpcErrorCode::kAborted:
    return "aborted";
  case RpcErrorCode::kOutOfRange:
    return "out_of_range";
  case RpcErrorCode::kUnimplemented:
    return "unimplemented";
  case RpcErrorCode::kInternal:
    return "internal";
  case RpcErrorCode::kUnavailable:
    return "unavailable";
  case RpcErrorCode::kDataLoss:
    return "data_loss";
  case RpcErrorCode::kUnauthenticated:
    return "unauthenticated";
  }
  return "unknown";
}

int RpcErrorCodeToWireNumber(RpcErrorCode code) {
  const int num = static_cast<int>(code);
  return (num >= 1 && num <= 16) ? num : 2;
}

absl::optional<RpcErrorCode> RpcErrorCodeFromWireNumber(int wire_number) {
  if (wire_number < 1 || wire_number > 16) {
    return absl::nullopt;
  }
  return static_cast<RpcErrorCode>(wire_number);
}

absl::optional<RpcErrorCode> ParseRpcErrorCode(absl::string_view raw) {
  const absl::string_view trimmed = absl::StripAsciiWhitespace(raw);
  if (trimmed.empty()) {
    return absl::nullopt;
  }
  int wire_num = 0;
  if (absl::SimpleAtoi(trimmed, &wire_num)) {
    return RpcErrorCodeFromWireNumber(wire_num);
  }
  const std::string lower = absl::AsciiStrToLower(trimmed);
  static const auto *const kByName =
      new absl::flat_hash_map<std::string, RpcErrorCode>({
          {"cancelled", RpcErrorCode::kCancelled},
          {"unknown", RpcErrorCode::kUnknown},
          {"invalid_argument", RpcErrorCode::kInvalidArgument},
          {"deadline_exceeded", RpcErrorCode::kDeadlineExceeded},
          {"not_found", RpcErrorCode::kNotFound},
          {"already_exists", RpcErrorCode::kAlreadyExists},
          {"permission_denied", RpcErrorCode::kPermissionDenied},
          {"resource_exhausted", RpcErrorCode::kResourceExhausted},
          {"failed_precondition", RpcErrorCode::kFailedPrecondition},
          {"aborted", RpcErrorCode::kAborted},
          {"out_of_range", RpcErrorCode::kOutOfRange},
          {"unimplemented", RpcErrorCode::kUnimplemented},
          {"internal", RpcErrorCode::kInternal},
          {"unavailable", RpcErrorCode::kUnavailable},
          {"data_loss", RpcErrorCode::kDataLoss},
          {"unauthenticated", RpcErrorCode::kUnauthenticated},
      });
  const auto it = kByName->find(lower);
  if (it == kByName->end()) {
    return absl::nullopt;
  }
  return it->second;
}

int RpcErrorCodeToHttpStatus(RpcErrorCode code) {
  switch (code) {
  case RpcErrorCode::kCancelled:
    return 499;
  case RpcErrorCode::kUnknown:
    return 500;
  case RpcErrorCode::kInvalidArgument:
    return 400;
  case RpcErrorCode::kDeadlineExceeded:
    return 504;
  case RpcErrorCode::kNotFound:
    return 404;
  case RpcErrorCode::kAlreadyExists:
    return 409;
  case RpcErrorCode::kPermissionDenied:
    return 403;
  case RpcErrorCode::kResourceExhausted:
    return 429;
  case RpcErrorCode::kFailedPrecondition:
    return 400;
  case RpcErrorCode::kAborted:
    return 409;
  case RpcErrorCode::kOutOfRange:
    return 400;
  case RpcErrorCode::kUnimplemented:
    return 501;
  case RpcErrorCode::kInternal:
    return 500;
  case RpcErrorCode::kUnavailable:
    return 503;
  case RpcErrorCode::kDataLoss:
    return 500;
  case RpcErrorCode::kUnauthenticated:
    return 401;
  }
  return 500;
}

RpcErrorCode HttpStatusToRpcErrorCode(int http_status) {
  switch (http_status) {
  case 400:
  case 422:
    return RpcErrorCode::kInvalidArgument;
  case 401:
    return RpcErrorCode::kUnauthenticated;
  case 403:
    return RpcErrorCode::kPermissionDenied;
  case 404:
    return RpcErrorCode::kNotFound;
  case 408:
  case 504:
    return RpcErrorCode::kDeadlineExceeded;
  case 409:
    return RpcErrorCode::kAlreadyExists;
  case 412:
    return RpcErrorCode::kFailedPrecondition;
  case 416:
    return RpcErrorCode::kOutOfRange;
  case 429:
    return RpcErrorCode::kResourceExhausted;
  case 499:
    return RpcErrorCode::kCancelled;
  case 501:
    return RpcErrorCode::kUnimplemented;
  case 502:
  case 503:
    return RpcErrorCode::kUnavailable;
  default:
    return (http_status >= 400 && http_status < 500)
               ? RpcErrorCode::kFailedPrecondition
               : RpcErrorCode::kInternal;
  }
}

absl::StatusCode RpcErrorCodeToAbslStatusCode(RpcErrorCode code) {
  switch (code) {
  case RpcErrorCode::kCancelled:
    return absl::StatusCode::kCancelled;
  case RpcErrorCode::kUnknown:
    return absl::StatusCode::kUnknown;
  case RpcErrorCode::kInvalidArgument:
    return absl::StatusCode::kInvalidArgument;
  case RpcErrorCode::kDeadlineExceeded:
    return absl::StatusCode::kDeadlineExceeded;
  case RpcErrorCode::kNotFound:
    return absl::StatusCode::kNotFound;
  case RpcErrorCode::kAlreadyExists:
    return absl::StatusCode::kAlreadyExists;
  case RpcErrorCode::kPermissionDenied:
    return absl::StatusCode::kPermissionDenied;
  case RpcErrorCode::kResourceExhausted:
    return absl::StatusCode::kResourceExhausted;
  case RpcErrorCode::kFailedPrecondition:
    return absl::StatusCode::kFailedPrecondition;
  case RpcErrorCode::kAborted:
    return absl::StatusCode::kAborted;
  case RpcErrorCode::kOutOfRange:
    return absl::StatusCode::kOutOfRange;
  case RpcErrorCode::kUnimplemented:
    return absl::StatusCode::kUnimplemented;
  case RpcErrorCode::kInternal:
    return absl::StatusCode::kInternal;
  case RpcErrorCode::kUnavailable:
    return absl::StatusCode::kUnavailable;
  case RpcErrorCode::kDataLoss:
    return absl::StatusCode::kDataLoss;
  case RpcErrorCode::kUnauthenticated:
    return absl::StatusCode::kUnauthenticated;
  }
  return absl::StatusCode::kUnknown;
}

namespace {

inline void AppendU16Be(uint16_t v, std::string &out) {
  out.push_back(static_cast<char>((v >> 8) & 0xFF));
  out.push_back(static_cast<char>(v & 0xFF));
}

inline void AppendU32Be(uint32_t v, std::string &out) {
  out.push_back(static_cast<char>((v >> 24) & 0xFF));
  out.push_back(static_cast<char>((v >> 16) & 0xFF));
  out.push_back(static_cast<char>((v >> 8) & 0xFF));
  out.push_back(static_cast<char>(v & 0xFF));
}

inline uint16_t ReadU16Be(const uint8_t *p) {
  return static_cast<uint16_t>((static_cast<uint16_t>(p[0]) << 8) |
                               static_cast<uint16_t>(p[1]));
}

inline uint32_t ReadU32Be(const uint8_t *p) {
  return (static_cast<uint32_t>(p[0]) << 24) |
         (static_cast<uint32_t>(p[1]) << 16) |
         (static_cast<uint32_t>(p[2]) << 8) | static_cast<uint32_t>(p[3]);
}

} // namespace

std::string
EncodeErrorDetailsWire(const std::vector<PackedErrorDetail> &details) {
  const size_t count =
      std::min<size_t>(details.size(), std::numeric_limits<uint16_t>::max());
  size_t total = 2;
  for (size_t i = 0; i < count; ++i) {
    const size_t id_len = std::min<size_t>(
        details[i].type_id.size(), std::numeric_limits<uint16_t>::max());
    total += 2 + id_len + 4 + details[i].payload.size();
  }
  std::string out;
  out.reserve(total);
  AppendU16Be(static_cast<uint16_t>(count), out);
  for (size_t i = 0; i < count; ++i) {
    const size_t id_len = std::min<size_t>(
        details[i].type_id.size(), std::numeric_limits<uint16_t>::max());
    AppendU16Be(static_cast<uint16_t>(id_len), out);
    out.append(details[i].type_id.data(), id_len);
    AppendU32Be(static_cast<uint32_t>(details[i].payload.size()), out);
    out.append(details[i].payload);
  }
  return out;
}

std::vector<PackedErrorDetail> DecodeErrorDetailsWire(absl::string_view wire) {
  std::vector<PackedErrorDetail> out;
  if (wire.size() < 2) {
    return out;
  }
  const auto *raw = reinterpret_cast<const uint8_t *>(wire.data());
  const uint16_t count = ReadU16Be(raw);
  size_t offset = 2;
  for (uint16_t i = 0; i < count; ++i) {
    if (wire.size() - offset < 2) {
      break;
    }
    const uint16_t id_len = ReadU16Be(raw + offset);
    offset += 2;
    if (wire.size() - offset < static_cast<size_t>(id_len) + 4) {
      break;
    }
    std::string type_id(wire.data() + offset, id_len);
    offset += id_len;
    const uint32_t payload_len = ReadU32Be(raw + offset);
    offset += 4;
    if (wire.size() - offset < payload_len) {
      break;
    }
    std::string payload(wire.data() + offset, payload_len);
    offset += payload_len;
    out.push_back(PackedErrorDetail{std::move(type_id), std::move(payload)});
  }
  return out;
}

std::string
EncodeErrorDetailsBase64(const std::vector<PackedErrorDetail> &details) {
  return absl::Base64Escape(EncodeErrorDetailsWire(details));
}

absl::optional<std::vector<PackedErrorDetail>>
DecodeErrorDetailsBase64(absl::string_view b64) {
  std::string decoded;
  if (!absl::Base64Unescape(b64, &decoded)) {
    return absl::nullopt;
  }
  return DecodeErrorDetailsWire(decoded);
}

// =============================================================================
// Timeout & URL Query Encoding Helpers
// =============================================================================

std::string FormatTimeoutHeader(absl::Duration timeout) {
  int64_t ms = absl::ToInt64Milliseconds(timeout);
  if (timeout > absl::ZeroDuration() && ms == 0) {
    ms = 1;
  }
  ms = std::max<int64_t>(1, ms);
  if (ms < 100000000) {
    return absl::StrCat(ms, "m");
  }
  const int64_t secs = (ms + 999) / 1000;
  if (secs < 100000000) {
    return absl::StrCat(secs, "S");
  }
  const int64_t mins = (secs + 59) / 60;
  if (mins < 100000000) {
    return absl::StrCat(mins, "M");
  }
  const int64_t hours = std::min<int64_t>(99999999, (mins + 59) / 60);
  return absl::StrCat(hours, "H");
}

absl::optional<absl::Duration> ParseTimeoutHeader(absl::string_view raw) {
  const absl::string_view trimmed = absl::StripAsciiWhitespace(raw);
  if (trimmed.size() < 2 || trimmed.size() > 9) {
    return absl::nullopt;
  }
  const char unit = trimmed.back();
  const absl::string_view digits = trimmed.substr(0, trimmed.size() - 1);
  for (char c : digits) {
    if (c < '0' || c > '9') {
      return absl::nullopt;
    }
  }
  int64_t value = 0;
  if (!absl::SimpleAtoi(digits, &value) || value < 0) {
    return absl::nullopt;
  }
  switch (unit) {
  case 'H':
    return absl::Hours(value);
  case 'M':
    return absl::Minutes(value);
  case 'S':
    return absl::Seconds(value);
  case 'm':
    return absl::Milliseconds(value);
  case 'u':
    return absl::Microseconds(value);
  case 'n':
    return absl::Nanoseconds(value);
  default:
    return absl::nullopt;
  }
}

std::string EncodeUrlQueryComponent(absl::string_view raw) {
  static constexpr char kHex[] = "0123456789ABCDEF";
  std::string out;
  out.reserve(raw.size() + 16);
  for (unsigned char ch : raw) {
    const bool unreserved = (ch >= 'A' && ch <= 'Z') ||
                            (ch >= 'a' && ch <= 'z') ||
                            (ch >= '0' && ch <= '9') || ch == '-' ||
                            ch == '_' || ch == '.' || ch == '!' || ch == '~' ||
                            ch == '*' || ch == '\'' || ch == '(' || ch == ')';
    if (unreserved) {
      out.push_back(static_cast<char>(ch));
    } else {
      out.push_back('%');
      out.push_back(kHex[(ch >> 4) & 0x0F]);
      out.push_back(kHex[ch & 0x0F]);
    }
  }
  return out;
}

absl::StatusOr<std::string>
DecodeUrlQueryString(absl::string_view encoded_query_string) {
  std::string result;
  result.reserve(encoded_query_string.length());

  for (size_t i = 0; i < encoded_query_string.length(); i++) {
    const char c = encoded_query_string[i];
    switch (c) {
    case '%': {
      if (i + 2 >= encoded_query_string.length()) {
        goto invalid_escape_sequence;
      }
      const int hi = skir_internal::HexDigitToInt(encoded_query_string[i + 1]);
      const int lo = skir_internal::HexDigitToInt(encoded_query_string[i + 2]);
      if (hi < 0 || lo < 0) {
        goto invalid_escape_sequence;
      }
      const uint8_t decoded_byte = static_cast<uint8_t>((hi << 4) | lo);
      result += static_cast<char>(decoded_byte);
      i += 2;
      break;
    }
    default:
      result += c;
      break;
    }
  }

  return result;

invalid_escape_sequence:
  return absl::InvalidArgumentError("Invalid escape sequence");
}

// =============================================================================
// SimpleRpcClient & Built-in POSIX HTTP/1.1 Transport
// =============================================================================

namespace {

struct ParsedHttpUrl {
  bool is_https = false;
  std::string host;
  std::string host_header;
  int port = 80;
  std::string path = "/";
};

absl::StatusOr<ParsedHttpUrl> ParseHttpUrl(absl::string_view url,
                                           bool allow_query) {
  ParsedHttpUrl out;
  absl::string_view rest;
  if (absl::StartsWithIgnoreCase(url, "http://")) {
    out.is_https = false;
    out.port = 80;
    rest = url.substr(7);
  } else if (absl::StartsWithIgnoreCase(url, "https://")) {
    out.is_https = true;
    out.port = 443;
    rest = url.substr(8);
  } else {
    return absl::InvalidArgumentError(
        "Service URL must start with 'http://' or 'https://'");
  }

  if (rest.find('#') != absl::string_view::npos) {
    return absl::InvalidArgumentError(
        "Service URL must not contain a fragment");
  }
  if (!allow_query && rest.find('?') != absl::string_view::npos) {
    return absl::InvalidArgumentError(
        "Service URL must not contain a query string");
  }

  const size_t slash_pos = rest.find_first_of("/?");
  const absl::string_view authority =
      (slash_pos == absl::string_view::npos) ? rest : rest.substr(0, slash_pos);
  if (authority.empty()) {
    return absl::InvalidArgumentError("Service URL is missing host");
  }

  if (slash_pos == absl::string_view::npos) {
    out.path = "/";
  } else if (rest[slash_pos] == '?') {
    out.path = absl::StrCat("/", rest.substr(slash_pos));
  } else {
    out.path = std::string(rest.substr(slash_pos));
  }

  if (authority.front() == '[') {
    const size_t close_bracket = authority.find(']');
    if (close_bracket == absl::string_view::npos) {
      return absl::InvalidArgumentError(
          "Malformed IPv6 literal in service URL");
    }
    out.host = std::string(authority.substr(1, close_bracket - 1));
    if (close_bracket + 1 < authority.size()) {
      if (authority[close_bracket + 1] != ':' ||
          !absl::SimpleAtoi(authority.substr(close_bracket + 2), &out.port) ||
          out.port <= 0 || out.port > 65535) {
        return absl::InvalidArgumentError("Invalid port in service URL");
      }
    }
    const int default_port = out.is_https ? 443 : 80;
    out.host_header = (out.port == default_port)
                          ? absl::StrCat("[", out.host, "]")
                          : absl::StrCat("[", out.host, "]:", out.port);
  } else {
    const size_t colon_pos = authority.rfind(':');
    if (colon_pos != absl::string_view::npos) {
      out.host = std::string(authority.substr(0, colon_pos));
      if (!absl::SimpleAtoi(authority.substr(colon_pos + 1), &out.port) ||
          out.port <= 0 || out.port > 65535) {
        return absl::InvalidArgumentError("Invalid port in service URL");
      }
    } else {
      out.host = std::string(authority);
    }
    if (out.host.empty()) {
      return absl::InvalidArgumentError("Service URL is missing host");
    }
    const int default_port = out.is_https ? 443 : 80;
    out.host_header = (out.port == default_port)
                          ? out.host
                          : absl::StrCat(out.host, ":", out.port);
  }
  return out;
}

#ifndef _WIN32

struct ScopedFd {
  int fd = -1;
  explicit ScopedFd(int f = -1) : fd(f) {}
  ~ScopedFd() {
    if (fd >= 0) {
      ::close(fd);
    }
  }
  ScopedFd(const ScopedFd &) = delete;
  ScopedFd &operator=(const ScopedFd &) = delete;
};

RpcResult<int> WaitForSocketEvent(int fd, short events,
                                  const absl::optional<absl::Time> &deadline,
                                  const CancellationToken &cancel_token) {
  for (;;) {
    if (cancel_token.IsCancelled()) {
      return RpcError(RpcErrorCode::kCancelled, cancel_token.reason().empty()
                                                    ? "Call cancelled"
                                                    : cancel_token.reason());
    }
    int timeout_ms = cancel_token.HasState() ? 10 : -1;
    if (deadline.has_value()) {
      const absl::Duration rem = *deadline - absl::Now();
      if (rem <= absl::ZeroDuration()) {
        return RpcError(RpcErrorCode::kDeadlineExceeded,
                        "Deadline exceeded during HTTP/1.1 call");
      }
      const int64_t rem_ms =
          std::max<int64_t>(1, absl::ToInt64Milliseconds(rem));
      const int clamped_rem =
          static_cast<int>(std::min<int64_t>(rem_ms, 60000));
      timeout_ms = (timeout_ms < 0) ? clamped_rem
                                    : std::min<int>(timeout_ms, clamped_rem);
    }

    struct pollfd pfd{};
    pfd.fd = fd;
    pfd.events = events;
    const int rc = ::poll(&pfd, 1, timeout_ms);
    if (rc > 0) {
      return static_cast<int>(pfd.revents);
    }
    if (rc < 0) {
      if (errno == EINTR) {
        continue;
      }
      return RpcError(RpcErrorCode::kUnavailable,
                      absl::StrCat("poll() failed: ", std::strerror(errno)));
    }
  }
}

RpcResult<SimpleHttpResponse> ExecutePosixHttp1(const SimpleHttpRequest &req) {
  absl::StatusOr<ParsedHttpUrl> parsed = ParseHttpUrl(req.url, true);
  if (!parsed.ok()) {
    return RpcError(RpcErrorCode::kInvalidArgument,
                    std::string(parsed.status().message()));
  }
  if (parsed->is_https) {
    return RpcError(
        RpcErrorCode::kUnimplemented,
        "HTTPS in SimpleRpcClient requires a custom transport callback or "
        "skir::rpc::StreamingRpcClient (from skir-rpc)");
  }

  struct addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  struct addrinfo *res_list = nullptr;
  const std::string port_str = absl::StrCat(parsed->port);
  const int gai_rc =
      ::getaddrinfo(parsed->host.c_str(), port_str.c_str(), &hints, &res_list);
  if (gai_rc != 0 || res_list == nullptr) {
    return RpcError(RpcErrorCode::kUnavailable,
                    absl::StrCat("Failed to resolve host '", parsed->host,
                                 "': ", ::gai_strerror(gai_rc)));
  }
  struct AddrInfoGuard {
    struct addrinfo *ptr;
    ~AddrInfoGuard() {
      if (ptr != nullptr) {
        ::freeaddrinfo(ptr);
      }
    }
  } gai_guard{res_list};

  ScopedFd sock_fd;
  RpcError last_connect_err(RpcErrorCode::kUnavailable,
                            "Failed to connect to server");

  for (struct addrinfo *ai = res_list; ai != nullptr; ai = ai->ai_next) {
    if (req.cancel_token.IsCancelled()) {
      return RpcError(RpcErrorCode::kCancelled, "Call cancelled");
    }
    if (req.deadline.has_value() && absl::Now() >= *req.deadline) {
      return RpcError(RpcErrorCode::kDeadlineExceeded,
                      "Deadline exceeded while connecting");
    }

    int fd = ::socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (fd < 0) {
      continue;
    }
    ScopedFd candidate(fd);

    const int flags = ::fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
      ::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    int one = 1;
    ::setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif

    const int conn_rc = ::connect(fd, ai->ai_addr, ai->ai_addrlen);
    if (conn_rc == 0) {
      sock_fd.fd = candidate.fd;
      candidate.fd = -1;
      break;
    }
    if (errno != EINPROGRESS) {
      last_connect_err =
          RpcError(RpcErrorCode::kUnavailable,
                   absl::StrCat("connect() failed: ", std::strerror(errno)));
      continue;
    }

    RpcResult<int> wait_res =
        WaitForSocketEvent(fd, POLLOUT, req.deadline, req.cancel_token);
    if (!wait_res.ok()) {
      if (wait_res.error().code() == RpcErrorCode::kCancelled ||
          wait_res.error().code() == RpcErrorCode::kDeadlineExceeded) {
        return wait_res.error();
      }
      last_connect_err = wait_res.error();
      continue;
    }

    int so_error = 0;
    socklen_t so_len = sizeof(so_error);
    if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_error, &so_len) < 0 ||
        so_error != 0) {
      last_connect_err = RpcError(
          RpcErrorCode::kUnavailable,
          absl::StrCat("connect() failed: ",
                       std::strerror(so_error != 0 ? so_error : errno)));
      continue;
    }

    sock_fd.fd = candidate.fd;
    candidate.fd = -1;
    break;
  }

  if (sock_fd.fd < 0) {
    return last_connect_err;
  }

  // Serialize HTTP/1.1 request wire buffer.
  std::string wire;
  wire.reserve(256 + req.body.size());
  absl::StrAppend(&wire, req.http_method, " ", parsed->path, " HTTP/1.1\r\n");
  if (!req.headers.Has("host")) {
    absl::StrAppend(&wire, "Host: ", parsed->host_header, "\r\n");
  }
  if (!req.headers.Has("connection")) {
    wire += "Connection: close\r\n";
  }
  if (req.http_method == "POST") {
    if (!req.headers.Has("content-type")) {
      wire += "Content-Type: text/plain; charset=utf-8\r\n";
    }
    if (!req.headers.Has("content-length")) {
      absl::StrAppend(&wire, "Content-Length: ", req.body.size(), "\r\n");
    }
  }
  for (const auto &[k, vals] : req.headers.map()) {
    for (const std::string &v : vals) {
      // Reject CR/LF header injection.
      if (k.find_first_of("\r\n") == std::string::npos &&
          v.find_first_of("\r\n") == std::string::npos) {
        absl::StrAppend(&wire, k, ": ", v, "\r\n");
      }
    }
  }
  wire += "\r\n";
  wire += req.body;

  // Send full request buffer.
  size_t sent_offset = 0;
  while (sent_offset < wire.size()) {
    int send_flags = 0;
#ifdef MSG_NOSIGNAL
    send_flags |= MSG_NOSIGNAL;
#endif
    const ssize_t n = ::send(sock_fd.fd, wire.data() + sent_offset,
                             wire.size() - sent_offset, send_flags);
    if (n > 0) {
      sent_offset += static_cast<size_t>(n);
      continue;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      RpcResult<int> wait_res = WaitForSocketEvent(
          sock_fd.fd, POLLOUT, req.deadline, req.cancel_token);
      if (!wait_res.ok()) {
        return wait_res.error();
      }
      continue;
    }
    return RpcError(RpcErrorCode::kUnavailable,
                    absl::StrCat("send() failed: ", std::strerror(errno)));
  }

  // Read HTTP/1.1 response headers and body.
  std::string recv_buf;
  size_t header_end = std::string::npos;

  const auto read_more = [&]() -> RpcResult<bool> {
    char tmp[8192];
    for (;;) {
      const ssize_t n = ::recv(sock_fd.fd, tmp, sizeof(tmp), 0);
      if (n > 0) {
        recv_buf.append(tmp, static_cast<size_t>(n));
        return true;
      }
      if (n == 0) {
        return false; // EOF
      }
      if (errno == EINTR) {
        continue;
      }
      if (errno == EAGAIN || errno == EWOULDBLOCK) {
        RpcResult<int> wait_res = WaitForSocketEvent(
            sock_fd.fd, POLLIN, req.deadline, req.cancel_token);
        if (!wait_res.ok()) {
          return wait_res.error();
        }
        continue;
      }
      return RpcError(RpcErrorCode::kUnavailable,
                      absl::StrCat("recv() failed: ", std::strerror(errno)));
    }
  };

  while ((header_end = recv_buf.find("\r\n\r\n")) == std::string::npos) {
    RpcResult<bool> more = read_more();
    if (!more.ok()) {
      return more.error();
    }
    if (!more.value()) {
      return RpcError(RpcErrorCode::kUnavailable,
                      "Server closed connection before sending HTTP headers");
    }
    if (recv_buf.size() > 256 * 1024) {
      return RpcError(RpcErrorCode::kResourceExhausted,
                      "HTTP response headers exceed 256 KiB");
    }
  }

  SimpleHttpResponse resp;
  const absl::string_view header_block(recv_buf.data(), header_end);
  const std::vector<absl::string_view> lines =
      absl::StrSplit(header_block, "\r\n");
  if (lines.empty() || !absl::StartsWithIgnoreCase(lines[0], "HTTP/")) {
    return RpcError(RpcErrorCode::kInternal, "Malformed HTTP status line");
  }
  const std::vector<absl::string_view> status_parts =
      absl::StrSplit(lines[0], absl::MaxSplits(' ', 2));
  if (status_parts.size() < 2 ||
      !absl::SimpleAtoi(status_parts[1], &resp.status_code)) {
    return RpcError(RpcErrorCode::kInternal, "Malformed HTTP status code");
  }

  for (size_t i = 1; i < lines.size(); ++i) {
    const size_t colon = lines[i].find(':');
    if (colon != absl::string_view::npos) {
      resp.headers.Insert(
          lines[i].substr(0, colon),
          absl::StripAsciiWhitespace(lines[i].substr(colon + 1)));
    }
  }

  size_t cursor = header_end + 4;
  const std::string transfer_encoding = absl::AsciiStrToLower(
      resp.headers.GetJoined("transfer-encoding").value_or(""));
  const bool is_chunked = absl::StrContains(transfer_encoding, "chunked");

  if (resp.status_code == 204 || resp.status_code == 304) {
    return resp;
  }

  if (is_chunked) {
    for (;;) {
      size_t line_end = std::string::npos;
      while ((line_end = recv_buf.find("\r\n", cursor)) == std::string::npos) {
        RpcResult<bool> more = read_more();
        if (!more.ok()) {
          return more.error();
        }
        if (!more.value()) {
          return RpcError(RpcErrorCode::kDataLoss,
                          "Truncated HTTP chunk header");
        }
      }
      absl::string_view size_line(recv_buf.data() + cursor, line_end - cursor);
      const size_t semi = size_line.find(';');
      if (semi != absl::string_view::npos) {
        size_line = size_line.substr(0, semi);
      }
      size_line = absl::StripAsciiWhitespace(size_line);
      uint64_t chunk_size = 0;
      if (size_line.empty()) {
        return RpcError(RpcErrorCode::kInternal, "Empty HTTP chunk length");
      }
      for (char c : size_line) {
        const int digit = skir_internal::HexDigitToInt(c);
        if (digit < 0) {
          return RpcError(RpcErrorCode::kInternal, "Invalid HTTP chunk length");
        }
        chunk_size = (chunk_size << 4) | static_cast<uint64_t>(digit);
      }
      cursor = line_end + 2;
      if (chunk_size == 0) {
        // Consume trailing headers up to final `\r\n`.
        for (;;) {
          size_t trl_end = std::string::npos;
          while ((trl_end = recv_buf.find("\r\n", cursor)) ==
                 std::string::npos) {
            RpcResult<bool> more = read_more();
            if (!more.ok()) {
              return more.error();
            }
            if (!more.value()) {
              return resp;
            }
          }
          if (trl_end == cursor) {
            cursor += 2;
            break;
          }
          const absl::string_view trl_line(recv_buf.data() + cursor,
                                           trl_end - cursor);
          const size_t colon = trl_line.find(':');
          if (colon != absl::string_view::npos) {
            resp.headers.Insert(
                trl_line.substr(0, colon),
                absl::StripAsciiWhitespace(trl_line.substr(colon + 1)));
          }
          cursor = trl_end + 2;
        }
        break;
      }

      while (recv_buf.size() - cursor < chunk_size + 2) {
        RpcResult<bool> more = read_more();
        if (!more.ok()) {
          return more.error();
        }
        if (!more.value()) {
          return RpcError(RpcErrorCode::kDataLoss,
                          "Truncated HTTP chunk payload");
        }
      }
      resp.body.append(recv_buf.data() + cursor,
                       static_cast<size_t>(chunk_size));
      cursor += static_cast<size_t>(chunk_size) + 2;
    }
  } else if (resp.headers.Has("content-length")) {
    uint64_t content_len = 0;
    if (!absl::SimpleAtoi(resp.headers.GetFirst("content-length"),
                          &content_len)) {
      return RpcError(RpcErrorCode::kInternal,
                      "Malformed Content-Length header");
    }
    while (recv_buf.size() - cursor < content_len) {
      RpcResult<bool> more = read_more();
      if (!more.ok()) {
        return more.error();
      }
      if (!more.value()) {
        return RpcError(RpcErrorCode::kDataLoss,
                        "Connection closed before Content-Length bytes read");
      }
    }
    resp.body.assign(recv_buf.data() + cursor,
                     static_cast<size_t>(content_len));
  } else {
    for (;;) {
      RpcResult<bool> more = read_more();
      if (!more.ok()) {
        return more.error();
      }
      if (!more.value()) {
        break;
      }
    }
    resp.body.assign(recv_buf.data() + cursor, recv_buf.size() - cursor);
  }

  return resp;
}

#endif // !_WIN32

} // namespace

SimpleRpcClient::SimpleRpcClient(absl::string_view service_url,
                                 SimpleRpcClientOptions options)
    : service_url_(service_url), options_(std::move(options)) {
  absl::StatusOr<ParsedHttpUrl> parsed = ParseHttpUrl(service_url_, false);
  if (!parsed.ok()) {
    url_error_ = std::string(parsed.status().message());
  }
}

RpcResult<std::string>
SimpleRpcClient::InvokeRawJson(const MethodMetadata &method,
                               absl::string_view request_json,
                               const SimpleCallOptions &call_options) const {
  if (url_error_.has_value()) {
    return RpcError(RpcErrorCode::kInvalidArgument, *url_error_);
  }
  if (call_options.cancel_token.IsCancelled()) {
    return RpcError(RpcErrorCode::kCancelled, "Call cancelled before start");
  }

  absl::optional<absl::Time> effective_deadline = call_options.deadline;
  const absl::optional<absl::Duration> effective_timeout =
      call_options.timeout.has_value() ? call_options.timeout
                                       : options_.default_timeout;
  if (effective_timeout.has_value()) {
    const absl::Time from_timeout = absl::Now() + *effective_timeout;
    effective_deadline = effective_deadline.has_value()
                             ? std::min(*effective_deadline, from_timeout)
                             : from_timeout;
  }

  if (effective_deadline.has_value()) {
    const absl::Duration remaining = *effective_deadline - absl::Now();
    if (remaining <= absl::ZeroDuration()) {
      return RpcError(
          RpcErrorCode::kDeadlineExceeded,
          absl::StrCat("Deadline exceeded before calling ", method.name));
    }
  }

  Headers merged_headers =
      options_.default_headers.OverriddenWith(call_options.headers);

  if (effective_deadline.has_value() && !merged_headers.Has("skir-timeout")) {
    const absl::Duration remaining = *effective_deadline - absl::Now();
    merged_headers.Set("skir-timeout", FormatTimeoutHeader(remaining));
  }

  const std::string envelope =
      absl::StrCat(method.name, ":", method.number, "::", request_json);

  SimpleHttpRequest http_req;
  http_req.http_method = "POST";
  http_req.url = service_url_;
  http_req.headers = std::move(merged_headers);
  http_req.body = envelope;
  http_req.deadline = effective_deadline;
  http_req.cancel_token = call_options.cancel_token;

  RpcResult<SimpleHttpResponse> http_res = options_.transport
                                               ? options_.transport(http_req)
#ifndef _WIN32
                                               : ExecutePosixHttp1(http_req);
#else
                                               : RpcError(
                                                     RpcErrorCode::
                                                         kUnimplemented,
                                                     "Built-in HTTP/1.1 socket "
                                                     "transport is not "
                                                     "available on this "
                                                     "platform; configure "
                                                     "SimpleRpcClientOptions::"
                                                     "transport");
#endif
  if (!http_res.ok()) {
    return std::move(http_res).error();
  }

  const SimpleHttpResponse &resp = http_res.value();
  if (call_options.on_headers) {
    call_options.on_headers(resp.headers);
  }

  if (resp.status_code >= 200 && resp.status_code < 300) {
    return resp.body;
  }

  // Decode structured error code if present (`x-skir-rpc-code` or
  // `skir-status`), otherwise map from HTTP status code.
  RpcErrorCode err_code = HttpStatusToRpcErrorCode(resp.status_code);
  if (resp.headers.Has("x-skir-rpc-code")) {
    if (absl::optional<RpcErrorCode> parsed_code =
            ParseRpcErrorCode(resp.headers.GetFirst("x-skir-rpc-code"))) {
      err_code = *parsed_code;
    }
  } else if (resp.headers.Has("skir-status")) {
    if (absl::optional<RpcErrorCode> parsed_code =
            ParseRpcErrorCode(resp.headers.GetFirst("skir-status"))) {
      err_code = *parsed_code;
    }
  }

  std::string err_msg;
  if (resp.headers.Has("skir-message")) {
    err_msg = DecodeUrlQueryString(resp.headers.GetFirst("skir-message"))
                  .value_or(std::string(resp.headers.GetFirst("skir-message")));
  } else {
    const absl::string_view ct = resp.headers.GetFirst("content-type");
    if (ct.empty() || absl::StartsWithIgnoreCase(ct, "text/plain")) {
      err_msg = resp.body;
    }
  }
  if (err_msg.empty()) {
    err_msg = absl::StrCat("HTTP status ", resp.status_code);
  }

  RpcError err(err_code, err_msg, resp.headers);
  const absl::string_view raw_details_b64 =
      resp.headers.Has("skir-status-details-bin")
          ? resp.headers.GetFirst("skir-status-details-bin")
          : resp.headers.GetFirst("skir-error-details-bin");
  if (!raw_details_b64.empty()) {
    if (absl::optional<std::vector<PackedErrorDetail>> details =
            DecodeErrorDetailsBase64(raw_details_b64)) {
      err = std::move(err).WithPackedDetails(std::move(*details));
    }
  }
  return err;
}

} // namespace service
} // namespace skir

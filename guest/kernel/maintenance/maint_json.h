#pragma once

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <sstream>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

namespace macmony::maint {

inline std::string json_escape(std::string_view s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

class JsonValue {
public:
    using Array = std::vector<JsonValue>;
    using Object = std::vector<std::pair<std::string, JsonValue>>;

    enum class Kind { Null, Bool, Int, Double, String, Array, Object };

    JsonValue() : storage_(std::monostate{}) {}
    JsonValue(std::nullptr_t) : storage_(std::monostate{}) {}
    JsonValue(bool v) : storage_(v) {}
    JsonValue(int v) : storage_(static_cast<int64_t>(v)) {}
    JsonValue(int64_t v) : storage_(v) {}
    JsonValue(uint64_t v) : storage_(static_cast<int64_t>(v)) {}
    JsonValue(double v) : storage_(v) {}
    JsonValue(const char* v) : storage_(std::string(v ? v : "")) {}
    JsonValue(std::string v) : storage_(std::move(v)) {}
    JsonValue(std::string_view v) : storage_(std::string(v)) {}
    JsonValue(Array v) : storage_(std::move(v)) {}
    JsonValue(Object v) : storage_(std::move(v)) {}

    static JsonValue make_array() { return JsonValue(Array{}); }
    static JsonValue make_object() { return JsonValue(Object{}); }

    Kind kind() const {
        return static_cast<Kind>(storage_.index());
    }

    bool is_null() const { return kind() == Kind::Null; }
    bool is_bool() const { return kind() == Kind::Bool; }
    bool is_int() const { return kind() == Kind::Int; }
    bool is_double() const { return kind() == Kind::Double; }
    bool is_number() const { return is_int() || is_double(); }
    bool is_string() const { return kind() == Kind::String; }
    bool is_array() const { return kind() == Kind::Array; }
    bool is_object() const { return kind() == Kind::Object; }

    bool as_bool(bool def = false) const {
        return is_bool() ? std::get<bool>(storage_) : def;
    }

    int64_t as_int(int64_t def = 0) const {
        if (is_int()) return std::get<int64_t>(storage_);
        if (is_double()) return static_cast<int64_t>(std::get<double>(storage_));
        return def;
    }

    double as_double(double def = 0.0) const {
        if (is_double()) return std::get<double>(storage_);
        if (is_int()) return static_cast<double>(std::get<int64_t>(storage_));
        return def;
    }

    const std::string& as_string() const {
        static const std::string kEmpty;
        return is_string() ? std::get<std::string>(storage_) : kEmpty;
    }

    const Array& as_array() const {
        static const Array kEmpty;
        return is_array() ? std::get<Array>(storage_) : kEmpty;
    }

    Array& as_array_mut() {
        return std::get<Array>(storage_);
    }

    const Object& as_object() const {
        static const Object kEmpty;
        return is_object() ? std::get<Object>(storage_) : kEmpty;
    }

    Object& as_object_mut() {
        return std::get<Object>(storage_);
    }

    const JsonValue* find(std::string_view key) const {
        if (!is_object()) return nullptr;
        for (const auto& [k, v] : as_object()) {
            if (k == key) return &v;
        }
        return nullptr;
    }

    JsonValue* find_mut(std::string_view key) {
        if (!is_object()) return nullptr;
        for (auto& [k, v] : as_object_mut()) {
            if (k == key) return &v;
        }
        return nullptr;
    }

    void set(std::string key, JsonValue val) {
        if (!is_object()) storage_ = Object{};
        auto& obj = as_object_mut();
        for (auto& [k, v] : obj) {
            if (k == key) {
                v = std::move(val);
                return;
            }
        }
        obj.emplace_back(std::move(key), std::move(val));
    }

    std::string dump(int indent = -1, bool sort_keys = false) const {
        std::string out;
        dump_into(out, indent, sort_keys, 0);
        return out;
    }

private:
    std::variant<std::monostate, bool, int64_t, double, std::string, Array, Object> storage_;

    static void append_indent(std::string& out, int indent, int depth) {
        if (indent >= 0) {
            out.push_back('\n');
            out.append(static_cast<size_t>(indent * depth), ' ');
        }
    }

    void dump_into(std::string& out, int indent, bool sort_keys, int depth) const {
        switch (kind()) {
            case Kind::Null:
                out += "null";
                break;
            case Kind::Bool:
                out += std::get<bool>(storage_) ? "true" : "false";
                break;
            case Kind::Int:
                out += std::to_string(std::get<int64_t>(storage_));
                break;
            case Kind::Double: {
                double d = std::get<double>(storage_);
                if (!std::isfinite(d)) {
                    out += "null";
                } else {
                    char buf[64];
                    std::snprintf(buf, sizeof(buf), "%.17g", d);
                    out += buf;
                }
                break;
            }
            case Kind::String:
                out.push_back('"');
                out += json_escape(std::get<std::string>(storage_));
                out.push_back('"');
                break;
            case Kind::Array: {
                const auto& arr = std::get<Array>(storage_);
                out.push_back('[');
                if (!arr.empty()) {
                    for (size_t i = 0; i < arr.size(); ++i) {
                        if (i > 0) out.push_back(',');
                        append_indent(out, indent, depth + 1);
                        arr[i].dump_into(out, indent, sort_keys, depth + 1);
                    }
                    append_indent(out, indent, depth);
                }
                out.push_back(']');
                break;
            }
            case Kind::Object: {
                const auto& obj = std::get<Object>(storage_);
                out.push_back('{');
                if (!obj.empty()) {
                    std::vector<size_t> order(obj.size());
                    for (size_t i = 0; i < obj.size(); ++i) order[i] = i;
                    if (sort_keys) {
                        std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
                            return obj[a].first < obj[b].first;
                        });
                    }
                    for (size_t idx = 0; idx < order.size(); ++idx) {
                        if (idx > 0) out.push_back(',');
                        append_indent(out, indent, depth + 1);
                        const auto& [k, v] = obj[order[idx]];
                        out.push_back('"');
                        out += json_escape(k);
                        out += (indent >= 0) ? "\": " : "\":";
                        v.dump_into(out, indent, sort_keys, depth + 1);
                    }
                    append_indent(out, indent, depth);
                }
                out.push_back('}');
                break;
            }
        }
    }
};

namespace detail {

class JsonParser {
public:
    explicit JsonParser(std::string_view input) : s_(input) {}

    bool parse(JsonValue& out, std::string& err) {
        skip_ws();
        if (!parse_value(out, err, 0)) return false;
        skip_ws();
        if (pos_ != s_.size()) {
            err = "trailing characters after JSON value";
            return false;
        }
        return true;
    }

private:
    std::string_view s_;
    size_t pos_ = 0;
    static constexpr int kMaxDepth = 128;

    void skip_ws() {
        while (pos_ < s_.size()) {
            char c = s_[pos_];
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                ++pos_;
            } else {
                break;
            }
        }
    }

    bool parse_value(JsonValue& out, std::string& err, int depth) {
        if (depth > kMaxDepth) {
            err = "JSON nesting depth exceeded";
            return false;
        }
        skip_ws();
        if (pos_ >= s_.size()) {
            err = "unexpected end of JSON";
            return false;
        }
        char c = s_[pos_];
        if (c == '{') return parse_object(out, err, depth + 1);
        if (c == '[') return parse_array(out, err, depth + 1);
        if (c == '"') {
            std::string str;
            if (!parse_string(str, err)) return false;
            out = JsonValue(std::move(str));
            return true;
        }
        if (c == 't' && s_.substr(pos_, 4) == "true") {
            pos_ += 4;
            out = JsonValue(true);
            return true;
        }
        if (c == 'f' && s_.substr(pos_, 5) == "false") {
            pos_ += 5;
            out = JsonValue(false);
            return true;
        }
        if (c == 'n' && s_.substr(pos_, 4) == "null") {
            pos_ += 4;
            out = JsonValue(nullptr);
            return true;
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            return parse_number(out, err);
        }
        err = std::string("unexpected JSON token starting with '") + c + "'";
        return false;
    }

    static void append_utf8(std::string& out, uint32_t cp) {
        if (cp <= 0x7F) {
            out.push_back(static_cast<char>(cp));
        } else if (cp <= 0x7FF) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp <= 0xFFFF) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp <= 0x10FFFF) {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }

    bool parse_hex4(uint32_t& out) {
        if (pos_ + 4 > s_.size()) return false;
        uint32_t v = 0;
        for (int i = 0; i < 4; ++i) {
            char c = s_[pos_++];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(c - 'A' + 10);
            else return false;
        }
        out = v;
        return true;
    }

    bool parse_string(std::string& out, std::string& err) {
        if (pos_ >= s_.size() || s_[pos_] != '"') {
            err = "expected '\"'";
            return false;
        }
        ++pos_;
        out.clear();
        while (pos_ < s_.size()) {
            unsigned char c = static_cast<unsigned char>(s_[pos_++]);
            if (c == '"') return true;
            if (c < 0x20) {
                err = "unescaped control character in JSON string";
                return false;
            }
            if (c == '\\') {
                if (pos_ >= s_.size()) {
                    err = "unterminated escape in JSON string";
                    return false;
                }
                char e = s_[pos_++];
                switch (e) {
                    case '"':  out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/':  out.push_back('/'); break;
                    case 'b':  out.push_back('\b'); break;
                    case 'f':  out.push_back('\f'); break;
                    case 'n':  out.push_back('\n'); break;
                    case 'r':  out.push_back('\r'); break;
                    case 't':  out.push_back('\t'); break;
                    case 'u': {
                        uint32_t cp = 0;
                        if (!parse_hex4(cp)) {
                            err = "invalid \\uXXXX escape in JSON string";
                            return false;
                        }
                        if (cp >= 0xD800 && cp <= 0xDBFF) {
                            if (pos_ + 2 <= s_.size() && s_[pos_] == '\\' && s_[pos_ + 1] == 'u') {
                                pos_ += 2;
                                uint32_t low = 0;
                                if (!parse_hex4(low) || low < 0xDC00 || low > 0xDFFF) {
                                    err = "invalid UTF-16 surrogate pair in JSON string";
                                    return false;
                                }
                                cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                            }
                        }
                        append_utf8(out, cp);
                        break;
                    }
                    default:
                        err = "invalid escape character in JSON string";
                        return false;
                }
            } else {
                out.push_back(static_cast<char>(c));
            }
        }
        err = "unterminated JSON string";
        return false;
    }

    bool parse_number(JsonValue& out, std::string& err) {
        size_t start = pos_;
        if (s_[pos_] == '-') ++pos_;
        if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
            err = "invalid JSON number";
            return false;
        }
        if (s_[pos_] == '0') {
            ++pos_;
        } else {
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        bool is_float = false;
        if (pos_ < s_.size() && s_[pos_] == '.') {
            is_float = true;
            ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
                err = "invalid JSON fractional number";
                return false;
            }
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            is_float = true;
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
                err = "invalid JSON exponent";
                return false;
            }
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        std::string num_str(s_.substr(start, pos_ - start));
        char* endp = nullptr;
        if (!is_float) {
            errno = 0;
            long long v = std::strtoll(num_str.c_str(), &endp, 10);
            if (errno == 0 && endp && *endp == '\0') {
                out = JsonValue(static_cast<int64_t>(v));
                return true;
            }
        }
        errno = 0;
        double d = std::strtod(num_str.c_str(), &endp);
        if (errno != 0 || !endp || *endp != '\0') {
            err = "JSON number out of range";
            return false;
        }
        out = JsonValue(d);
        return true;
    }

    bool parse_array(JsonValue& out, std::string& err, int depth) {
        ++pos_;  // '['
        JsonValue::Array arr;
        skip_ws();
        if (pos_ < s_.size() && s_[pos_] == ']') {
            ++pos_;
            out = JsonValue(std::move(arr));
            return true;
        }
        while (true) {
            JsonValue elem;
            if (!parse_value(elem, err, depth)) return false;
            arr.push_back(std::move(elem));
            skip_ws();
            if (pos_ >= s_.size()) {
                err = "unterminated JSON array";
                return false;
            }
            if (s_[pos_] == ']') {
                ++pos_;
                out = JsonValue(std::move(arr));
                return true;
            }
            if (s_[pos_] != ',') {
                err = "expected ',' or ']' in JSON array";
                return false;
            }
            ++pos_;
        }
    }

    bool parse_object(JsonValue& out, std::string& err, int depth) {
        ++pos_;  // '{'
        JsonValue::Object obj;
        skip_ws();
        if (pos_ < s_.size() && s_[pos_] == '}') {
            ++pos_;
            out = JsonValue(std::move(obj));
            return true;
        }
        while (true) {
            skip_ws();
            std::string key;
            if (!parse_string(key, err)) return false;
            skip_ws();
            if (pos_ >= s_.size() || s_[pos_] != ':') {
                err = "expected ':' after JSON object key";
                return false;
            }
            ++pos_;
            JsonValue val;
            if (!parse_value(val, err, depth)) return false;
            bool replaced = false;
            for (auto& [ek, ev] : obj) {
                if (ek == key) {
                    ev = std::move(val);
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                obj.emplace_back(std::move(key), std::move(val));
            }
            skip_ws();
            if (pos_ >= s_.size()) {
                err = "unterminated JSON object";
                return false;
            }
            if (s_[pos_] == '}') {
                ++pos_;
                out = JsonValue(std::move(obj));
                return true;
            }
            if (s_[pos_] != ',') {
                err = "expected ',' or '}' in JSON object";
                return false;
            }
            ++pos_;
        }
    }
};

}  // namespace detail

inline bool parse_json(std::string_view input, JsonValue& out, std::string& err) {
    detail::JsonParser parser(input);
    return parser.parse(out, err);
}

}  // namespace macmony::maint

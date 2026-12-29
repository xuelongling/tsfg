// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"

#include <cstdint>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

constexpr int32_t JV_NULL = 0;
constexpr int32_t JV_TRUE = 1;
constexpr int32_t JV_FALSE = 2;
constexpr int32_t JV_NUMBER = 3;
constexpr int32_t JV_STRING = 4;
constexpr int32_t JV_ARRAY = 5;
constexpr int32_t JV_OBJECT = 6;

class JsonValue {
 public:
  virtual ~JsonValue() = default;
  virtual int32_t kind() const { return JV_NULL; }
  virtual bool isObject() const { return false; }
  virtual bool isArray() const { return false; }
  virtual int32_t checksum() const { return 1; }
};

class JsonLiteral : public JsonValue {
 public:
  int32_t litKind;
  explicit JsonLiteral(int32_t k) : litKind(k) {}
  int32_t kind() const override { return litKind; }
  int32_t checksum() const override {
    if (litKind == JV_TRUE) return 3;
    if (litKind == JV_FALSE) return 5;
    return 7;
  }
};

class JsonNumber : public JsonValue {
 public:
  std::string raw;
  explicit JsonNumber(std::string r) : raw(std::move(r)) {}
  int32_t kind() const override { return JV_NUMBER; }
  int32_t checksum() const override {
    uint32_t h = 11u;
    for (unsigned char ch : raw) {
      h = h * 31u + static_cast<uint32_t>(ch);
    }
    return static_cast<int32_t>(h);
  }
};

class JsonString : public JsonValue {
 public:
  std::string value;
  explicit JsonString(std::string v) : value(std::move(v)) {}
  int32_t kind() const override { return JV_STRING; }
  int32_t checksum() const override {
    uint32_t h = 17u;
    for (unsigned char ch : value) {
      h = h * 31u + static_cast<uint32_t>(ch);
    }
    return static_cast<int32_t>(h);
  }
};

class JsonArray : public JsonValue {
 public:
  std::vector<JsonValue*> values;
  int32_t kind() const override { return JV_ARRAY; }
  bool isArray() const override { return true; }
  void add(JsonValue* v) { values.push_back(v); }
  int32_t size() const { return static_cast<int32_t>(values.size()); }
  int32_t checksum() const override {
    uint32_t h = 23u + static_cast<uint32_t>(values.size()) * 13u;
    for (JsonValue* v : values) {
      h = h * 31u + static_cast<uint32_t>(v->checksum());
    }
    return static_cast<int32_t>(h);
  }
};

class JsonObject : public JsonValue {
 public:
  std::vector<std::string> names;
  std::vector<JsonValue*> values;
  std::unordered_map<std::string, int32_t> indexMap;

  int32_t kind() const override { return JV_OBJECT; }
  bool isObject() const override { return true; }

  void add(std::string name, JsonValue* v) {
    int32_t idx = static_cast<int32_t>(names.size());
    indexMap[name] = idx;
    names.push_back(std::move(name));
    values.push_back(v);
  }

  int32_t size() const { return static_cast<int32_t>(names.size()); }

  JsonValue* get(const std::string& name) const {
    auto it = indexMap.find(name);
    if (it == indexMap.end()) return nullptr;
    return values[static_cast<size_t>(it->second)];
  }

  int32_t checksum() const override {
    uint32_t h = 29u + static_cast<uint32_t>(names.size()) * 19u;
    for (size_t i = 0; i < names.size(); ++i) {
      for (unsigned char ch : names[i]) {
        h = h * 31u + static_cast<uint32_t>(ch);
      }
      h = h * 31u + static_cast<uint32_t>(values[i]->checksum());
    }
    return static_cast<int32_t>(h);
  }
};

static JsonLiteral JSON_NULL_VAL(JV_NULL);
static JsonLiteral JSON_TRUE_VAL(JV_TRUE);
static JsonLiteral JSON_FALSE_VAL(JV_FALSE);

class JsonPureStringParser {
 public:
  const std::string& input;
  int32_t inputLen;
  int32_t index = -1;
  int32_t current = -1;
  std::string captureBuffer;
  int32_t captureStart = -1;
  bool hasError = false;
  std::vector<std::unique_ptr<JsonValue>> arena;

  explicit JsonPureStringParser(const std::string& in)
      : input(in), inputLen(static_cast<int32_t>(in.size())) {}

  template <typename T, typename... Args>
  T* alloc(Args&&... args) {
    auto p = std::make_unique<T>(std::forward<Args>(args)...);
    T* raw = p.get();
    arena.push_back(std::move(p));
    return raw;
  }

  JsonValue* parse() {
    read();
    skipWhiteSpace();
    JsonValue* result = readValue();
    skipWhiteSpace();
    if (!isEndOfText() || hasError) return nullptr;
    return result;
  }

  JsonValue* readValue() {
    int32_t c = current;
    if (c == 'n') return readNull();
    if (c == 't') return readTrue();
    if (c == 'f') return readFalse();
    if (c == '"') return readString();
    if (c == '[') return readArray();
    if (c == '{') return readObject();
    if (c == '-' || (c >= '0' && c <= '9')) return readNumber();
    hasError = true;
    return nullptr;
  }

  JsonArray* readArray() {
    read();
    JsonArray* arr = alloc<JsonArray>();
    skipWhiteSpace();
    if (readChar(']')) return arr;
    for (;;) {
      skipWhiteSpace();
      JsonValue* v = readValue();
      if (v == nullptr) return nullptr;
      arr->add(v);
      skipWhiteSpace();
      if (!readChar(',')) break;
    }
    if (!readChar(']')) {
      hasError = true;
      return nullptr;
    }
    return arr;
  }

  JsonObject* readObject() {
    read();
    JsonObject* obj = alloc<JsonObject>();
    skipWhiteSpace();
    if (readChar('}')) return obj;
    for (;;) {
      skipWhiteSpace();
      std::string name = readName();
      if (hasError) return nullptr;
      skipWhiteSpace();
      if (!readChar(':')) {
        hasError = true;
        return nullptr;
      }
      skipWhiteSpace();
      JsonValue* v = readValue();
      if (v == nullptr) return nullptr;
      obj->add(std::move(name), v);
      skipWhiteSpace();
      if (!readChar(',')) break;
    }
    if (!readChar('}')) {
      hasError = true;
      return nullptr;
    }
    return obj;
  }

  std::string readName() {
    if (current != '"') {
      hasError = true;
      return "";
    }
    return readStringInternal();
  }

  JsonValue* readNull() {
    read();
    if (!readChar('u') || !readChar('l') || !readChar('l')) {
      hasError = true;
      return nullptr;
    }
    return &JSON_NULL_VAL;
  }

  JsonValue* readTrue() {
    read();
    if (!readChar('r') || !readChar('u') || !readChar('e')) {
      hasError = true;
      return nullptr;
    }
    return &JSON_TRUE_VAL;
  }

  JsonValue* readFalse() {
    read();
    if (!readChar('a') || !readChar('l') || !readChar('s') || !readChar('e')) {
      hasError = true;
      return nullptr;
    }
    return &JSON_FALSE_VAL;
  }

  JsonString* readString() { return alloc<JsonString>(readStringInternal()); }

  std::string readStringInternal() {
    read();
    startCapture();
    while (current != '"') {
      if (current == '\\') {
        pauseCapture();
        readEscape();
        startCapture();
      } else if (current < 32) {
        hasError = true;
        return "";
      } else {
        read();
      }
    }
    std::string str = endCapture();
    read();
    return str;
  }

  void readEscape() {
    read();
    switch (current) {
      case '"': captureBuffer.push_back('"'); break;
      case '/': captureBuffer.push_back('/'); break;
      case '\\': captureBuffer.push_back('\\'); break;
      case 'b': captureBuffer.push_back('\b'); break;
      case 'f': captureBuffer.push_back('\f'); break;
      case 'n': captureBuffer.push_back('\n'); break;
      case 'r': captureBuffer.push_back('\r'); break;
      case 't': captureBuffer.push_back('\t'); break;
      default: hasError = true; return;
    }
    read();
  }

  JsonNumber* readNumber() {
    startCapture();
    readChar('-');
    int32_t firstDigit = current;
    if (!readDigit()) {
      hasError = true;
      return nullptr;
    }
    if (firstDigit != '0') {
      while (readDigit()) {}
    }
    readFraction();
    readExponent();
    return alloc<JsonNumber>(endCapture());
  }

  bool readFraction() {
    if (!readChar('.')) return false;
    if (!readDigit()) {
      hasError = true;
      return false;
    }
    while (readDigit()) {}
    return true;
  }

  bool readExponent() {
    if (!readChar('e') && !readChar('E')) return false;
    if (!readChar('+')) readChar('-');
    if (!readDigit()) {
      hasError = true;
      return false;
    }
    while (readDigit()) {}
    return true;
  }

  bool readChar(int32_t ch) {
    if (current != ch) return false;
    read();
    return true;
  }

  bool readDigit() {
    if (current < '0' || current > '9') return false;
    read();
    return true;
  }

  void skipWhiteSpace() {
    while (current == ' ' || current == '\t' || current == '\n' || current == '\r') {
      read();
    }
  }

  void read() {
    index += 1;
    if (index < inputLen) {
      current = static_cast<unsigned char>(input[static_cast<size_t>(index)]);
    } else {
      current = -1;
    }
  }

  void startCapture() { captureStart = index; }

  void pauseCapture() {
    int32_t end = index;
    if (captureStart >= 0 && end > captureStart) {
      captureBuffer.append(input, static_cast<size_t>(captureStart), static_cast<size_t>(end - captureStart));
    }
    captureStart = -1;
  }

  std::string endCapture() {
    int32_t end = index;
    std::string captured;
    if (!captureBuffer.empty()) {
      if (captureStart >= 0 && end > captureStart) {
        captureBuffer.append(input, static_cast<size_t>(captureStart), static_cast<size_t>(end - captureStart));
      }
      captured = std::move(captureBuffer);
      captureBuffer.clear();
    } else if (captureStart >= 0 && end > captureStart) {
      captured = input.substr(static_cast<size_t>(captureStart), static_cast<size_t>(end - captureStart));
    }
    captureStart = -1;
    return captured;
  }

  bool isEndOfText() const { return current == -1; }
};

static const std::string& getJsonPayload() {
  static const std::string payload = []() {
    const std::string recA =
        "{\"type\":\"Feature\",\"id\":101,\"active\":true,\"retired\":false,\"meta\":null,"
        "\"name\":\"sector\\talpha\\n\\\"core\\\"\",\"geometry\":{\"type\":\"Polygon\","
        "\"coordinates\":[[[-122.4194,37.7749,1.25e2],[-122.4089,37.7812,-0.5e1],[-122.3991,37.7695,0]]]},"
        "\"properties\":{\"score\":98.625,\"rank\":1,\"tags\":[\"fast\",\"pure\",\"awfy/json\"]}}";
    const std::string recB =
        "{\"type\":\"Feature\",\"id\":202,\"active\":false,\"retired\":true,\"meta\":{\"nested\":[1,2,3,true,false,null]},"
        "\"name\":\"sector\\\\beta\\/edge\",\"geometry\":{\"type\":\"LineString\","
        "\"coordinates\":[[13.4050,52.5200,3.14159e0],[2.3522,48.8566,-42.125]]},"
        "\"properties\":{\"score\":-17.5,\"rank\":2,\"tags\":[\"parser\",\"descent\",\"deterministic\"]}}";
    std::string out = "{\"type\":\"FeatureCollection\",\"version\":1,\"features\":[";
    for (int32_t i = 0; i < 32; ++i) {
      if (i > 0) out.push_back(',');
      out.append(recA);
      out.push_back(',');
      out.append(recB);
    }
    out.append("]}");
    return out;
  }();
  return payload;
}

}  // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner < 1 ? 1 : inner;
  const std::string& payload = getJsonPayload();
  uint32_t checksum = 0;
  for (int32_t i = 0; i < iters; ++i) {
    JsonPureStringParser parser(payload);
    JsonValue* root = parser.parse();
    if (root == nullptr || !root->isObject()) return -1;
    auto* obj = static_cast<JsonObject*>(root);
    if (obj->size() != 3) return -1;
    JsonValue* feats = obj->get("features");
    if (feats == nullptr || !feats->isArray()) return -1;
    auto* arr = static_cast<JsonArray*>(feats);
    if (arr->size() != 64) return -1;
    checksum = checksum * 31u + static_cast<uint32_t>(root->checksum());
  }
  return static_cast<int32_t>(checksum);
}

TSFG_BENCH_MAIN(bench_main)

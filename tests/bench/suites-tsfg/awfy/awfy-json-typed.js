// SPDX-License-Identifier: MIT
// Pure-JS recursive-descent JSON parser (idiomatic JS string counterpart for awfy-json.ts, no StringView shim).

const JV_NULL = 0;
const JV_TRUE = 1;
const JV_FALSE = 2;
const JV_NUMBER = 3;
const JV_STRING = 4;
const JV_ARRAY = 5;
const JV_OBJECT = 6;

class JsonValue {
  kind() {
    return JV_NULL;
  }

  isObject() {
    return false;
  }

  isArray() {
    return false;
  }

  size() {
    return 0;
  }

  getField(_name) {
    return null;
  }

  checksum() {
    return 1;
  }
}

class JsonLiteral extends JsonValue {
  constructor(k) {
    super();
    this.litKind = k;
  }

  kind() {
    return this.litKind;
  }

  checksum() {
    if (this.litKind === JV_TRUE) return 3;
    if (this.litKind === JV_FALSE) return 5;
    return 7;
  }
}

class JsonNumber extends JsonValue {
  constructor(raw) {
    super();
    this.raw = raw;
  }

  kind() {
    return JV_NUMBER;
  }

  checksum() {
    const raw = this.raw;
    const n = raw.length;
    let h = 11;
    for (let i = 0; i < n; i = i + 1) {
      h = (Math.imul(h, 31) + raw.charCodeAt(i)) | 0;
    }
    return h;
  }
}

class JsonString extends JsonValue {
  constructor(value) {
    super();
    this.value = value;
  }

  kind() {
    return JV_STRING;
  }

  checksum() {
    const value = this.value;
    const n = value.length;
    let h = 17;
    for (let i = 0; i < n; i = i + 1) {
      h = (Math.imul(h, 31) + value.charCodeAt(i)) | 0;
    }
    return h;
  }
}

class JsonArray extends JsonValue {
  constructor() {
    super();
    this.values = [];
  }

  kind() {
    return JV_ARRAY;
  }

  isArray() {
    return true;
  }

  add(v) {
    this.values.push(v);
  }

  size() {
    return this.values.length;
  }

  get(idx) {
    return this.values[idx];
  }

  checksum() {
    const values = this.values;
    const n = values.length;
    let h = (23 + n * 13) | 0;
    for (let i = 0; i < n; i = i + 1) {
      h = (Math.imul(h, 31) + values[i].checksum()) | 0;
    }
    return h;
  }
}

class JsonObject extends JsonValue {
  constructor() {
    super();
    this.names = [];
    this.values = [];
    this.indexMap = new Map();
  }

  kind() {
    return JV_OBJECT;
  }

  isObject() {
    return true;
  }

  add(name, v) {
    const idx = this.names.length;
    this.indexMap.set(name, idx);
    this.names.push(name);
    this.values.push(v);
  }

  size() {
    return this.names.length;
  }

  getField(name) {
    const idx = this.indexMap.get(name);
    if (idx === undefined) {
      return null;
    }
    return this.values[idx];
  }

  checksum() {
    const names = this.names;
    const values = this.values;
    const n = names.length;
    let h = (29 + n * 19) | 0;
    for (let i = 0; i < n; i = i + 1) {
      const k = names[i];
      const kn = k.length;
      for (let j = 0; j < kn; j = j + 1) {
        h = (Math.imul(h, 31) + k.charCodeAt(j)) | 0;
      }
      h = (Math.imul(h, 31) + values[i].checksum()) | 0;
    }
    return h;
  }
}

const JSON_NULL_VAL = new JsonLiteral(JV_NULL);
const JSON_TRUE_VAL = new JsonLiteral(JV_TRUE);
const JSON_FALSE_VAL = new JsonLiteral(JV_FALSE);

class JsonPureStringParser {
  constructor(input) {
    this.input = input;
    this.inputLen = input.length;
    this.index = -1;
    this.current = -1;
    this.captureBuffer = "";
    this.captureStart = -1;
    this.hasError = false;
  }

  parse() {
    this.read();
    this.skipWhiteSpace();
    const result = this.readValue();
    this.skipWhiteSpace();
    if (!this.isEndOfText() || this.hasError) {
      return null;
    }
    return result;
  }

  readValue() {
    const c = this.current;
    if (c === 110) return this.readNull(); // 'n'
    if (c === 116) return this.readTrue(); // 't'
    if (c === 102) return this.readFalse(); // 'f'
    if (c === 34) return this.readString(); // '"'
    if (c === 91) return this.readArray(); // '['
    if (c === 123) return this.readObject(); // '{'
    if (c === 45 || (c >= 48 && c <= 57)) return this.readNumber();
    this.hasError = true;
    return null;
  }

  readArray() {
    this.read();
    const arr = new JsonArray();
    this.skipWhiteSpace();
    if (this.readChar(93)) { // ']'
      return arr;
    }
    while (true) {
      this.skipWhiteSpace();
      const v = this.readValue();
      if (v === null) {
        return null;
      }
      arr.add(v);
      this.skipWhiteSpace();
      if (!this.readChar(44)) { // ','
        break;
      }
    }
    if (!this.readChar(93)) { // ']'
      this.hasError = true;
      return null;
    }
    return arr;
  }

  readObject() {
    this.read();
    const obj = new JsonObject();
    this.skipWhiteSpace();
    if (this.readChar(125)) { // '}'
      return obj;
    }
    while (true) {
      this.skipWhiteSpace();
      const name = this.readName();
      if (this.hasError) {
        return null;
      }
      this.skipWhiteSpace();
      if (!this.readChar(58)) { // ':'
        this.hasError = true;
        return null;
      }
      this.skipWhiteSpace();
      const v = this.readValue();
      if (v === null) {
        return null;
      }
      obj.add(name, v);
      this.skipWhiteSpace();
      if (!this.readChar(44)) { // ','
        break;
      }
    }
    if (!this.readChar(125)) { // '}'
      this.hasError = true;
      return null;
    }
    return obj;
  }

  readName() {
    if (this.current !== 34) { // '"'
      this.hasError = true;
      return "";
    }
    return this.readStringInternal();
  }

  readNull() {
    this.read();
    if (!this.readChar(117) || !this.readChar(108) || !this.readChar(108)) {
      this.hasError = true;
      return null;
    }
    return JSON_NULL_VAL;
  }

  readTrue() {
    this.read();
    if (!this.readChar(114) || !this.readChar(117) || !this.readChar(101)) {
      this.hasError = true;
      return null;
    }
    return JSON_TRUE_VAL;
  }

  readFalse() {
    this.read();
    if (!this.readChar(97) || !this.readChar(108) || !this.readChar(115) || !this.readChar(101)) {
      this.hasError = true;
      return null;
    }
    return JSON_FALSE_VAL;
  }

  readString() {
    return new JsonString(this.readStringInternal());
  }

  readStringInternal() {
    const input = this.input;
    const len = this.inputLen;
    let idx = this.index + 1;
    this.captureStart = idx;
    while (idx < len) {
      const c = input.charCodeAt(idx);
      if (c === 34) { // '"'
        this.index = idx;
        this.current = 34;
        const str = this.endCapture();
        this.read();
        return str;
      }
      if (c === 92) { // '\\'
        this.index = idx;
        this.current = 92;
        this.pauseCapture();
        this.readEscape();
        idx = this.index;
        this.captureStart = idx;
      } else if (c < 32) {
        this.index = idx;
        this.current = c;
        this.hasError = true;
        return "";
      } else {
        idx = idx + 1;
      }
    }
    this.index = idx;
    this.current = -1;
    this.hasError = true;
    return "";
  }

  readEscape() {
    this.read();
    const c = this.current;
    if (c === 34) {
      this.captureBuffer = this.captureBuffer + '"';
    } else if (c === 47) {
      this.captureBuffer = this.captureBuffer + "/";
    } else if (c === 92) {
      this.captureBuffer = this.captureBuffer + "\\";
    } else if (c === 98) {
      this.captureBuffer = this.captureBuffer + "\b";
    } else if (c === 102) {
      this.captureBuffer = this.captureBuffer + "\f";
    } else if (c === 110) {
      this.captureBuffer = this.captureBuffer + "\n";
    } else if (c === 114) {
      this.captureBuffer = this.captureBuffer + "\r";
    } else if (c === 116) {
      this.captureBuffer = this.captureBuffer + "\t";
    } else {
      this.hasError = true;
      return;
    }
    this.read();
  }

  readNumber() {
    this.startCapture();
    this.readChar(45); // '-'
    const firstDigit = this.current;
    if (!this.readDigit()) {
      this.hasError = true;
      return null;
    }
    if (firstDigit !== 48) { // '0'
      while (this.readDigit()) {}
    }
    this.readFraction();
    this.readExponent();
    return new JsonNumber(this.endCapture());
  }

  readFraction() {
    if (!this.readChar(46)) { // '.'
      return false;
    }
    if (!this.readDigit()) {
      this.hasError = true;
      return false;
    }
    while (this.readDigit()) {}
    return true;
  }

  readExponent() {
    if (!this.readChar(101) && !this.readChar(69)) { // 'e' or 'E'
      return false;
    }
    if (!this.readChar(43)) { // '+'
      this.readChar(45); // '-'
    }
    if (!this.readDigit()) {
      this.hasError = true;
      return false;
    }
    while (this.readDigit()) {}
    return true;
  }

  readChar(ch) {
    if (this.current !== ch) {
      return false;
    }
    this.read();
    return true;
  }

  readDigit() {
    if (this.current < 48 || this.current > 57) {
      return false;
    }
    this.read();
    return true;
  }

  skipWhiteSpace() {
    const input = this.input;
    const len = this.inputLen;
    let idx = this.index;
    let c = this.current;
    while (c === 32 || c === 9 || c === 10 || c === 13) {
      idx = idx + 1;
      c = idx < len ? input.charCodeAt(idx) : -1;
    }
    this.index = idx;
    this.current = c;
  }

  read() {
    const idx = this.index + 1;
    this.index = idx;
    if (idx < this.inputLen) {
      this.current = this.input.charCodeAt(idx);
    } else {
      this.current = -1;
    }
  }

  startCapture() {
    this.captureStart = this.index;
  }

  pauseCapture() {
    const end = this.index;
    if (this.captureStart >= 0 && end > this.captureStart) {
      this.captureBuffer = this.captureBuffer + this.input.slice(this.captureStart, end);
    }
    this.captureStart = -1;
  }

  endCapture() {
    const end = this.index;
    let captured = "";
    if (this.captureBuffer.length > 0) {
      if (this.captureStart >= 0 && end > this.captureStart) {
        captured = this.captureBuffer + this.input.slice(this.captureStart, end);
      } else {
        captured = this.captureBuffer;
      }
      this.captureBuffer = "";
    } else if (this.captureStart >= 0 && end > this.captureStart) {
      captured = this.input.slice(this.captureStart, end);
    }
    this.captureStart = -1;
    return captured;
  }

  isEndOfText() {
    return this.current === -1;
  }
}

let cachedPayload = "";

function buildJsonPayload() {
  const recA =
    '{"type":"Feature","id":101,"active":true,"retired":false,"meta":null,' +
    '"name":"sector\\talpha\\n\\"core\\"","geometry":{"type":"Polygon",' +
    '"coordinates":[[[-122.4194,37.7749,1.25e2],[-122.4089,37.7812,-0.5e1],[-122.3991,37.7695,0]]]},' +
    '"properties":{"score":98.625,"rank":1,"tags":["fast","pure","awfy/json"]}}';
  const recB =
    '{"type":"Feature","id":202,"active":false,"retired":true,"meta":{"nested":[1,2,3,true,false,null]},' +
    '"name":"sector\\\\beta\\/edge","geometry":{"type":"LineString",' +
    '"coordinates":[[13.4050,52.5200,3.14159e0],[2.3522,48.8566,-42.125]]},' +
    '"properties":{"score":-17.5,"rank":2,"tags":["parser","descent","deterministic"]}}';
  const parts = ['{"type":"FeatureCollection","version":1,"features":['];
  for (let i = 0; i < 32; i = i + 1) {
    if (i > 0) {
      parts.push(",");
    }
    parts.push(recA);
    parts.push(",");
    parts.push(recB);
  }
  parts.push("]}");
  return parts.join("");
}

function getJsonPayload() {
  if (cachedPayload.length === 0) {
    cachedPayload = buildJsonPayload();
  }
  return cachedPayload;
}

export function main(inner) {
  const iters = inner < 1 ? 1 : (inner | 0);
  const payload = getJsonPayload();
  let checksum = 0;
  for (let i = 0; i < iters; i = i + 1) {
    const parser = new JsonPureStringParser(payload);
    const root = parser.parse();
    if (root === null || !root.isObject()) {
      return -1;
    }
    if (root.size() !== 3) {
      return -1;
    }
    const feats = root.getField("features");
    if (feats === null || !feats.isArray()) {
      return -1;
    }
    if (feats.size() !== 64) {
      return -1;
    }
    checksum = (Math.imul(checksum, 31) + root.checksum()) | 0;
  }
  return checksum | 0;
}

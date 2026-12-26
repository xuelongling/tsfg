// SPDX-License-Identifier: MIT
// @bench-id: awfy-json
// @bench-suite: awfy
// @bench-default-inner: 1
// @bench-fuel: 500000000

const JV_NULL: i32 = 0;
const JV_TRUE: i32 = 1;
const JV_FALSE: i32 = 2;
const JV_NUMBER: i32 = 3;
const JV_STRING: i32 = 4;
const JV_ARRAY: i32 = 5;
const JV_OBJECT: i32 = 6;

class JsonValue {
  kind(): i32 {
    return JV_NULL;
  }

  isObject(): bool {
    return false;
  }

  isArray(): bool {
    return false;
  }

  size(): i32 {
    return 0;
  }

  getField(name: string): JsonValue | null {
    return null;
  }

  checksum(): i32 {
    return 1;
  }
}

class JsonLiteral extends JsonValue {
  litKind: i32;

  constructor(k: i32) {
    super();
    this.litKind = k;
  }

  override kind(): i32 {
    return this.litKind;
  }

  override checksum(): i32 {
    if (this.litKind === JV_TRUE) { return 3; }
    if (this.litKind === JV_FALSE) { return 5; }
    return 7;
  }
}

class JsonNumber extends JsonValue {
  raw: string;

  constructor(raw: string) {
    super();
    this.raw = raw;
  }

  override kind(): i32 {
    return JV_NUMBER;
  }

  override checksum(): i32 {
    const sv: StringView = stringView(this.raw);
    const n: u32 = sv.byteLength;
    let h: i32 = 11;
    for (let i: u32 = 0; i < n; i = i + 1) {
      h = wrapI32(Math.imul(h, 31) + toI32(sv.byteAt(i)));
    }
    return h;
  }
}

class JsonString extends JsonValue {
  value: string;

  constructor(value: string) {
    super();
    this.value = value;
  }

  override kind(): i32 {
    return JV_STRING;
  }

  override checksum(): i32 {
    const sv: StringView = stringView(this.value);
    const n: u32 = sv.byteLength;
    let h: i32 = 17;
    for (let i: u32 = 0; i < n; i = i + 1) {
      h = wrapI32(Math.imul(h, 31) + toI32(sv.byteAt(i)));
    }
    return h;
  }
}

class JsonArray extends JsonValue {
  values: JsonValue[];

  constructor() {
    super();
    this.values = [];
  }

  override kind(): i32 {
    return JV_ARRAY;
  }

  override isArray(): bool {
    return true;
  }

  add(v: JsonValue): void {
    this.values.push(v);
  }

  override size(): i32 {
    return toI32(this.values.length);
  }

  get(idx: i32): JsonValue {
    return this.values[idx];
  }

  override checksum(): i32 {
    const n: i32 = toI32(this.values.length);
    let h: i32 = wrapI32(23 + n * 13);
    for (let i: i32 = 0; i < n; i = i + 1) {
      h = wrapI32(Math.imul(h, 31) + this.values[i].checksum());
    }
    return h;
  }
}

class JsonObject extends JsonValue {
  names: string[];
  values: JsonValue[];
  indexMap: Map<string, i32>;

  constructor() {
    super();
    this.names = [];
    this.values = [];
    this.indexMap = new Map<string, i32>();
  }

  override kind(): i32 {
    return JV_OBJECT;
  }

  override isObject(): bool {
    return true;
  }

  add(name: string, v: JsonValue): void {
    const idx: i32 = toI32(this.names.length);
    this.indexMap.set(name, idx);
    this.names.push(name);
    this.values.push(v);
  }

  override size(): i32 {
    return toI32(this.names.length);
  }

  override getField(name: string): JsonValue | null {
    const idx = this.indexMap.get(name);
    if (idx === undefined) {
      return null;
    }
    return this.values[idx];
  }

  override checksum(): i32 {
    const n: i32 = toI32(this.names.length);
    let h: i32 = wrapI32(29 + n * 19);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const k: string = this.names[i];
      const kv: StringView = stringView(k);
      const kn: u32 = kv.byteLength;
      for (let j: u32 = 0; j < kn; j = j + 1) {
        h = wrapI32(Math.imul(h, 31) + toI32(kv.byteAt(j)));
      }
      h = wrapI32(Math.imul(h, 31) + this.values[i].checksum());
    }
    return h;
  }
}

const JSON_NULL_VAL: JsonLiteral = new JsonLiteral(JV_NULL);
const JSON_TRUE_VAL: JsonLiteral = new JsonLiteral(JV_TRUE);
const JSON_FALSE_VAL: JsonLiteral = new JsonLiteral(JV_FALSE);

class JsonPureStringParser {
  input: string;
  inputLen: i32;
  index: i32;
  current: i32;
  captureBuffer: string;
  captureStart: i32;
  hasError: bool;

  constructor(input: string) {
    this.input = input;
    this.inputLen = toI32(input.length);
    this.index = -1;
    this.current = -1;
    this.captureBuffer = "";
    this.captureStart = -1;
    this.hasError = false;
  }

  parse(): JsonValue | null {
    this.read();
    this.skipWhiteSpace();
    const result: JsonValue | null = this.readValue();
    this.skipWhiteSpace();
    if (!this.isEndOfText() || this.hasError) {
      return null;
    }
    return result;
  }

  readValue(): JsonValue | null {
    const c: i32 = this.current;
    if (c === 110) { return this.readNull(); } // 'n'
    if (c === 116) { return this.readTrue(); } // 't'
    if (c === 102) { return this.readFalse(); } // 'f'
    if (c === 34) { return this.readString(); } // '"'
    if (c === 91) { return this.readArray(); } // '['
    if (c === 123) { return this.readObject(); } // '{'
    if (c === 45 || (c >= 48 && c <= 57)) { return this.readNumber(); }
    this.hasError = true;
    return null;
  }

  readArray(): JsonArray | null {
    this.read();
    const arr: JsonArray = new JsonArray();
    this.skipWhiteSpace();
    if (this.readChar(93)) { // ']'
      return arr;
    }
    while (true) {
      this.skipWhiteSpace();
      const v: JsonValue | null = this.readValue();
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

  readObject(): JsonObject | null {
    this.read();
    const obj: JsonObject = new JsonObject();
    this.skipWhiteSpace();
    if (this.readChar(125)) { // '}'
      return obj;
    }
    while (true) {
      this.skipWhiteSpace();
      const name: string = this.readName();
      if (this.hasError) {
        return null;
      }
      this.skipWhiteSpace();
      if (!this.readChar(58)) { // ':'
        this.hasError = true;
        return null;
      }
      this.skipWhiteSpace();
      const v: JsonValue | null = this.readValue();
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

  readName(): string {
    if (this.current !== 34) { // '"'
      this.hasError = true;
      return "";
    }
    return this.readStringInternal();
  }

  readNull(): JsonValue | null {
    this.read();
    if (!this.readChar(117) || !this.readChar(108) || !this.readChar(108)) {
      this.hasError = true;
      return null;
    }
    return JSON_NULL_VAL;
  }

  readTrue(): JsonValue | null {
    this.read();
    if (!this.readChar(114) || !this.readChar(117) || !this.readChar(101)) {
      this.hasError = true;
      return null;
    }
    return JSON_TRUE_VAL;
  }

  readFalse(): JsonValue | null {
    this.read();
    if (!this.readChar(97) || !this.readChar(108) || !this.readChar(115) || !this.readChar(101)) {
      this.hasError = true;
      return null;
    }
    return JSON_FALSE_VAL;
  }

  readString(): JsonString {
    return new JsonString(this.readStringInternal());
  }

  readStringInternal(): string {
    this.read();
    this.startCapture();
    while (this.current !== 34) { // '"'
      if (this.current === 92) { // '\\'
        this.pauseCapture();
        this.readEscape();
        this.startCapture();
      } else if (this.current < 32) {
        this.hasError = true;
        return "";
      } else {
        const sv: StringView = stringView(this.input);
        const len: i32 = this.inputLen;
        let idx: i32 = this.index + 1;
        let cur: i32 = -1;
        while (idx < len) {
          const b: i32 = toI32(sv.byteAt(toU32(idx)));
          cur = b;
          if (b === 34 || b === 92 || b < 32) {
            break;
          }
          idx = idx + 1;
        }
        if (idx >= len) {
          this.index = len;
          this.current = -1;
          this.hasError = true;
          return "";
        }
        this.index = idx;
        this.current = cur;
      }
    }
    const str: string = this.endCapture();
    this.read();
    return str;
  }

  readEscape(): void {
    this.read();
    const c: i32 = this.current;
    if (c === 34) {
      this.captureBuffer = this.captureBuffer + "\"";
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

  readNumber(): JsonNumber | null {
    this.startCapture();
    this.readChar(45); // '-'
    const firstDigit: i32 = this.current;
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

  readFraction(): bool {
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

  readExponent(): bool {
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

  readChar(ch: i32): bool {
    if (this.current !== ch) {
      return false;
    }
    this.read();
    return true;
  }

  readDigit(): bool {
    if (this.current < 48 || this.current > 57) {
      return false;
    }
    this.read();
    return true;
  }

  skipWhiteSpace(): void {
    if (this.current === 32 || this.current === 9 || this.current === 10 || this.current === 13) {
      const sv: StringView = stringView(this.input);
      const len: i32 = this.inputLen;
      let idx: i32 = this.index + 1;
      let cur: i32 = -1;
      while (idx < len) {
        const b: i32 = toI32(sv.byteAt(toU32(idx)));
        if (b !== 32 && b !== 9 && b !== 10 && b !== 13) {
          cur = b;
          break;
        }
        idx = idx + 1;
      }
      this.index = idx;
      this.current = cur;
    }
  }

  read(): void {
    this.index = this.index + 1;
    if (this.index < this.inputLen) {
      const sv: StringView = stringView(this.input);
      this.current = toI32(sv.byteAt(toU32(this.index)));
    } else {
      this.current = -1;
    }
  }

  startCapture(): void {
    this.captureStart = this.index;
  }

  pauseCapture(): void {
    const end: i32 = this.current === -1 ? this.index : this.index;
    if (this.captureStart >= 0 && end > this.captureStart) {
      this.captureBuffer = this.captureBuffer + this.input.slice(this.captureStart, end);
    }
    this.captureStart = -1;
  }

  endCapture(): string {
    const end: i32 = this.index;
    let captured: string = "";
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

  isEndOfText(): bool {
    return this.current === -1;
  }
}

let cachedPayload: string = "";

function buildJsonPayload(): string {
  const recA: string =
    "{\"type\":\"Feature\",\"id\":101,\"active\":true,\"retired\":false,\"meta\":null," +
    "\"name\":\"sector\\talpha\\n\\\"core\\\"\",\"geometry\":{\"type\":\"Polygon\"," +
    "\"coordinates\":[[[-122.4194,37.7749,1.25e2],[-122.4089,37.7812,-0.5e1],[-122.3991,37.7695,0]]]}," +
    "\"properties\":{\"score\":98.625,\"rank\":1,\"tags\":[\"fast\",\"pure\",\"awfy/json\"]}}";
  const recB: string =
    "{\"type\":\"Feature\",\"id\":202,\"active\":false,\"retired\":true,\"meta\":{\"nested\":[1,2,3,true,false,null]}," +
    "\"name\":\"sector\\\\beta\\/edge\",\"geometry\":{\"type\":\"LineString\"," +
    "\"coordinates\":[[13.4050,52.5200,3.14159e0],[2.3522,48.8566,-42.125]]}," +
    "\"properties\":{\"score\":-17.5,\"rank\":2,\"tags\":[\"parser\",\"descent\",\"deterministic\"]}}";
  const parts: string[] = [];
  parts.push("{\"type\":\"FeatureCollection\",\"version\":1,\"features\":[");
  for (let i: i32 = 0; i < 32; i = i + 1) {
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

function getJsonPayload(): string {
  if (toI32(cachedPayload.length) === 0) {
    cachedPayload = buildJsonPayload();
  }
  return cachedPayload;
}

export function main(inner: i32): i32 {
  const iters: i32 = inner < 1 ? 1 : inner;
  const payload: string = getJsonPayload();
  let checksum: i32 = 0;
  for (let i: i32 = 0; i < iters; i = i + 1) {
    const parser: JsonPureStringParser = new JsonPureStringParser(payload);
    const root: JsonValue | null = parser.parse();
    if (root === null || !root.isObject()) {
      return -1;
    }
    if (root.size() !== 3) {
      return -1;
    }
    const feats: JsonValue | null = root.getField("features");
    if (feats === null || !feats.isArray()) {
      return -1;
    }
    if (feats.size() !== 64) {
      return -1;
    }
    checksum = wrapI32(Math.imul(checksum, 31) + root.checksum());
  }
  return checksum;
}

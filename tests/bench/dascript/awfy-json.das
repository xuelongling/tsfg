// SPDX-License-Identifier: MIT
// @bench-id: awfy-json
// @bench-suite: awfy
// @bench-default-inner: 1
options gen2

require strings

let JV_NULL = 0
let JV_TRUE = 1
let JV_FALSE = 2
let JV_NUMBER = 3
let JV_STRING = 4
let JV_ARRAY = 5
let JV_OBJECT = 6

class JsonValue {
    def kind() : int { return JV_NULL; }
    def is_object() : bool { return false; }
    def is_array() : bool { return false; }
    def size() : int { return 0; }
    def get_field(name : string) : JsonValue? { return null; }
    def checksum() : int { return 1; }
}

class JsonLiteral : JsonValue {
    lit_kind : int
    def JsonLiteral(k : int) { lit_kind = k; }
    def override kind() : int { return lit_kind; }
    def override checksum() : int {
        if (lit_kind == JV_TRUE) { return 3; }
        if (lit_kind == JV_FALSE) { return 5; }
        return 7
    }
}

class JsonNumber : JsonValue {
    raw : string
    def JsonNumber(r : string) { raw = r; }
    def override kind() : int { return JV_NUMBER; }
    def override checksum() : int {
        let n = length(raw)
        var h = 11
        for (i in range(n)) {
            h = h * 31 + character_at(raw, i)
        }
        return h
    }
}

class JsonString : JsonValue {
    val : string
    def JsonString(v : string) { val = v; }
    def override kind() : int { return JV_STRING; }
    def override checksum() : int {
        let n = length(val)
        var h = 17
        for (i in range(n)) {
            h = h * 31 + character_at(val, i)
        }
        return h
    }
}

class JsonArray : JsonValue {
    values : array<JsonValue?>
    def override kind() : int { return JV_ARRAY; }
    def override is_array() : bool { return true; }
    def add(var v : JsonValue?) { push(values, v); }
    def override size() : int { return length(values); }
    def override checksum() : int {
        let n = length(values)
        var h = 23 + n * 13
        for (i in range(n)) {
            h = h * 31 + values[i]->checksum()
        }
        return h
    }
}

class JsonObject : JsonValue {
    names : array<string>
    values : array<JsonValue?>
    index_map : table<string; int>
    def override kind() : int { return JV_OBJECT; }
    def override is_object() : bool { return true; }
    def add(name : string; var v : JsonValue?) {
        let idx = length(names)
        unsafe(index_map[name]) = idx
        push(names, name)
        push(values, v)
    }
    def override size() : int { return length(names); }
    def override get_field(name : string) : JsonValue? {
        if (!key_exists(index_map, name)) {
            return null
        }
        return values[unsafe(index_map[name])]
    }
    def override checksum() : int {
        let n = length(names)
        var h = 29 + n * 19
        for (i in range(n)) {
            let k = names[i]
            let kn = length(k)
            for (j in range(kn)) {
                h = h * 31 + character_at(k, j)
            }
            h = h * 31 + values[i]->checksum()
        }
        return h
    }
}

var g_null_val : JsonLiteral?
var g_true_val : JsonLiteral?
var g_false_val : JsonLiteral?

def ensure_literals() {
    if (g_null_val == null) {
        g_null_val = new JsonLiteral(JV_NULL)
        g_true_val = new JsonLiteral(JV_TRUE)
        g_false_val = new JsonLiteral(JV_FALSE)
    }
}

class JsonParser {
    input : string
    input_len : int
    index : int = -1
    current : int = -1
    capture_buf : string = ""
    capture_start : int = -1
    has_error : bool = false

    def JsonParser(inp : string) {
        input = inp
        input_len = length(inp)
    }

    def read() {
        index += 1
        if (index < input_len) {
            current = character_at(input, index)
        } else {
            current = -1
        }
    }

    def skip_ws() {
        while (current == 32 || current == 9 || current == 10 || current == 13) {
            read()
        }
    }

    def read_char(ch : int) : bool {
        if (current != ch) {
            return false
        }
        read()
        return true
    }

    def read_digit() : bool {
        if (current < 48 || current > 57) {
            return false
        }
        read()
        return true
    }

    def start_capture() {
        capture_start = index
    }

    def pause_capture() {
        if (capture_start >= 0 && index > capture_start) {
            capture_buf = "{capture_buf}{slice(input, capture_start, index)}"
        }
        capture_start = -1
    }

    def end_capture() : string {
        var captured = ""
        if (length(capture_buf) > 0) {
            if (capture_start >= 0 && index > capture_start) {
                captured = "{capture_buf}{slice(input, capture_start, index)}"
            } else {
                captured = capture_buf
            }
            capture_buf = ""
        } elif (capture_start >= 0 && index > capture_start) {
            captured = slice(input, capture_start, index)
        }
        capture_start = -1
        return captured
    }

    def read_escape() {
        read()
        let c = current
        if (c == 34) { capture_buf = "{capture_buf}\""; }
        elif (c == 47) { capture_buf = "{capture_buf}/"; }
        elif (c == 92) { capture_buf = "{capture_buf}\\"; }
        elif (c == 98) { capture_buf = "{capture_buf}\b"; }
        elif (c == 102) { capture_buf = "{capture_buf}\f"; }
        elif (c == 110) { capture_buf = "{capture_buf}\n"; }
        elif (c == 114) { capture_buf = "{capture_buf}\r"; }
        elif (c == 116) { capture_buf = "{capture_buf}\t"; }
        else {
            has_error = true
            return
        }
        read()
    }

    def read_string_internal() : string {
        read()
        start_capture()
        while (current != 34) {
            if (current == 92) {
                pause_capture()
                read_escape()
                start_capture()
            } elif (current < 32) {
                has_error = true
                return ""
            } else {
                read()
            }
        }
        let s = end_capture()
        read()
        return s
    }

    def read_name() : string {
        if (current != 34) {
            has_error = true
            return ""
        }
        return read_string_internal()
    }

    def read_null() : JsonValue? {
        read()
        if (!read_char(117) || !read_char(108) || !read_char(108)) {
            has_error = true
            return null
        }
        return g_null_val
    }

    def read_true() : JsonValue? {
        read()
        if (!read_char(114) || !read_char(117) || !read_char(101)) {
            has_error = true
            return null
        }
        return g_true_val
    }

    def read_false() : JsonValue? {
        read()
        if (!read_char(97) || !read_char(108) || !read_char(115) || !read_char(101)) {
            has_error = true
            return null
        }
        return g_false_val
    }

    def read_fraction() : bool {
        if (!read_char(46)) { return false; }
        if (!read_digit()) { has_error = true; return false; }
        while (read_digit()) {}
        return true
    }

    def read_exponent() : bool {
        if (!read_char(101) && !read_char(69)) { return false; }
        if (!read_char(43)) { read_char(45); }
        if (!read_digit()) { has_error = true; return false; }
        while (read_digit()) {}
        return true
    }

    def read_number() : JsonValue? {
        start_capture()
        read_char(45)
        let first_digit = current
        if (!read_digit()) {
            has_error = true
            return null
        }
        if (first_digit != 48) {
            while (read_digit()) {}
        }
        read_fraction()
        read_exponent()
        return new JsonNumber(end_capture())
    }

    def read_array() : JsonValue? {
        read()
        var arr = new JsonArray()
        skip_ws()
        if (read_char(93)) {
            return arr
        }
        while (true) {
            skip_ws()
            var v = read_value()
            if (v == null) { return null; }
            arr->add(v)
            skip_ws()
            if (!read_char(44)) { break; }
        }
        if (!read_char(93)) {
            has_error = true
            return null
        }
        return arr
    }

    def read_object() : JsonValue? {
        read()
        var obj = new JsonObject()
        skip_ws()
        if (read_char(125)) {
            return obj
        }
        while (true) {
            skip_ws()
            let name = read_name()
            if (has_error) { return null; }
            skip_ws()
            if (!read_char(58)) {
                has_error = true
                return null
            }
            skip_ws()
            var v = read_value()
            if (v == null) { return null; }
            obj->add(name, v)
            skip_ws()
            if (!read_char(44)) { break; }
        }
        if (!read_char(125)) {
            has_error = true
            return null
        }
        return obj
    }

    def read_value() : JsonValue? {
        let c = current
        if (c == 110) { return read_null(); }
        if (c == 116) { return read_true(); }
        if (c == 102) { return read_false(); }
        if (c == 34) { return new JsonString(read_string_internal()); }
        if (c == 91) { return read_array(); }
        if (c == 123) { return read_object(); }
        if (c == 45 || (c >= 48 && c <= 57)) { return read_number(); }
        has_error = true
        return null
    }

    def parse() : JsonValue? {
        read()
        skip_ws()
        var result = read_value()
        skip_ws()
        if (current != -1 || has_error) {
            return null
        }
        return result
    }
}

def build_json_payload() : string {
    let rec_a = "\{\"type\":\"Feature\",\"id\":101,\"active\":true,\"retired\":false,\"meta\":null,\"name\":\"sector\\talpha\\n\\\"core\\\"\",\"geometry\":\{\"type\":\"Polygon\",\"coordinates\":[[[-122.4194,37.7749,1.25e2],[-122.4089,37.7812,-0.5e1],[-122.3991,37.7695,0]]]\},\"properties\":\{\"score\":98.625,\"rank\":1,\"tags\":[\"fast\",\"pure\",\"awfy/json\"]\}\}"
    let rec_b = "\{\"type\":\"Feature\",\"id\":202,\"active\":false,\"retired\":true,\"meta\":\{\"nested\":[1,2,3,true,false,null]\},\"name\":\"sector\\\\beta\\/edge\",\"geometry\":\{\"type\":\"LineString\",\"coordinates\":[[13.4050,52.5200,3.14159e0],[2.3522,48.8566,-42.125]]\},\"properties\":\{\"score\":-17.5,\"rank\":2,\"tags\":[\"parser\",\"descent\",\"deterministic\"]\}\}"
    return build_string() <| $(var writer) {
        write(writer, "\{\"type\":\"FeatureCollection\",\"version\":1,\"features\":[")
        for (i in range(32)) {
            if (i > 0) {
                write(writer, ",")
            }
            write(writer, rec_a)
            write(writer, ",")
            write(writer, rec_b)
        }
        write(writer, "]\}")
    }
}

def bench_main(inner : int) : int {
    ensure_literals()
    let iters = inner < 1 ? 1 : inner
    let payload = build_json_payload()
    var checksum = 0
    for (_i in range(iters)) {
        var parser = new JsonParser(payload)
        var root = parser->parse()
        if (root == null || !root->is_object()) { return -1; }
        if (root->size() != 3) { return -1; }
        var feats = root->get_field("features")
        if (feats == null || !feats->is_array()) { return -1; }
        if (feats->size() != 64) { return -1; }
        checksum = checksum * 31 + root->checksum()
    }
    return checksum
}

def parse_arg_int(args : array<string>; idx : int; fallback : int) : int {
    if (idx < length(args)) {
        return to_int(args[idx])
    }
    return fallback
}

[export]
def main() {
    let args <- get_command_line_arguments()
    var base = length(args)
    for (i in range(length(args))) {
        if (args[i] == "--") {
            base = i + 1
            break
        }
    }
    let inner = parse_arg_int(args, base, 1)
    let warmup = parse_arg_int(args, base + 1, 1)
    let iters = parse_arg_int(args, base + 2, 1)
    var sink = 0
    for (_w in range(warmup)) {
        sink = bench_main(inner)
    }
    let t0 = ref_time_ticks()
    var chk = 0
    for (_r in range(iters)) {
        chk = bench_main(inner)
        sink ^= chk
    }
    let usec = get_time_usec(t0)
    let elapsed_ms = double(usec) / 1000.0lf
    print("\{\"engine\":\"dascript-interp\",\"id\":\"awfy-json\",\"inner\":{inner},\"iters\":{iters},\"elapsedMs\":{elapsed_ms},\"checksum\":{chk}\}\n")
    if (sink == -123456789) {
        print("unreachable\n")
    }
}

module yshd.braces;

import std.array : appender, replicate;
import std.bigint : BigInt, toDecimalString;
import std.string : indexOf, startsWith;

import yshd.expr : ParseError;
import yshd.lexer : Token, TokenKind;

struct BraceWordPart {
    Token token;
    string source;
    bool fromRange;
}

private struct BraceChoice {
    BraceNode[] parts;
}

private struct BraceRange {
    BraceWordPart source;
    BigInt first, last, step;
    size_t width;
    bool letters;

    @property bool present() const { return step != 0; }

    BraceWordPart[][] expand() {
        BraceWordPart[][] alternatives;
        for (BigInt value = first; step > 0 ? value <= last : value >= last; value += step) {
            auto text = letters ? [cast(char)value.toInt()].idup : toDecimalString(value);
            if (text.length < width) text = replicate("0", width - text.length) ~ text;
            alternatives ~= [BraceWordPart(source.token, text, true)];
        }
        return alternatives;
    }
}

private struct BraceNode {
    BraceWordPart part;
    BraceChoice[] choices;
    BraceRange range;
}

private struct BraceFrame {
    BraceNode[] prefix;
    BraceChoice[] alternatives;
}

struct BraceWord {
    private BraceNode[] parts;

    @property bool present() const { return parts.length != 0; }

    BraceWordPart[][] expand() { return expandNodes(parts); }
}

private bool isName(string text) {
    if (!text.length) return false;
    foreach (index, ch; text) {
        if (ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) continue;
        if (index && ch >= '0' && ch <= '9') continue;
        return false;
    }
    return true;
}

private bool isUpper(char ch) { return 'A' <= ch && ch <= 'Z'; }
private bool isLetter(char ch) { return isUpper(ch) || 'a' <= ch && ch <= 'z'; }

private string takeRangeInteger(ref string text) {
    const first = text.startsWith("-") ? 1 : 0;
    size_t end = first;
    while (end < text.length && '0' <= text[end] && text[end] <= '9') ++end;
    if (end == first) return "";
    auto integer = text[0 .. end];
    text = text[end .. $];
    return integer;
}

private string takeRangeEndpoint(ref string text, bool letters) {
    if (!letters) return takeRangeInteger(text);
    if (!text.length || !isLetter(text[0])) return "";
    auto endpoint = text[0 .. 1];
    text = text[1 .. $];
    return endpoint;
}

// A cheap scan before optional logical-line validation. The word parser
// determines whether each candidate is a real, unquoted range.
ptrdiff_t lastBraceRangeStart(string source) {
    ptrdiff_t last = -1;
    size_t offset;
    while (true) {
        const brace = source[offset .. $].indexOf('{');
        if (brace < 0) return last;
        offset += cast(size_t)brace + 1;
        auto body = source[offset .. $];
        if (body.length && takeRangeEndpoint(body, isLetter(body[0])).length && body.startsWith(".."))
            last = cast(ptrdiff_t)offset - 1;
    }
}

private size_t leadingZeros(string text) {
    size_t count;
    while (count < text.length && text[count] == '0') ++count;
    return count;
}

private BraceRange detectBraceRange(BraceNode[] nodes, string source) {
    if (!nodes.length) return BraceRange.init;
    // One Grease literal can span several D lexer tokens, but quoted pieces,
    // substitutions, and line continuations split the reference literal.
    auto body = appender!string();
    auto offset = nodes[0].part.token.offset;
    foreach (node; nodes) {
        if (node.choices.length || node.range.present || node.part.token.offset != offset)
            return BraceRange.init;
        foreach (char ch; node.part.source)
            if (cast(ubyte)ch < 128 && !isLetter(ch) && !(ch >= '0' && ch <= '9') &&
                    ch != '_' && ch != '.' && ch != '-') return BraceRange.init;
        body.put(node.part.source);
        offset += node.part.source.length;
    }
    auto text = body.data;
    if (!text.length) return BraceRange.init;
    const letters = isLetter(text[0]);
    auto first = takeRangeEndpoint(text, letters);
    if (!first.length || !text.startsWith("..")) return BraceRange.init;
    text = text[2 .. $];
    auto last = takeRangeEndpoint(text, letters);
    if (!last.length) return BraceRange.init;
    string explicitStep;
    if (text.startsWith("..")) {
        text = text[2 .. $];
        explicitStep = takeRangeInteger(text);
        if (!explicitStep.length) return BraceRange.init;
    }

    void fail(string reason) {
        auto error = new ParseError(reason);
        const start = nodes[0].part.token.offset;
        if (source !is null) error.locate(source, start, offset - start);
        throw error;
    }
    BraceRange range;
    range.source = nodes[0].part;
    range.letters = letters;
    range.first = letters ? BigInt(cast(int)first[0]) : BigInt(first);
    range.last = letters ? BigInt(cast(int)last[0]) : BigInt(last);
    const int direction = range.first > range.last ? -1 : 1;
    range.step = explicitStep.length ? BigInt(explicitStep) : BigInt(direction);
    if (range.step == 0) fail("Step can't be 0");
    if (range.first == range.last) range.step = 1;
    else if ((range.step < 0) != (direction < 0)) {
        const order = direction < 0 ? "descending" : "ascending";
        const kind = letters ? "character" : "integer";
        fail("Invalid step " ~ toDecimalString(range.step) ~ " for " ~
            order ~ " " ~ kind ~ " range");
    }
    if (letters && isUpper(first[0]) != isUpper(last[0]))
        fail("Mismatched cases in character range");
    if (text.length) return BraceRange.init;
    const firstZeros = leadingZeros(first);
    const lastZeros = leadingZeros(last);
    if (firstZeros || lastZeros) range.width = firstZeros < lastZeros ? last.length : first.length;
    return range;
}

/// Follow BraceDetect's whole-word rule. A malformed group prevents expansion
/// even when an adjacent group is valid. Only literal tokens are delimiters.
BraceWord detectBraceWord(BraceWordPart[] parts, string source = null) {
    BraceFrame[] stack;
    BraceNode[] current;
    bool found;
    for (size_t i = 0; i < parts.length; ++i) {
        auto part = parts[i];
        if (part.token.kind == TokenKind.name && part.token.text == "{") {
            // The reference classifies {name} as one literal FD-variable token.
            if (i + 2 < parts.length && parts[i + 1].token.kind != TokenKind.charValue &&
                    isName(parts[i + 1].source) && parts[i + 2].token.kind == TokenKind.name &&
                    parts[i + 2].token.text == "}") {
                part.source ~= parts[i + 1].source ~ parts[i + 2].source;
                current ~= BraceNode(part);
                i += 2;
                continue;
            }
            stack ~= BraceFrame(current);
            current = [];
        } else if (part.token.kind == TokenKind.comma && stack.length) {
            stack[$ - 1].alternatives ~= BraceChoice(current);
            current = [];
        } else if (part.token.kind == TokenKind.name && part.token.text == "}") {
            if (!stack.length) return BraceWord.init;
            auto frame = stack[$ - 1];
            stack.length--;
            if (frame.alternatives.length) {
                frame.alternatives ~= BraceChoice(current);
                current = frame.prefix ~ BraceNode(BraceWordPart.init, frame.alternatives);
            } else {
                auto range = detectBraceRange(current, source);
                if (!range.present) return BraceWord.init;
                current = frame.prefix ~ BraceNode(BraceWordPart.init, null, range);
            }
            found = true;
        } else current ~= BraceNode(part);
    }
    if (stack.length || !found) return BraceWord.init;
    return BraceWord(current);
}

private BraceWordPart[][] expandNodes(BraceNode[] nodes) {
    BraceWordPart[][] result = [[]];
    foreach (node; nodes) {
        if (!node.choices.length && !node.range.present) {
            foreach (ref word; result) word ~= node.part;
            continue;
        }
        BraceWordPart[][] tails;
        if (node.range.present) tails = node.range.expand();
        else foreach (choice; node.choices) tails ~= expandNodes(choice.parts);
        BraceWordPart[][] product;
        foreach (prefix; result) foreach (tail; tails) product ~= prefix ~ tail;
        result = product;
    }
    return result;
}

unittest {
    import std.stdio : File;
    import yshd.program : executeProgram;
    import yshd.state : Memory;
    import yshd.value : YshError;

    auto output = File.tmpfile();
    auto errors = File.tmpfile();
    auto mem = new Memory(output, errors);
    executeProgram(q"GREASE
        suffix=kept
        printf '[%s]\n' $suffix{A,B} {id}_{1,2} 'comma,space '{c,d}
        printf '[%s]\n' $(printf V; printf 'visit\n' >&2){X,Y}
        printf 'unreachable' > /dev/{null,zero}
        echo redirect=$?
GREASE", mem);
    mem.options.set("ysh:all", true);
    executeProgram(q"GREASE
        test 0b29f = 0b29f
        proc collect{echo 0b29f{a,b}; }; collect
        func count() {return (42)}; echo $[count()]
GREASE", mem);
    output.rewind();
    errors.rewind();
    foreach (line; ["[keptA]\n", "[keptB]\n", "[{id}_1]\n", "[{id}_2]\n", "[comma,space c]\n",
            "[comma,space d]\n", "[VX]\n", "[VY]\n", "redirect=1\n", "0b29fa 0b29fb\n", "42\n"])
        assert(output.readln() == line);
    assert(output.readln() == "");
    assert(errors.readln() == "visit\n");
    assert(errors.readln() == "visit\n");
    assert(errors.readln() == "Brace expansion not allowed (try adding quotes)\n");
    assert(errors.readln() == "");

    foreach (source; ["echo x{", "echo x}", "echo x{a,b", "echo {a,b}''"]) {
        bool rejected;
        try { executeProgram(source, mem); }
        catch (YshError error) { rejected = error.status == 2; }
        assert(rejected, source);
    }
    auto before = output.tell();
    bool rejectedRange;
    try { executeProgram("echo unreachable; echo {1..2..0}", mem); }
    catch (YshError error) { rejectedRange = error.status == 2; }
    assert(rejectedRange && output.tell() == before);
}

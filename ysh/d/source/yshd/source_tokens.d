module yshd.source_tokens;

import std.algorithm : sort;
import std.array : appender;
import std.format : format;
import std.string : indexOf, startsWith;

import yshd.braces : BraceWordPart;
import yshd.expr : ParseError;
import yshd.lexer : TokenKind;
import yshd.options : ShellOptions;
import yshd.pretty : formatSyntaxTree;
import yshd.syntax_tree : SyntaxField, SyntaxNode, literalId;

struct SourceTokenReport {
    string output;
    string diagnostic;
}

private struct SourceToken {
    string kind;
    string bytes;
}

private struct SourceSpan {
    size_t start;
    size_t end;
    BraceWordPart[] parts;
    string kind;
}

private struct MaskedSource {
    string parsed;
    string original;
}

private enum GapState { lineStart, afterWord, operand }

private bool nameStart(char ch) {
    return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_';
}

private bool digit(char ch) { return ch >= '0' && ch <= '9'; }
private bool namePart(char ch) { return nameStart(ch) || digit(ch); }

private bool literalByte(char ch) {
    return namePart(ch) || ch == '-' || ch == '.' || cast(ubyte)ch >= 0x80;
}

/// A token tape for the source parts selected by the command parser. The
/// parser may coalesce quoted words or split plain runs at expression
/// punctuation. Emit their lossless equivalents only in known shell modes.
package final class SourceTokenTape {
    private string source_;
    private ShellOptions options_;
    private SourceSpan[] spans_;
    private MaskedSource[] maskedSources_;

    this(string source, ShellOptions options) {
        source_ = source;
        options_ = options;
    }

    private static bool isSlice(string fragment, string parent) {
        return fragment.ptr >= parent.ptr &&
            fragment.ptr + fragment.length <= parent.ptr + parent.length;
    }

    private string originalBytes(string fragment) const {
        if (isSlice(fragment, source_)) return fragment;
        foreach_reverse (mapping; maskedSources_) {
            if (!isSlice(fragment, mapping.parsed)) continue;
            auto start = cast(size_t)(fragment.ptr - mapping.parsed.ptr);
            return mapping.original[start .. start + fragment.length];
        }
        return null;
    }

    bool contains(string fragment) const {
        return originalBytes(fragment).ptr !is null;
    }

    // Command parsing masks redirects with spaces. They occupy the same byte
    // ranges in token mode, so unaffected word slices can be mapped directly.
    void pushMaskedSource(string parsed, string source) {
        auto original = originalBytes(source);
        assert(original.ptr !is null && parsed.length == original.length);
        maskedSources_ ~= MaskedSource(parsed, original);
    }

    void popMaskedSource() {
        maskedSources_ = maskedSources_[0 .. $ - 1];
    }

    void word(string spelling, BraceWordPart[] parts) {
        auto original = originalBytes(spelling);
        if (!original.length || !parts.length) return;
        auto start = offset(original);
        if (original.ptr != spelling.ptr) {
            if (original != spelling) unsupported(start);
            parts = parts.dup;
            foreach (ref part; parts) {
                if (!isSlice(part.source, spelling)) unsupported(start);
                part.source = originalBytes(part.source);
            }
        }
        spans_ ~= SourceSpan(start, start + original.length, parts);
    }

    void token(string spelling, string kind) {
        auto original = originalBytes(spelling);
        if (!original.length) return;
        auto start = offset(original);
        if (!kind.length || original != spelling) unsupported(start);
        spans_ ~= SourceSpan(start, start + original.length, null, kind);
    }

    private void unsupported(size_t offset) {
        auto error = new ParseError("Token output is not yet translated for this source form");
        error.locate(source_, offset);
        throw error;
    }

    private size_t offset(string source) const {
        assert(isSlice(source, source_));
        return cast(size_t)(source.ptr - source_.ptr);
    }

    private void emit(ref SourceToken[] output, string kind, string bytes) {
        if (bytes.indexOf('\0') >= 0) unsupported(offset(bytes));
        output ~= SourceToken(kind, bytes);
    }

    // The command lexer discards trivia. Between observed words, only
    // syntax-neutral trivia and separators of the supported lists are valid.
    private void gap(ref SourceToken[] output, string bytes, ref GapState state) {
        while (bytes.length) {
            size_t size = 1;
            string kind;
            switch (bytes[0]) {
            case ' ': case '\t':
                while (size < bytes.length && (bytes[size] == ' ' || bytes[size] == '\t')) ++size;
                kind = "WS_Space";
                break;
            case '#':
                if (bytes.startsWith("###")) size = 3;
                emit(output, size == 1 ? "Lit_Pound" : "Lit_TPound", bytes[0 .. size]);
                bytes = bytes[size .. $];
                auto newline = bytes.indexOf('\n');
                size = newline < 0 ? bytes.length : cast(size_t)newline;
                if (bytes.length) emit(output, "Ignored_Comment", bytes[0 .. size]);
                bytes = bytes[size .. $];
                continue;
            case '\n':
                kind = "Op_Newline";
                if (state != GapState.operand) state = GapState.lineStart;
                break;
            case '\\':
                if (!bytes.startsWith("\\\n")) unsupported(offset(bytes));
                size = 2;
                kind = "Ignored_LineCont";
                break;
            default:
                if (state != GapState.afterWord) unsupported(offset(bytes));
                if (bytes.startsWith("&&")) { kind = "Op_DAmp"; size = 2; }
                else if (bytes.startsWith("||")) { kind = "Op_DPipe"; size = 2; }
                else if (bytes.startsWith("|&")) { kind = "Op_PipeAmp"; size = 2; }
                else if (bytes.startsWith("∧") || bytes.startsWith("∨")) {
                    size = "∧".length;
                    const at = offset(bytes);
                    if ((at && literalByte(source_[at - 1])) ||
                            (at + size < source_.length && literalByte(source_[at + size])))
                        unsupported(at);
                    kind = bytes[0 .. size] == "∧" ? "Op_DAmp" : "Op_DPipe";
                }
                else if (bytes[0] == '|') kind = "Op_Pipe";
                else if (bytes[0] == ';') kind = "Op_Semi";
                else unsupported(offset(bytes));
                state = kind == "Op_Semi" ? GapState.lineStart : GapState.operand;
                break;
            }
            emit(output, kind, bytes[0 .. size]);
            bytes = bytes[size .. $];
        }
    }

    // Translate the byte spans of literal shell word parts. Adjacent D name
    // and numeric parts can be one Grease Lit_Chars token. Punctuation and
    // assignment introducers have explicit IDs in ShCommand mode.
    private void literal(ref SourceToken[] output, string bytes) {
        while (bytes.length) {
            size_t size = 1;
            string kind;
            auto ch = bytes[0];
            if (literalByte(ch)) {
                while (size < bytes.length && literalByte(bytes[size])) ++size;
                if (nameStart(ch)) {
                    size_t nameEnd = 1;
                    while (nameEnd < bytes.length && namePart(bytes[nameEnd])) ++nameEnd;
                    if (bytes[nameEnd .. $].startsWith("+=")) {
                        size = nameEnd + 2;
                        kind = "Lit_VarLike";
                    } else if (nameEnd < bytes.length && bytes[nameEnd] == '=') {
                        size = nameEnd + 1;
                        kind = "Lit_VarLike";
                    } else if (nameEnd < bytes.length && bytes[nameEnd] == '[') {
                        size = nameEnd + 1;
                        kind = "Lit_ArrayLhsOpen";
                    }
                }
                if (kind is null)
                    kind = bytes[0 .. size] == "⟦" ? "KW_DLeftBracket" : literalId(bytes[0 .. size]);
            } else {
                switch (ch) {
                case ':': kind = "Lit_Colon"; break;
                case '/': kind = "Lit_Slash"; break;
                case '~': kind = "Lit_Tilde"; break;
                case '*': kind = "Lit_Star"; break;
                case '?': kind = "Lit_QMark"; break;
                case '!': kind = "KW_Bang"; break;
                case '#':
                    if (bytes.startsWith("###")) size = 3;
                    kind = size == 1 ? "Lit_Pound" : "Lit_TPound";
                    break;
                case '[':
                    if (bytes.startsWith("[[")) size = 2;
                    kind = size == 1 ? "Lit_LBracket" : "KW_DLeftBracket";
                    break;
                case ']':
                    if (bytes.startsWith("]+=")) size = 3;
                    else if (bytes.startsWith("]=")) size = 2;
                    kind = size == 1 ? "Lit_RBracket" : "Lit_ArrayLhsClose";
                    break;
                case ',': kind = "Lit_Comma"; break;
                case '=': kind = "Lit_Equals"; break;
                case '@': kind = "Lit_At"; break;
                case '{': case '}':
                    // A descriptor variable or brace production can alter its
                    // lexical identity. Leave that mode to a later translation.
                    unsupported(offset(bytes));
                    break;
                default:
                    if (" \t\r\n;|&()<>\'\"`\\$".indexOf(ch) >= 0)
                        unsupported(offset(bytes));
                    kind = "Lit_Other";
                    break;
                }
            }
            emit(output, kind, bytes[0 .. size]);
            bytes = bytes[size .. $];
        }
    }

    private size_t variable(ref SourceToken[] output, string bytes, bool doubleQuoted = false) {
        assert(bytes[0] == '$');
        size_t size = 1;
        string kind = "Lit_Dollar";
        if (bytes.length > 1) {
            auto ch = bytes[1];
            if (nameStart(ch)) {
                size = 2;
                while (size < bytes.length && namePart(bytes[size])) ++size;
                kind = "VSub_DollarName";
            } else if (digit(ch)) {
                size = 2;
                kind = "VSub_Number";
            } else if (ch == '{') {
                size = 2;
                if (size == bytes.length || !nameStart(bytes[size])) unsupported(offset(bytes));
                do { ++size; } while (size < bytes.length && namePart(bytes[size]));
                if (size == bytes.length || bytes[size] != '}') unsupported(offset(bytes));
                emit(output, "Left_DollarBrace", bytes[0 .. 2]);
                emit(output, "VSub_Name", bytes[2 .. size]);
                emit(output, "Right_DollarBrace", bytes[size .. size + 1]);
                return size + 1;
            } else {
                switch (ch) {
                case '!': kind = "VSub_Bang"; break;
                case '@': kind = "VSub_At"; break;
                case '#': kind = "VSub_Pound"; break;
                case '$': kind = "VSub_Dollar"; break;
                case '*': kind = "VSub_Star"; break;
                case '-': kind = "VSub_Hyphen"; break;
                case '?': kind = "VSub_QMark"; break;
                case '(': case '[': case '\'': case '"':
                    unsupported(offset(bytes));
                    break;
                default: break;
                }
                if (kind != "Lit_Dollar") size = 2;
            }
        }
        if (kind == "Lit_Dollar" && options_ !is null && options_.get("no_parse_dollar")) {
            auto message = "Literal $ should be quoted like \\$";
            if (!doubleQuoted) message ~= " (no_parse_dollar)";
            auto error = new ParseError(message);
            error.locate(source_, offset(bytes));
            throw error;
        }
        emit(output, kind, bytes[0 .. size]);
        return size;
    }

    private void quote(ref SourceToken[] output, string bytes, bool doubleQuoted) {
        const delimiter = doubleQuoted ? '"' : '\'';
        size_t opening = 1;
        bool j8Escapes;
        string kind;
        if (bytes[0] == delimiter)
            kind = doubleQuoted ? "Left_DoubleQuote" : "Left_SingleQuote";
        else if (doubleQuoted && bytes.startsWith("$\"")) {
            kind = "Left_DollarDoubleQuote";
            ++opening;
        } else if (!doubleQuoted && bytes.length > 2 && bytes[1] == '\'' &&
                "rub".indexOf(bytes[0]) >= 0) {
            kind = bytes[0] == 'r' ? "Left_RSingleQuote" :
                bytes[0] == 'u' ? "Left_USingleQuote" : "Left_BSingleQuote";
            j8Escapes = bytes[0] != 'r';
            emit(output, "Lit_Chars", bytes[0 .. 1]);
            bytes = bytes[1 .. $];
        } else unsupported(offset(bytes));
        if (bytes.length < opening + 1 || bytes[$ - 1] != delimiter ||
                (bytes.length >= opening + 5 && bytes[opening] == delimiter &&
                    bytes[opening + 1] == delimiter))
            unsupported(offset(bytes));
        emit(output, kind, bytes[0 .. opening]);
        auto body = bytes[opening .. $ - 1];
        while (body.length) {
            size_t size = 1;
            kind = "Lit_Chars";
            auto ch = body[0];
            if (j8Escapes && ch == '\\') {
                // The lexer already validated these escapes. Recover their
                // exact spellings for the token tape without decoding again.
                if (body.length < 2) unsupported(offset(body));
                switch (body[1]) {
                case '\\': case '\'': case '"': case '/':
                case 'b': case 'f': case 'n': case 'r': case 't':
                    kind = "Char_OneChar";
                    size = 2;
                    break;
                case 'y':
                    if (body.length < 4) unsupported(offset(body));
                    kind = "Char_YHex";
                    size = 4;
                    break;
                case 'u': case 'U':
                    const close = body.indexOf('}');
                    if (close < 4 || body[2] != '{') unsupported(offset(body));
                    kind = "Char_UBraced";
                    size = cast(size_t)close + 1;
                    break;
                default: unsupported(offset(body));
                }
            } else if (doubleQuoted && ch == '$') {
                size = variable(output, body, true);
                body = body[size .. $];
                continue;
            } else if (doubleQuoted && ch == '`') unsupported(offset(body));
            else if (doubleQuoted && ch == '\\') {
                if (body.length < 2) unsupported(offset(body));
                switch (body[1]) {
                case '\n': kind = "Ignored_LineCont"; size = 2; break;
                case '"': kind = "Lit_BackslashDoubleQuote"; size = 2; break;
                case '$': case '`': case '\\':
                    kind = "Lit_EscapedChar";
                    size = 2;
                    break;
                default:
                    if (options_ !is null && options_.get("no_parse_backslash")) {
                        auto error = new ParseError("Invalid char escape in double quoted string (OILS-ERR-12)");
                        error.locate(source_, offset(body));
                        throw error;
                    }
                    kind = "Lit_BadBackslash";
                    break;
                }
            } else {
                while (size < body.length && body[size - 1] != '\n' &&
                        (!j8Escapes || body[size] != '\\') &&
                        (!doubleQuoted || "$`\\".indexOf(body[size]) < 0)) ++size;
            }
            emit(output, kind, body[0 .. size]);
            body = body[size .. $];
        }
        emit(output, doubleQuoted ? "Right_DoubleQuote" : "Right_SingleQuote", bytes[$ - 1 .. $]);
    }

    private void renderWord(ref SourceToken[] output, SourceSpan word) {
        size_t cursor = word.start;
        size_t literalStart = cursor;
        size_t firstToken = output.length;
        size_t quoteToken = size_t.max;
        size_t afterQuote;
        size_t quoteCount;
        foreach (part; word.parts) {
            if (!contains(part.source)) unsupported(cursor);
            auto start = offset(part.source);
            auto past = start + part.source.length;
            if (start < cursor || past > word.end) unsupported(cursor);
            if (start != cursor) {
                literal(output, source_[literalStart .. cursor]);
                while (cursor < start && source_[cursor .. start].startsWith("\\\n")) {
                    emit(output, "Ignored_LineCont", source_[cursor .. cursor + 2]);
                    cursor += 2;
                }
                if (start != cursor) unsupported(cursor);
                literalStart = start;
            }
            switch (part.token.kind) {
            case TokenKind.name:
                if (part.source == "✱") {
                    literal(output, source_[literalStart .. start]);
                    emit(output, "Lit_PathStar", part.source);
                    literalStart = past;
                }
                break;
            case TokenKind.stringValue: case TokenKind.doubleQuoted: case TokenKind.charValue:
            case TokenKind.dollar:
                literal(output, source_[literalStart .. start]);
                if (part.token.kind == TokenKind.stringValue ||
                        part.token.kind == TokenKind.doubleQuoted || part.source.startsWith("$\"")) {
                    if (quoteToken == size_t.max) quoteToken = output.length;
                    ++quoteCount;
                }
                if (part.token.kind == TokenKind.stringValue) {
                    if (part.source[0] != '\'' && output.length != firstToken) unsupported(start);
                    quote(output, part.source, false);
                    afterQuote = output.length;
                } else if (part.token.kind == TokenKind.doubleQuoted || part.source.startsWith("$\"")) {
                    quote(output, part.source, true);
                    afterQuote = output.length;
                } else if (part.token.kind == TokenKind.charValue) {
                    if ((part.source.length != 2 && part.source != "\\✱") || part.source[0] != '\\') unsupported(start);
                    emit(output, "Lit_EscapedChar", part.source);
                } else if (variable(output, part.source) != part.source.length) unsupported(start);
                literalStart = past;
                break;
            case TokenKind.backtickSubstitution: case TokenKind.processSubIn: case TokenKind.processSubOut:
            case TokenKind.extendedGlobOpen: case TokenKind.at:
                unsupported(start);
                break;
            default: break;
            }
            cursor = past;
        }
        literal(output, source_[literalStart .. cursor]);
        while (cursor < word.end && source_[cursor .. word.end].startsWith("\\\n")) {
            emit(output, "Ignored_LineCont", source_[cursor .. cursor + 2]);
            cursor += 2;
        }
        if (cursor != word.end) unsupported(cursor);

        if (quoteToken != size_t.max && options_ !is null && options_.get("no_parse_word_join")) {
            auto prefix = output[firstToken .. quoteToken];
            auto suffix = output[afterQuote .. $];
            // The OSH-mode token run can make a joined quote look like a
            // standalone D token. Accept only the translated YSH word forms.
            while (prefix.length && prefix[0].kind == "Ignored_LineCont") prefix = prefix[1 .. $];
            while (suffix.length && suffix[0].kind == "Ignored_LineCont") suffix = suffix[1 .. $];
            auto fromQuote = output[quoteToken .. afterQuote];
            bool plainEmptyQuote = fromQuote.length >= 2 && fromQuote[0].kind == "Left_SingleQuote" &&
                fromQuote[1].kind == "Right_SingleQuote";
            if ((!prefix.length && plainEmptyQuote) || (prefix.length && prefix[0].kind == "Lit_Tilde"))
                return;
            bool allowedPrefix = !prefix.length ||
                (prefix.length == 1 && prefix[0].kind == "Lit_VarLike") ||
                (prefix.length == 2 && prefix[0].kind == "Lit_Chars" && prefix[1].kind == "Lit_Equals");
            if (quoteCount != 1 || !allowedPrefix || suffix.length) unsupported(word.start);
        }
    }

    SourceTokenReport report() {
        sort!((left, right) => left.start < right.start)(spans_);
        SourceToken[] tokens;
        size_t cursor;
        GapState state;
        foreach (span; spans_) {
            if (span.start < cursor) unsupported(span.start);
            gap(tokens, source_[cursor .. span.start], state);
            if (span.kind.length) emit(tokens, span.kind, source_[span.start .. span.end]);
            else renderWord(tokens, span);
            cursor = span.end;
            state = GapState.afterWord;
        }
        gap(tokens, source_[cursor .. $], state);
        if (state == GapState.operand) unsupported(source_.length);
        emit(tokens, "Eof_Real", "");
        auto output = appender!string();
        foreach (index, token; tokens)
            output.put(format("%5d %-20s %s\n", index, token.kind, byteRepr(token.bytes)));
        return SourceTokenReport(output.data, format("(%s tokens)\n", tokens.length));
    }
}

private string byteRepr(string bytes) {
    const quote = bytes.indexOf('\'') >= 0 && bytes.indexOf('"') < 0 ? '"' : '\'';
    auto result = appender!string();
    result.put(quote);
    foreach (ch; bytes) {
        if (ch == quote || ch == '\\') { result.put('\\'); result.put(ch); }
        else if (ch == '\n') result.put("\\n");
        else if (ch == '\r') result.put("\\r");
        else if (ch == '\t') result.put("\\t");
        else if (cast(ubyte)ch < 0x20 || cast(ubyte)ch >= 0x7f)
            result.put(format("\\x%02x", cast(ubyte)ch));
        else result.put(ch);
    }
    result.put(quote);
    return result.data;
}

package SourceTokenReport emptySourceTokenReport(string kind, string label) {
    SyntaxField[] location;
    if (kind == "source.Stdin") location ~= SyntaxField("comment", SyntaxNode.leaf(""));
    if (kind == "source.MainFile") location ~= SyntaxField("path", SyntaxNode.leaf(label));
    if (kind == "source.Synthetic") location ~= SyntaxField("s", SyntaxNode.leaf(label));
    auto line = SyntaxNode.record("SourceLine", [
        SyntaxField("line_num", SyntaxNode.leaf("0")),
        SyntaxField("content", SyntaxNode.leaf("")),
        SyntaxField("src", SyntaxNode.record(kind, location)),
    ]);
    auto token = SyntaxNode.record("Token", [
        SyntaxField("id", SyntaxNode.leaf("Eof_Real")),
        SyntaxField("length", SyntaxNode.leaf("0")),
        SyntaxField("col", SyntaxNode.leaf("0")),
        SyntaxField("line", line),
    ]);
    return SourceTokenReport("Empty file with EOF token on invalid line:\n" ~ formatSyntaxTree(token, 80) ~ "\n\n", "");
}

unittest {
    import std.exception : assertThrown;
    import yshd.program : sourceTokenReport;

    auto options = new ShellOptions();
    const label = "[ -c flag ]";
    auto report = sourceTokenReport("# demo\n  echo \"$x\" \\\n  | cat\n", options, label, false);
    assert(report.output ==
        "    0 Lit_Pound            '#'\n" ~
        "    1 Ignored_Comment      ' demo'\n" ~
        "    2 Op_Newline           '\\n'\n" ~
        "    3 WS_Space             '  '\n" ~
        "    4 Lit_Chars            'echo'\n" ~
        "    5 WS_Space             ' '\n" ~
        "    6 Left_DoubleQuote     '\"'\n" ~
        "    7 VSub_DollarName      '$x'\n" ~
        "    8 Right_DoubleQuote    '\"'\n" ~
        "    9 WS_Space             ' '\n" ~
        "   10 Ignored_LineCont     '\\\\\\n'\n" ~
        "   11 WS_Space             '  '\n" ~
        "   12 Op_Pipe              '|'\n" ~
        "   13 WS_Space             ' '\n" ~
        "   14 Lit_Chars            'cat'\n" ~
        "   15 Op_Newline           '\\n'\n" ~
        "   16 Eof_Real             ''\n");
    assert(report.diagnostic == "(17 tokens)\n");
    assertThrown!ParseError(sourceTokenReport("echo $(echo body)", options, label, false));
    assertThrown!ParseError(sourceTokenReport("echo value ∧ # trailing", options, label, false));
    auto strict = new ShellOptions(true);
    assertThrown!ParseError(sourceTokenReport("echo 12\"value\"", strict, label, false));
    assertThrown!ParseError(sourceTokenReport(`echo "$"`, strict, label, false));
}

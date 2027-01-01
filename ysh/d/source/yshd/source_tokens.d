module yshd.source_tokens;

import std.algorithm : sort;
import std.array : appender;
import std.format : format;
import std.string : indexOf, lastIndexOf, startsWith;

import yshd.braces : BraceWordPart;
import yshd.expr : ParseError, expressionOperatorId, syntaxExpressionAtomId;
import yshd.lexer : Lexer, Token, TokenKind, TripleQuoteMargins, characterId;
import yshd.options : ShellOptions;
import yshd.pretty : formatSyntaxTree;
import yshd.syntax_tree : SyntaxField, SyntaxNode, literalId, singleQuoteId, parameterNameId, parameterLiteralId;

struct SourceTokenReport {
    string output;
    string diagnostic;
}

private struct SourceToken {
    string kind;
    string bytes;
}

private enum SpanMode { command, expression, document, arithmetic, conditional, regex }

private struct SourceSpan {
    size_t start;
    size_t end;
    BraceWordPart[] parts;
    string kind;
    SpanMode mode;
    bool quoted;
    bool stripTabs;
    string documentBody;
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
    private MaskedSource[] fragments_;
    private bool expressionEof_;
    private bool finalExpressionCommand_;
    private bool endsAtBacktick_;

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
        foreach_reverse (mapping; fragments_) {
            if (!isSlice(fragment, mapping.parsed)) continue;
            auto start = cast(size_t)(fragment.ptr - mapping.parsed.ptr);
            return mapping.original[start .. start + fragment.length];
        }
        return null;
    }

    bool contains(string fragment) const {
        return originalBytes(fragment).ptr !is null;
    }

    // A pipeline stage can be assembled from a header and several
    // noncontiguous here-documents. Each emitted token must still map
    // entirely into one physical slice.
    bool containsStart(string fragment) const {
        return fragment.length && contains(fragment[0 .. 1]);
    }

    void recordFragment(string copy, string original) {
        auto mapped = originalBytes(original);
        if (mapped.ptr is null || mapped != copy) unsupported(0);
        fragments_ ~= MaskedSource(copy, mapped);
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

    void word(string spelling, BraceWordPart[] parts, SpanMode mode = SpanMode.command) {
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
        spans_ ~= SourceSpan(start, start + original.length, parts, null, mode);
    }

    void conditionalWord(string spelling, BraceWordPart[] parts, bool regex) {
        word(spelling, parts, regex ? SpanMode.regex : SpanMode.conditional);
    }

    // The parser has already checked the header (including empty clauses)
    // or command. In ReadForExpression both closing bytes are arithmetic.
    // ReadDParen switches to ShCommand before reading the final byte.
    void arithmeticCommand(string bytes, bool forHeader) {
        auto original = originalBytes(bytes);
        if (original.length < 4 || original != bytes) unsupported(0);
        auto start = offset(original);
        token(bytes[0 .. 2], "Op_DLeftParen");
        if (original.length > 4)
            spans_ ~= SourceSpan(start + 2, start + original.length - 2, null, null, SpanMode.arithmetic);
        token(bytes[$ - 2 .. $ - 1], "Arith_RParen");
        token(bytes[$ - 1 .. $], forHeader ? "Arith_RParen" : "Op_DRightParen");
    }

    void token(string spelling, string kind) {
        auto original = originalBytes(spelling);
        if (!original.length) return;
        auto start = offset(original);
        if (!kind.length || original != spelling) unsupported(start);
        spans_ ~= SourceSpan(start, start + original.length, null, kind);
    }

    // Deferred bodies have their own source spans. More than one header
    // can precede the newline that starts the first body.
    void hereDocument(string bytes, bool quoted, bool stripTabs, string body) {
        auto original = originalBytes(bytes);
        if (!original.length || original != bytes) unsupported(0);
        auto start = offset(original);
        auto end = start + original.length;
        // Condition parsers trim the command slice. A here-doc terminator
        // owns the rest of its physical line, including exactly one newline
        // when present. Leave later blank lines to the command lexer.
        if (original[$ - 1] != '\n') {
            while (end < source_.length && " \t\r".indexOf(source_[end]) >= 0) ++end;
            if (end < source_.length && source_[end] == '\n') ++end;
        }
        spans_ ~= SourceSpan(start, end, null, null, SpanMode.document, quoted, stripTabs, body);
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
                // A comment ending at the delimiter would consume it,
                // including when the comment consists only of '#' or '###'.
                if (endsAtBacktick_ && newline < 0 && bytes.ptr + bytes.length == source_.ptr + source_.length)
                    unsupported(offset(bytes));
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
    private void literal(ref SourceToken[] output, string bytes, SpanMode mode) {
        import yshd.syntax_tree : conditionalLiteralId;
        while (bytes.length) {
            size_t size = 1;
            string kind;
            if (mode == SpanMode.conditional || mode == SpanMode.regex) {
                kind = conditionalLiteralId(bytes, mode == SpanMode.regex, size);
                emit(output, kind, bytes[0 .. size]);
                bytes = bytes[size .. $];
                continue;
            }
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
                case '@':
                    if (size < bytes.length && nameStart(bytes[size])) {
                        do { ++size; } while (size < bytes.length && namePart(bytes[size]));
                        kind = "Lit_Splice";
                    } else if (bytes.startsWith("@[")) {
                        ++size;
                        kind = "Lit_AtLBracket";
                    } else kind = "Lit_At";
                    break;
                case '{':
                    // In command words {name} is one token even when it
                    // isn't followed by a redirect. Block braces have their
                    // own parser spans and don't pass through literal().
                    kind = "Lit_LBrace";
                    if (bytes.length > 1 && nameStart(bytes[1])) {
                        size_t end = 2;
                        while (end < bytes.length && namePart(bytes[end])) ++end;
                        if (end < bytes.length && bytes[end] == '}') {
                            size = end + 1;
                            kind = "Lit_RedirVarName";
                        }
                    }
                    break;
                case '}': kind = "Lit_RBrace"; break;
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

    // Let the command parser choose where expression mode begins and ends.
    // In particular, the blanks immediately after 'var' still belong to the
    // command. Preserve comments and trailing spaces before the terminator.
    void expressionCommand(string bytes, string keyword, string id) {
        auto original = originalBytes(bytes);
        if (!original.length || original != bytes || !original.startsWith(keyword))
            unsupported(original.length ? offset(original) : 0);
        token(bytes[0 .. keyword.length], id);
        size_t start = keyword.length;
        while (start < original.length && (original[start] == ' ' || original[start] == '\t')) ++start;
        if (start != original.length)
            spans_ ~= SourceSpan(offset(original) + start, offset(original) + original.length, null, null, SpanMode.expression);
        // ExprCommand reads its terminator in expression mode. When that
        // terminator is EOF the outer command lexer reads it again.
        if (offset(original) + original.length == source_.length) {
            finalExpressionCommand_ = true;
            expressionEof_ = id == "KW_Call" || id == "Lit_Equals";
        }
    }

    void expressionSpan(string bytes) {
        auto original = originalBytes(bytes);
        if (!original.length || original != bytes) unsupported(0);
        const start = offset(original);
        spans_ ~= SourceSpan(start, start + original.length, null, null, SpanMode.expression);
    }

    private void expressionTrivia(ref SourceToken[] output, string bytes) {
        while (bytes.length) {
            size_t end = 1;
            string id;
            switch (bytes[0]) {
            case ' ': case '\t': case '\r':
                while (end < bytes.length && " \t\r".indexOf(bytes[end]) >= 0) ++end;
                id = "Ignored_Space";
                break;
            case '#':
                const lf = bytes.indexOf('\n');
                end = lf < 0 ? bytes.length : cast(size_t)lf;
                id = "Ignored_Comment";
                break;
            case '\n': id = "Op_Newline"; break;
            case '\\':
                if (!bytes.startsWith("\\\n")) unsupported(offset(bytes));
                end = 2;
                id = "Ignored_LineCont";
                break;
            default: unsupported(offset(bytes));
            }
            emit(output, id, bytes[0 .. end]);
            bytes = bytes[end .. $];
        }
    }

    // Most IDs can be shared with tree rendering. A lossless report also
    // needs the punctuation and keywords that disappear from that tree.
    private static string expressionId(Token token, string raw) {
        if (auto id = expressionOperatorId(raw)) return id;
        switch (raw) {
        case "(": return "Op_LParen";
        case ")": return "Op_RParen";
        case "[": return "Op_LBracket";
        case "]": return "Op_RBracket";
        case "{": return "Op_LBrace";
        case "}": return "Op_RBrace";
        case ";": return "Op_Semi";
        case ",": return "Arith_Comma";
        case ":": return "Arith_Colon";
        case "?": return "Arith_QMark";
        case ".": return "Expr_Dot";
        case "…": case "...": return "Expr_Ellipsis";
        case "..<": return "Expr_DDotLessThan";
        case "..=": return "Expr_DDotEqual";
        case "->": return "Expr_RArrow";
        case "=>": return "Expr_RDArrow";
        case "=": return "Arith_Equal";
        case "↦": return "Expr_NamedBind";
        case "<": return "Arith_Less";
        case ">": return "Arith_Great";
        case "<=": return "Arith_LessEqual";
        case ">=": return "Arith_GreatEqual";
        case "===": return "Expr_TEqual";
        case "!==": return "Expr_NotDEqual";
        case "~==": return "Expr_TildeDEqual";
        case "!": return "Expr_Bang";
        case "!~": return "Expr_NotTilde";
        case "!~~": return "Expr_NotDTilde";
        case "~~": return "Expr_DTilde";
        case "⊢": return "Eggex_LineStart";
        case "⊣": return "Eggex_LineEnd";
        case "⟪": return "Eggex_InputStart";
        case "⟫": return "Eggex_InputEnd";
        case "⋆": return "Eggex_ZeroOrMore";
        case "@": return "Expr_At";
        case "$": return "Expr_Dollar";
        case "for": return "Expr_For";
        case "if": return "Expr_If";
        case "else": return "Expr_Else";
        case "in": return "Expr_In";
        case "is": return "Expr_Is";
        case "func": return "Expr_Func";
        case "proc": return "Expr_Proc";
        case "capture": return "Expr_Capture";
        case "as": return "Expr_As";
        default:
            if (token.kind == TokenKind.charValue) return characterId(raw, true);
            return syntaxExpressionAtomId(BraceWordPart(token, raw));
        }
    }

    private void expression(ref SourceToken[] output, string bytes) {
        import yshd.program : expressionExpectsAtomAfter;
        import yshd.expr : expressionAtomEnd;
        import yshd.program : validateShellWords;
        auto lexer = new Lexer(bytes, false, 0, false, options_);
        size_t cursor;
        bool atomExpected = true;
        bool eggex;
        while (true) {
            auto item = lexer.next();
            expressionTrivia(output, bytes[cursor .. item.offset]);
            if (item.kind == TokenKind.eof) break;
            cursor = lexer.offset;
            auto raw = bytes[item.offset .. cursor];
            // The opening delimiter switches into shell word mode. Let the
            // expression parser locate the closing delimiter, including
            // pipes or parentheses inside quoted words and nested captures.
            if (!eggex && ((raw == ":" && bytes[cursor .. $].startsWith("|")) ||
                    (raw == "%" && bytes[cursor .. $].startsWith("(")))) {
                const colon = raw == ":";
                if (!atomExpected) {
                    auto error = new ParseError("Syntax error in expression (near Id." ~
                        (colon ? "Left_ColonPipe" : "Left_PercentParen") ~ ")");
                    error.locate(source_, offset(raw), 2);
                    throw error;
                }
                const end = item.offset + expressionAtomEnd(bytes[item.offset .. $], options_);
                if (end < item.offset + 3 || end > bytes.length || bytes[end - 1] != (colon ? '|' : ')'))
                    unsupported(offset(raw));
                auto words = bytes[item.offset + 2 .. end - 1];
                auto child = new SourceTokenTape(words, options_);
                validateShellWords(words, options_, null, child);
                emit(output, colon ? "Left_ColonPipe" : "Left_PercentParen", bytes[item.offset .. item.offset + 2]);
                child.appendTokens(output);
                emit(output, colon ? "Op_Pipe" : "Right_Initializer", bytes[end - 1 .. end]);
                lexer.skipScalarExpansion(end);
                cursor = end;
                atomExpected = false;
                continue;
            }
            // After an operand, ^ is binary XOR even when the next
            // expression starts with an adjacent (, [ or double quote.
            const caretPrefix = atomExpected && raw == "^";
            if (item.kind == TokenKind.slash && (eggex || atomExpected)) {
                eggex = !eggex;
                atomExpected = false;
            } else atomExpected = expressionExpectsAtomAfter(item.kind);
            if (item.kind == TokenKind.stringValue || item.kind == TokenKind.doubleQuoted) {
                quote(output, raw, item.kind == TokenKind.doubleQuoted, true);
                continue;
            }
            auto rest = bytes[cursor .. $];
            auto id = expressionId(item, raw);
            // Some multi-character operators are assembled by the expression
            // parser from adjacent lexer tokens. Only join contiguous bytes.
            if (raw == "is" && lexer.peek().kind == TokenKind.notKeyword) {
                id = "Node_IsNot";
            } else if (raw == "not" && lexer.peek().kind == TokenKind.inKeyword) {
                id = "Node_NotIn";
            } else if ((raw == "$" || raw == "@" || caretPrefix) && rest.startsWith("[")) {
                auto opening = lexer.next();
                if (opening.kind != TokenKind.leftBracket) unsupported(offset(raw));
                cursor = lexer.offset;
                id = raw == "$" ? "Left_DollarBracket" : raw == "^" ? "Left_CaretBracket" : "Left_AtBracket";
            } else if ((raw == "$" || raw == "@" || caretPrefix) && rest.startsWith("(")) {
                cursor = item.offset + commandSub(output, bytes[item.offset .. $]);
                lexer.skipScalarExpansion(cursor);
                atomExpected = false;
                continue;
            } else if ((raw == "$" || caretPrefix) && rest.startsWith(`"`)) {
                if (lexer.next().kind != TokenKind.doubleQuoted) unsupported(offset(raw));
                cursor = lexer.offset;
                quote(output, bytes[item.offset .. cursor], true, true);
                atomExpected = false;
                continue;
            } else if (eggex && raw == "%" && rest.length && nameStart(rest[0])) {
                do { ++cursor; } while (cursor < bytes.length && namePart(bytes[cursor]));
                id = "Expr_Symbol";
            } else if ((raw == "!" || raw == "~") && rest.startsWith("~")) {
                cursor += raw == "!" && rest.startsWith("~~") ? 2 : 1;
                id = expressionId(item, bytes[item.offset .. cursor]);
            } else if (rest.startsWith("=") && (raw == "//" || raw == "**" ||
                    raw == "<<" || raw == ">>" || (raw.length == 1 && "+-*/%&|^".indexOf(raw[0]) >= 0))) {
                ++cursor;
                id = raw == "**" ? "Expr_DStarEqual" : raw == "//" ? "Expr_DSlashEqual" : id ~ "Equal";
            } else if (raw == "$" && rest.length && (namePart(rest[0]) || "{!@#$*-?".indexOf(rest[0]) >= 0)) {
                cursor = item.offset + variable(output, bytes[item.offset .. $]);
                lexer.skipScalarExpansion(cursor);
                atomExpected = false;
                continue;
            } else if (raw == "$" && rest.startsWith("'")) {
                unsupported(offset(raw));
            }
            if (cursor != lexer.offset) lexer.skipScalarExpansion(cursor);
            if (!id.length) unsupported(offset(raw));
            emit(output, id, bytes[item.offset .. cursor]);
        }
    }

    // Re-enter the command parser for captures in words, quotes and
    // expressions. A quoted ')' belongs to the child, not its parent.
    private size_t commandSub(ref SourceToken[] output, string bytes) {
        import yshd.program : commandFragmentClose;
        if (bytes.startsWith("$((")) {
            import yshd.arith : shellArithmeticEnd;
            const end = shellArithmeticEnd(bytes, 1);
            emit(output, "Left_DollarDParen", bytes[0 .. 3]);
            arithmetic(output, bytes[3 .. end - 2]);
            emit(output, "Arith_RParen", bytes[end - 2 .. end - 1]);
            emit(output, "Right_DollarDParen", bytes[end - 1 .. end]);
            return end;
        }
        string kind;
        switch (bytes[0]) {
        case '$': kind = "Left_DollarParen"; break;
        case '@': kind = "Left_AtParen"; break;
        case '^': kind = "Left_CaretParen"; break;
        case '<': kind = "Left_ProcSubIn"; break;
        case '>': kind = "Left_ProcSubOut"; break;
        default: unsupported(offset(bytes));
        }
        const end = commandFragmentClose(bytes, 2, options_, null);
        emit(output, kind, bytes[0 .. 2]);
        captureBody(output, bytes[2 .. end]);
        emit(output, "Eof_RParen", bytes[end .. end + 1]);
        return end + 1;
    }

    private void captureBody(ref SourceToken[] output, string inner, bool endsAtBacktick = false) {
        import yshd.program : parseProgram;
        import yshd.state : ReturnMode;
        import yshd.lexer : HereDocumentPolicy;
        auto child = new SourceTokenTape(inner, options_);
        child.endsAtBacktick_ = endsAtBacktick;
        parseProgram(inner, ReturnMode.shell, options_, null, false, false, false,
            null, null, HereDocumentPolicy.disallow, null, null, null, null, child);
        // The slice ends before the closing delimiter. An expression
        // command needs its own newline or semicolon before that token.
        if (child.finalExpressionCommand_) {
            auto error = new ParseError(endsAtBacktick ? "Unexpected token in expression mode" :
                "Syntax error in expression (near Id.Eof_RParen)");
            error.locate(source_, offset(inner) + inner.length);
            throw error;
        }
        child.appendTokens(output);
    }

    private size_t backtick(ref SourceToken[] output, string bytes) {
        import yshd.lexer : readBacktickCommand;
        size_t end;
        // Use the lexer's boundary but keep escapes as written. Only
        // command execution parses the unescaped backtick body.
        readBacktickCommand(bytes, end, false);
        emit(output, "Left_Backtick", bytes[0 .. 1]);
        captureBody(output, bytes[1 .. end - 1], true);
        emit(output, "Eof_Backtick", bytes[end - 1 .. end]);
        return end;
    }

    private size_t expressionSub(ref SourceToken[] output, string bytes, bool quoted) {
        import yshd.program : ProgramParser;
        const shell = bytes[0] == '$' && options_ !is null && !options_.get("parse_ysh_expr_sub");
        const close = quoted ? ProgramParser.substitutionClose(bytes, 1, '[', ']') : bytes.length - 1;
        if (close <= 2 || close >= bytes.length || bytes[close] != ']') unsupported(offset(bytes));
        emit(output, bytes[0] == '$' ? "Left_DollarBracket" : "Lit_AtLBracket", bytes[0 .. 2]);
        if (shell) arithmetic(output, bytes[2 .. close]);
        else expression(output, bytes[2 .. close]);
        emit(output, shell ? "Arith_RBracket" : "Op_RBracket", bytes[close .. close + 1]);
        return close + 1;
    }

    // Use the pattern lexer on the complete span retained by readExtendedGlob.
    // A pipe in a quoted word or command substitution is not an arm boundary.
    private size_t extendedGlob(ref SourceToken[] output, string bytes) {
        import yshd.syntax_tree : extendedGlobId;
        auto lexer = new Lexer(bytes, true, 0, false, options_);
        size_t cursor;
        do {
            auto token = lexer.next();
            while (cursor < token.offset && bytes[cursor .. token.offset].startsWith("\\\n")) {
                emit(output, "Ignored_LineCont", bytes[cursor .. cursor + 2]);
                cursor += 2;
            }
            if (cursor != token.offset) unsupported(offset(bytes) + cursor);
            if (token.kind == TokenKind.at && lexer.canOpenLeadingAtExtendedGlob &&
                    (!cursor || options_ is null || !options_.spliceSyntax().enabled))
                token = lexer.openLeadingAtExtendedGlob();
            auto raw = bytes[cursor .. lexer.offset];
            string kind;
            switch (token.kind) {
            case TokenKind.extendedGlobOpen: kind = extendedGlobId(raw[0]); break;
            case TokenKind.extendedGlobPipe: kind = "Op_Pipe"; break;
            case TokenKind.extendedGlobClose: kind = "Right_ExtGlob"; break;
            case TokenKind.name:
                kind = raw.length == 1 && "@*+!?$".indexOf(raw[0]) >= 0 ? "Lit_Other" : "Lit_Chars";
                break;
            case TokenKind.charValue: kind = "Lit_EscapedChar"; break;
            case TokenKind.doubleQuoted: case TokenKind.stringValue:
                quote(output, raw, token.kind == TokenKind.doubleQuoted);
                break;
            case TokenKind.dollar:
                auto rest = bytes[cursor .. $];
                auto length = rest.startsWith("$[") ? expressionSub(output, rest, true) : variable(output, rest);
                lexer.skipScalarExpansion(cursor + length);
                break;
            case TokenKind.at:
                if (!lexer.canOpenLeadingAtExtendedGlob) unsupported(offset(raw));
                lexer.skipScalarExpansion(cursor + commandSub(output, bytes[cursor .. $]));
                break;
            default: unsupported(offset(bytes) + cursor);
            }
            if (kind.length) emit(output, kind, raw);
            cursor = lexer.offset;
        } while (lexer.inExtendedGlobArm);
        return cursor;
    }

    // The evaluator may treat a subscript as an associative key. Inspection
    // uses the arithmetic grammar regardless of the array's runtime type.
    private void arithmetic(ref SourceToken[] output, string bytes, bool slice = false, bool parsed = false) {
        import yshd.arith : arithmeticSpans, arithmeticLiteralId, parseShellArithmetic, parseShellArithmeticSlice;
        const first = output.length;
        arithmeticSpans(bytes, (string id, string word) {
            if (id.length) {
                emit(output, id, word);
                return;
            }
            while (word.length) {
                size_t size;
                auto kind = arithmeticLiteralId(word, size);
                if (kind.length) emit(output, kind, word[0 .. size]);
                else if (word[0] == '"' || word[0] == '\'') size = argumentQuote(output, word);
                else if (word[0] == '$') {
                    size = word.startsWith("$[") ? expressionSub(output, word, true) : variable(output, word);
                    if (size == 1) {
                        auto error = new ParseError("Unexpected token while parsing arithmetic: '$'");
                        error.locate(source_, offset(word));
                        throw error;
                    }
                } else if (word.startsWith("\\\n")) {
                    size = 2;
                    emit(output, "Ignored_LineCont", word[0 .. size]);
                } else unsupported(offset(word));
                word = word[size .. $];
            }
        });
        if (parsed) return;
        if (options_ !is null && options_.get("no_parse_sh_arith")) {
            foreach (token; output[first .. $]) {
                if (token.kind.startsWith("Ignored_")) continue;
                auto error = new ParseError("POSIX shell arithmetic isn't allowed (no_parse_sh_arith)");
                error.locate(source_, offset(token.bytes), token.bytes.length);
                throw error;
            }
        }
        // A closing bracket alone cannot validate an incomplete operand.
        try {
            if (slice) parseShellArithmeticSlice(bytes, options_);
            else parseShellArithmetic(bytes, options_);
        } catch (ParseError error) {
            error.locate(source_, offset(bytes));
            throw error;
        }
        // The slice parser permits an omitted length for compatibility.
        // In strict mode only an omitted second colon means "to the end".
        if (slice && options_ !is null && options_.get("strict_parse_slice")) {
            foreach_reverse (token; output[first .. $]) {
                if (token.kind.startsWith("Ignored_")) continue;
                if (token.kind == "Arith_Colon") {
                    auto error = new ParseError("Slice length: Add explicit zero, or omit : for N (strict_parse_slice)");
                    error.locate(source_, offset(token.bytes));
                    throw error;
                }
                break;
            }
        }
    }

    private size_t argumentQuote(ref SourceToken[] output, string bytes) {
        import yshd.lexer : ParameterWordMode;
        auto lexer = new Lexer(bytes, true, 0, false, options_, [], 0, true, ParameterWordMode.argument);
        auto token = lexer.next();
        if (token.kind != TokenKind.doubleQuoted && token.kind != TokenKind.stringValue)
            unsupported(offset(bytes));
        quote(output, bytes[0 .. lexer.offset], bytes[0] == '"');
        return lexer.offset;
    }

    // Test operands in double quotes have a different lexer than unquoted
    // patterns. Preserve the original physical bytes, including escapes and
    // line endings, and re-enter the command parser for nested captures.
    private void parameterWord(ref SourceToken[] output, string bytes, bool quoted) {
        size_t parts, lastPart;
        bool sawQuote;
        while (bytes.length) {
            const ch = bytes[0];
            size_t size = 1;
            string kind;
            if (ch == '$') {
                // A nested parameter begins in the unquoted argument grammar.
                lastPart = output.length;
                size = bytes.startsWith("$[") ? expressionSub(output, bytes, true) : variable(output, bytes);
            } else if (ch == '"' || (!quoted && ch == '\'')) {
                lastPart = output.length;
                sawQuote = true;
                size = argumentQuote(output, bytes);
            } else if (ch == '\\') {
                if (bytes.length == 1) unsupported(offset(bytes));
                size = 2;
                if (bytes[1] == '\n') kind = "Ignored_LineCont";
                else if (!quoted || "$`\"\\}".indexOf(bytes[1]) >= 0) kind = "Lit_EscapedChar";
                else { size = 1; kind = "Lit_BadBackslash"; }
            } else if (ch == '`') {
                size = backtick(output, bytes);
            } else if (ch == '}') {
                unsupported(offset(bytes));
            } else if (!quoted && bytes.length > 1 && bytes[1] == '(' && "<>".indexOf(ch) >= 0) {
                size = commandSub(output, bytes);
            } else if (!quoted && bytes.length > 1 && bytes[1] == '(' && "!?+*".indexOf(ch) >= 0) {
                size = extendedGlob(output, bytes);
            } else if (!quoted && (bytes.startsWith("@(") || bytes.startsWith(",("))) {
                unsupported(offset(bytes));
            } else {
                kind = parameterLiteralId(ch, quoted);
                if (!kind.length) {
                    kind = "Lit_Chars";
                    while (size < bytes.length && bytes[size - 1] != '\n' &&
                            "\"`\\}".indexOf(bytes[size]) < 0 &&
                            (quoted || bytes[size] != '\'') && !parameterLiteralId(bytes[size], quoted)) ++size;
                }
            }
            if (kind.length) emit(output, kind, bytes[0 .. size]);
            if (kind != "Ignored_LineCont") ++parts;
            bytes = bytes[size .. $];
        }
        // In a double-quoted test operand (including a here document), a
        // quote must stand alone in YSH. A capture is one part regardless
        // of how many tokens its child parser emitted.
        if (quoted && sawQuote && parts > 1 && options_ !is null && options_.get("no_parse_word_join")) {
            auto error = new ParseError("Invalid quoted word part in YSH (OILS-ERR-17)");
            auto token = output[lastPart];
            error.locate(source_, offset(token.bytes), token.bytes.length);
            throw error;
        }
    }

    private size_t bracedVariable(ref SourceToken[] output, string bytes, bool quoted) {
        import yshd.program : ProgramParser, hasParameterPrefix, parameterExpansionClose;
        import yshd.lexer : HereDocumentPolicy;
        const close = parameterExpansionClose(bytes, 1, quoted, options_, null, HereDocumentPolicy.disallow, null);
        auto parameter = bytes[2 .. close];
        emit(output, "Left_DollarBrace", bytes[0 .. 2]);
        const prefix = hasParameterPrefix(parameter) ? parameter[0 .. 1] : "";
        if (prefix.length) {
            emit(output, parameterNameId(prefix), prefix);
            parameter = parameter[1 .. $];
        }
        if (!parameter.length) unsupported(offset(bytes));
        size_t end = 1;
        if (nameStart(parameter[0])) while (end < parameter.length && namePart(parameter[end])) ++end;
        else if (digit(parameter[0])) while (end < parameter.length && digit(parameter[end])) ++end;
        auto name = parameter[0 .. end];
        auto nameId = parameterNameId(name);
        if (!nameId.length) unsupported(offset(name));
        emit(output, nameId, name);
        auto suffix = parameter[end .. $];
        if (suffix.startsWith("[")) {
            const right = ProgramParser.substitutionClose(suffix, 0, '[', ']');
            emit(output, "VOp2_LBracket", suffix[0 .. 1]);
            auto index = suffix[1 .. right];
            if (index == "@" || index == "*") {
                emit(output, index == "@" ? "Lit_At" : "Arith_Star", index);
            } else {
                size_t start;
                while (start < index.length && " \t\r\n".indexOf(index[start]) >= 0) ++start;
                if (start == index.length) {
                    auto error = new ParseError("Token can't be used in prefix position");
                    error.locate(source_, offset(suffix) + right);
                    throw error;
                }
                // Lookahead selects a whole-array operator even past spaces,
                // but that grammar consumes exactly one token before ']'.
                if (index[start] == '@' || index[start] == '*') {
                    auto error = new ParseError("Expected ] to close subscript");
                    error.locate(source_, offset(index) + (start ? start : 1));
                    throw error;
                }
                arithmetic(output, index);
            }
            emit(output, "Arith_RBracket", suffix[right .. right + 1]);
            suffix = suffix[right + 1 .. $];
        }
        string rightId = "Right_DollarBrace";
        if (suffix.length) {
            auto id = ProgramParser.parameterOperatorId(suffix, prefix == "!", end);
            if (!id.length || prefix == "#") unsupported(offset(suffix));
            emit(output, id, suffix[0 .. end]);
            if (id == "VOp2_Colon") {
                arithmetic(output, suffix[end .. $], true);
                rightId = "Arith_RBrace";
            } else {
                const inheritQuote = id.startsWith("VTest_") || id.startsWith("VOpYsh_");
                parameterWord(output, suffix[end .. $], quoted && inheritQuote);
            }
        }
        emit(output, rightId, bytes[close .. close + 1]);
        return close + 1;
    }

    private size_t variable(ref SourceToken[] output, string bytes, bool doubleQuoted = false) {
        assert(bytes[0] == '$');
        if (bytes.startsWith("$(")) return commandSub(output, bytes);
        if (bytes.startsWith("$[")) return expressionSub(output, bytes, doubleQuoted);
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
                return bracedVariable(output, bytes, doubleQuoted);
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

    private void quote(ref SourceToken[] output, string bytes, bool doubleQuoted, bool inExpression = false) {
        const delimiter = doubleQuoted ? '"' : '\'';
        size_t opening = 1;
        bool j8Escapes;
        char prefix = '\0';
        string kind;
        if (bytes[0] == delimiter)
            kind = doubleQuoted ? "Left_DoubleQuote" : "Left_SingleQuote";
        else if (doubleQuoted && bytes.startsWith("$\"")) {
            kind = "Left_DollarDoubleQuote";
            ++opening;
        } else if (doubleQuoted && inExpression && bytes.startsWith(`^"`)) {
            kind = "Left_CaretDoubleQuote";
            ++opening;
        } else if (!doubleQuoted && bytes.length > 2 && bytes[1] == '\'' &&
                "rub".indexOf(bytes[0]) >= 0) {
            prefix = bytes[0];
            kind = singleQuoteId(prefix, false);
            j8Escapes = bytes[0] != 'r';
            if (inExpression) ++opening;
            else {
                emit(output, "Lit_Chars", bytes[0 .. 1]);
                bytes = bytes[1 .. $];
            }
        } else unsupported(offset(bytes));
        if (bytes.length < opening + 1 || bytes[$ - 1] != delimiter) unsupported(offset(bytes));
        const right = doubleQuoted ? "Right_DoubleQuote" : "Right_SingleQuote";
        const triple = bytes.length >= opening + 5 && bytes[opening] == delimiter &&
            bytes[opening + 1] == delimiter;
        const closing = triple ? 3 : 1;
        if (triple) {
            // A command-mode triple opener is three tokens, including the
            // empty quoted word that caused the parser to change modes.
            if (!inExpression) {
                emit(output, kind, bytes[0 .. opening]);
                emit(output, right, bytes[opening .. opening + 1]);
                bytes = bytes[opening + 1 .. $];
                opening = 1;
            } else opening += 2;
            if (doubleQuoted) {
                if (kind == "Left_CaretDoubleQuote") unsupported(offset(bytes));
                kind = inExpression && kind == "Left_DollarDoubleQuote" ?
                    "Left_DollarTDoubleQuote" : "Left_TDoubleQuote";
            } else kind = singleQuoteId(prefix, true);
        }
        emit(output, kind, bytes[0 .. opening]);
        quoteBody(output, bytes[opening .. $ - closing], delimiter, triple, j8Escapes);
        foreach (i; bytes.length - closing .. bytes.length) emit(output, right, bytes[i .. i + 1]);
    }

    private void quoteBody(ref SourceToken[] output, string bytes, char delimiter,
            bool triple = false, bool j8Escapes = false) {
        const doubleQuoted = delimiter == '"';
        auto body = bytes;
        auto start = output.length;
        size_t[] lineStarts;
        while (body.length) {
            const lineStart = body.ptr == bytes.ptr || bytes[body.ptr - bytes.ptr - 1] == '\n';
            size_t size = 1;
            string kind = "Lit_Chars";
            auto ch = body[0];
            if (ch == delimiter) {
                kind = doubleQuoted ? "Right_DoubleQuote" : "Right_SingleQuote";
            } else if (j8Escapes && ch == '\\') {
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
            } else if (doubleQuoted && ch == '`') {
                body = body[backtick(output, body) .. $];
                continue;
            } else if (doubleQuoted && ch == '\\') {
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
                if (triple && lineStart && body.ptr != bytes.ptr)
                    lineStarts ~= output.length;
                while (size < body.length && body[size - 1] != '\n' && body[size] != delimiter &&
                        (!j8Escapes || body[size] != '\\') &&
                        (!doubleQuoted || "$`\\".indexOf(body[size]) < 0)) ++size;
            }
            emit(output, kind, body[0 .. size]);
            body = body[size .. $];
        }
        // The tape retains the initial and final whitespace tokens even
        // though the expression tree omits them. Don't touch tokens inside
        // substitutions: their indentation belongs to their own parser.
        if (triple && output.length > start + 1 && output[$ - 1].kind == "Lit_Chars") {
            auto indent = TripleQuoteMargins(null, output[$ - 1].bytes, true).indent;
            if (indent.length) foreach (index; lineStarts) {
                if (index == output.length - 1 || !output[index].bytes.startsWith(indent)) continue;
                output[index] = SourceToken("Lit_CharsWithoutPrefix", output[index].bytes[indent.length .. $]);
            }
        }
    }

    // <<- removes leading tabs before any nested parser sees the body. Use
    // the lexer's input for the whole expansion, then put prefix tokens back
    // at physical line starts, even inside a parameter word or capture.
    private void tabbedDocument(ref SourceToken[] output, string physical, string body) {
        auto child = new SourceTokenTape(body, options_);
        SourceToken[] tokens;
        try child.quoteBody(tokens, body, '"');
        catch (ParseError error) {
            auto loc = &error.sourceSpan;
            if (loc.source !is null && isSlice(loc.source, body)) {
                size_t pos = loc.source.ptr - body.ptr + loc.offset;
                for (size_t i; i < physical.length && i <= pos; ++i) {
                    if (i && physical[i - 1] != '\n') continue;
                    while (i < physical.length && physical[i] == '\t') { ++pos; ++i; }
                }
                loc.source = source_;
                loc.offset = offset(physical) + pos;
            }
            throw error;
        }
        size_t cursor;
        foreach (token; tokens) {
            if ((!cursor || physical[cursor - 1] == '\n') && physical[cursor .. $].startsWith("\t")) {
                while (cursor < physical.length && physical[cursor] == '\t') ++cursor;
                emit(output, "Lit_CharsWithoutPrefix", "");
            }
            // A token may not straddle a removed prefix.
            if (!physical[cursor .. $].startsWith(token.bytes)) unsupported(offset(physical) + cursor);
            emit(output, token.kind, physical[cursor .. cursor + token.bytes.length]);
            cursor += token.bytes.length;
        }
        if (cursor != physical.length) unsupported(offset(physical) + cursor);
    }

    private void renderDocument(ref SourceToken[] output, SourceSpan span) {
        auto bytes = source_[span.start .. span.end];
        const beforeNewline = bytes.length - (bytes[$ - 1] == '\n');
        const end = bytes[0 .. beforeNewline].lastIndexOf('\n') + 1;
        auto body = bytes[0 .. end];
        auto terminator = bytes[end .. $];
        if (span.quoted) {
            while (body.length) {
                const next = body.indexOf('\n') + 1;
                auto line = body[0 .. next];
                if (span.stripTabs) while (line.startsWith("\t")) line = line[1 .. $];
                emit(output, "Lit_CharsWithoutPrefix", "");
                emit(output, "Lit_Chars", line);
                body = body[next .. $];
            }
        } else {
            // The expandable body has its own virtual lexer and EOF.
            if (span.stripTabs && span.documentBody.length != body.length)
                tabbedDocument(output, body, span.documentBody);
            else quoteBody(output, body, '"');
            emit(output, "Eof_Real", "");
        }
        if (span.stripTabs) while (terminator.startsWith("\t")) terminator = terminator[1 .. $];
        emit(output, "Lit_CharsWithoutPrefix", "");
        emit(output, "Undefined_Tok", terminator);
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
                literal(output, source_[literalStart .. cursor], word.mode);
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
                    literal(output, source_[literalStart .. start], word.mode);
                    emit(output, "Lit_PathStar", part.source);
                    literalStart = past;
                }
                break;
            case TokenKind.stringValue: case TokenKind.doubleQuoted: case TokenKind.charValue:
            case TokenKind.dollar:
                if (word.mode == SpanMode.regex && part.source == "$") break;
                literal(output, source_[literalStart .. start], word.mode);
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
            case TokenKind.processSubIn: case TokenKind.processSubOut:
                literal(output, source_[literalStart .. start], word.mode);
                if (commandSub(output, part.source) != part.source.length) unsupported(start);
                literalStart = past;
                break;
            case TokenKind.extendedGlobOpen:
                literal(output, source_[literalStart .. start], word.mode);
                if (extendedGlob(output, part.source) != part.source.length) unsupported(start);
                literalStart = past;
                break;
            case TokenKind.backtickSubstitution:
                literal(output, source_[literalStart .. start], word.mode);
                if (backtick(output, part.source) != part.source.length) unsupported(start);
                literalStart = past;
                break;
            case TokenKind.at:
                if (part.source.startsWith("@(")) {
                    literal(output, source_[literalStart .. start], word.mode);
                    if (commandSub(output, part.source) != part.source.length) unsupported(start);
                    literalStart = past;
                    break;
                }
                if (part.source.startsWith("@[")) {
                    literal(output, source_[literalStart .. start], word.mode);
                    expressionSub(output, part.source, false);
                    literalStart = past;
                    break;
                }
                // In OSH a literal @ and the name can be separate parser
                // parts, while YSH retains @name as one splice.
                break;
            default: break;
            }
            cursor = past;
        }
        literal(output, source_[literalStart .. cursor], word.mode);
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

    private void appendTokens(ref SourceToken[] tokens) {
        sort!((left, right) => left.start < right.start)(spans_);
        size_t cursor;
        GapState state;
        foreach (span; spans_) {
            if (span.start < cursor) unsupported(span.start);
            gap(tokens, source_[cursor .. span.start], state);
            if (span.mode == SpanMode.document) renderDocument(tokens, span);
            else if (span.mode == SpanMode.expression) expression(tokens, source_[span.start .. span.end]);
            else if (span.mode == SpanMode.arithmetic) arithmetic(tokens, source_[span.start .. span.end], false, true);
            else if (span.kind.length) emit(tokens, span.kind, source_[span.start .. span.end]);
            else renderWord(tokens, span);
            cursor = span.end;
            state = span.mode == SpanMode.document ? GapState.lineStart : GapState.afterWord;
        }
        gap(tokens, source_[cursor .. $], state);
        if (state == GapState.operand) unsupported(source_.length);
    }

    SourceTokenReport report() {
        SourceToken[] tokens;
        appendTokens(tokens);
        if (expressionEof_) emit(tokens, "Eof_Real", "");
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
    auto captured = sourceTokenReport("echo $(echo body)", options, label, false);
    assert(captured.output.indexOf("Left_DollarParen") >= 0 && captured.output.indexOf("Eof_RParen") >= 0);
    auto nested = sourceTokenReport("echo $(echo $((1 + 2)))", options, label, false);
    assert(nested.output == `
    0 Lit_Chars            'echo'
    1 WS_Space             ' '
    2 Left_DollarParen     '$('
    3 Lit_Chars            'echo'
    4 WS_Space             ' '
    5 Left_DollarDParen    '$(('
    6 Lit_Digits           '1'
    7 Ignored_Space        ' '
    8 Arith_Plus           '+'
    9 Ignored_Space        ' '
   10 Lit_Digits           '2'
   11 Arith_RParen         ')'
   12 Right_DollarDParen   ')'
   13 Eof_RParen           ')'
   14 Eof_Real             ''
`[1 .. $]);
    assert(nested.diagnostic == "(15 tokens)\n");
    assertThrown!ParseError(sourceTokenReport("echo $(echo $((1 + )))", options, label, false));
    assertThrown!ParseError(sourceTokenReport("echo value ∧ # trailing", options, label, false));
    auto strict = new ShellOptions(true);
    assertThrown!ParseError(sourceTokenReport("echo 12\"value\"", strict, label, false));
    assertThrown!ParseError(sourceTokenReport(`echo "$"`, strict, label, false));
}

unittest {
    import std.algorithm.searching : count;
    import std.exception : assertThrown;
    import yshd.program : sourceTokenReport;
    auto ysh = new ShellOptions(true);
    auto osh = new ShellOptions();
    string tokens(string source, ShellOptions mode = null) {
        return sourceTokenReport(source, mode is null ? ysh : mode, "[ -c flag ]", false).output;
    }

    assert(tokens("proc walk (x) { for i, v in @xs { break 1 } }") == `
    0 KW_Proc              'proc'
    1 WS_Space             ' '
    2 Lit_Chars            'walk'
    3 Ignored_Space        ' '
    4 Op_LParen            '('
    5 Expr_Name            'x'
    6 Op_RParen            ')'
    7 Ignored_Space        ' '
    8 Lit_LBrace           '{'
    9 WS_Space             ' '
   10 KW_For               'for'
   11 WS_Space             ' '
   12 Lit_Chars            'i'
   13 Lit_Comma            ','
   14 WS_Space             ' '
   15 Lit_Chars            'v'
   16 WS_Space             ' '
   17 KW_In                'in'
   18 WS_Space             ' '
   19 Lit_Splice           '@xs'
   20 WS_Space             ' '
   21 Lit_LBrace           '{'
   22 WS_Space             ' '
   23 ControlFlow_Break    'break'
   24 WS_Space             ' '
   25 Lit_Number           '1'
   26 WS_Space             ' '
   27 Lit_RBrace           '}'
   28 WS_Space             ' '
   29 Lit_RBrace           '}'
   30 Eof_Real             ''
`[1 .. $]);
    auto typed = tokens("func add(\n x Int, # arg\n y Int = 3\n) => Int { return (x + y) }");
    assert(typed.indexOf("Expr_Name            'add'") >= 0 && typed.indexOf("Ignored_Comment      '# arg'") >= 0);
    assert(typed.count("Op_Newline") == 3 && typed.count("Expr_RDArrow") == 1);
    assert(typed.count("ControlFlow_Return") == 1 && typed.count("Arith_Plus") == 1);
    auto grouped = tokens("typed proc p(a, ...rest; x Int = 2; y = null; b Command) { return 2 }");
    assert(grouped.count("KW_Typed") == 1 && grouped.count("Expr_Ellipsis") == 1);
    assert(grouped.count("Op_Semi") == 3 && grouped.count("Expr_Null") == 1);
    auto legacy = tokens(`for i in "a" "$b"; do continue; done`, osh);
    assert(legacy.count("KW_Do ") == 1 && legacy.count("KW_Done") == 1 && legacy.count("VSub_DollarName") == 1);
    assert(tokens("for i in (1 ..= 3) { echo $i }").count("Expr_DDotEqual") == 1);
    assertThrown!ParseError(tokens("for i in (xs) { echo $i }", osh));
    auto arithmetic = tokens("for ((i=0;i<3;i++)); do (( sum += i )); done", osh);
    assert(arithmetic.count("Arith_Semi") == 2 && arithmetic.count("Arith_RParen") == 3);
    assert(arithmetic.count("Op_DRightParen") == 1 && arithmetic.count("Op_DLeftParen") == 2);
    assertThrown!ParseError(tokens("for ((i=0;i<3)); do echo $i; done", osh));
    auto initializer = tokens("x=() x+=(one \"two words\")", osh);
    assert(initializer.count("Right_Initializer") == 2 && initializer.count("Lit_VarLike") == 2);
    auto test = tokens("[[ ! ( -n \"$x\" && $x =~ (one|two) ) ]]", osh);
    assert(test.count("BoolUnary_n") == 1 && test.count("Right_BashRegexGroup") == 1);
    assertThrown!ParseError(tokens("[[ -n $x ]]"));
    assertThrown!ParseError(tokens("echo prior\nproc x:y { echo invalid }"));
    assertThrown!ParseError(tokens("for i,x in (xs) { echo $i }"));
    assertThrown!ParseError(tokens("func f() { return ((2)) }"));
}

unittest {
    import std.algorithm.searching : count;
    import std.exception : assertThrown;
    import yshd.program : sourceTokenReport;

    auto osh = new ShellOptions();
    auto ysh = new ShellOptions(true);
    string tokens(string source, ShellOptions options) {
        return sourceTokenReport(source, options, "[ -c flag ]", false).output;
    }
    assert(tokens(`echo "${x[i+1]: -2:1}"`, osh) == `
    0 Lit_Chars            'echo'
    1 WS_Space             ' '
    2 Left_DoubleQuote     '"'
    3 Left_DollarBrace     '${'
    4 VSub_Name            'x'
    5 VOp2_LBracket        '['
    6 Lit_ArithVarLike     'i'
    7 Arith_Plus           '+'
    8 Lit_Digits           '1'
    9 Arith_RBracket       ']'
   10 VOp2_Colon           ':'
   11 Ignored_Space        ' '
   12 Arith_Minus          '-'
   13 Lit_Digits           '2'
   14 Arith_Colon          ':'
   15 Lit_Digits           '1'
   16 Arith_RBrace         '}'
   17 Right_DoubleQuote    '"'
   18 Eof_Real             ''
`[1 .. $]);
    auto index = tokens(`echo ${x[y[2#11] ? "$key" : ${z[0]}]:-empty}`, osh);
    assert(index.count("VOp2_LBracket") == 2 && index.count("Arith_LBracket") == 1);
    assert(index.count("Lit_Pound") == 1 && index.count("VSub_DollarName") == 1);
    assert(index.count("Arith_Colon") == 1 && index.count("VTest_ColonHyphen") == 1);
    assert(tokens("echo $[1+2]", osh).count("Lit_Digits") == 2);
    assert(tokens("echo $[1+2]", ysh).count("Expr_DecInt") == 2);
    assert(tokens("echo ${x[@]} ${x[*]}", ysh).count("Arith_RBracket") == 2);
    assertThrown!ParseError(tokens("echo ${x[i+1]}", ysh));
    ysh.set("no_parse_sh_arith", false);
    assert(tokens("echo ${x[i+1]}", ysh) == tokens("echo ${x[i+1]}", osh));
    assertThrown!ParseError(tokens("echo ${x:1:}", ysh));
    assert(tokens("echo ${x:1:}", osh).count("Arith_RBrace") == 1);
    foreach (bad; ["${x[1+]}", "${x[ ]}", "${x[@1]}", "${x[1:2]}", "${x[$]}"])
        assertThrown!ParseError(tokens("echo first\necho " ~ bad, osh));
}

unittest {
    import core.sys.posix.unistd : getpid;
    import std.algorithm.searching : count;
    import std.exception : assertThrown;
    import std.file : exists, mkdir, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import yshd.program : sourceTokenReport;

    auto options = new ShellOptions(true);
    string tokens(string source) {
        return sourceTokenReport(source, options, "[ -c flag ]", false).output;
    }
    assert(tokens(`write "${x:-${items[@]}}" @lines`) == `
    0 Lit_Chars            'write'
    1 WS_Space             ' '
    2 Left_DoubleQuote     '"'
    3 Left_DollarBrace     '${'
    4 VSub_Name            'x'
    5 VTest_ColonHyphen    ':-'
    6 Left_DollarBrace     '${'
    7 VSub_Name            'items'
    8 VOp2_LBracket        '['
    9 Lit_At               '@'
   10 Arith_RBracket       ']'
   11 Right_DollarBrace    '}'
   12 Right_DollarBrace    '}'
   13 Right_DoubleQuote    '"'
   14 WS_Space             ' '
   15 Lit_Splice           '@lines'
   16 Eof_Real             ''
`[1 .. $]);
    auto patterns = tokens(`echo "${x##*/}" ${name//a/b} ${!ref} ${#value} ${12}`);
    foreach (id; ["VOp1_DPound", "Lit_Other", "VOp2_Slash", "VSub_Bang", "VSub_Pound", "VSub_Number"])
        assert(patterns.indexOf(id) >= 0, patterns);
    assertThrown!ParseError(tokens("echo $(var x = 1)"));
    assert(tokens("echo $(var x = 1;)").count("Eof_RParen") == 1);
    auto arrays = tokens(`var xs = [ :||, :| "a b" $(echo hi | cat) |, %(foo bar) ]`);
    assert(arrays.count("Left_ColonPipe") == 2 && arrays.count("Op_Pipe") == 3);
    assert(arrays.count("Left_PercentParen") == 1 && arrays.count("Right_Initializer") == 1);
    assert(arrays.count("Eof_RParen") == 1);
    assertThrown!ParseError(tokens("var x = 5%(1+1)"));
    assert(tokens("var x = 5 % (1+1)").count("Arith_Percent") == 1);
    auto lines = tokens("... echo\n  a b\n  ;");
    assert(lines.count("Op_Newline") == 2 && lines.count("Lit_TDot") == 1 && lines.count("Op_Semi") == 1);
    auto lazyArgs = tokens(`if (x) { cmd [x === 1] { echo pre+(a|?(b|c)) } } else { echo other }`);
    assert(lazyArgs.count("Op_Pipe") == 2 && lazyArgs.count("Right_ExtGlob") == 2);
    assert(lazyArgs.count("Lit_LBrace") == 3 && lazyArgs.count("Lit_RBrace") == 3);
    assert(lazyArgs.indexOf("Expr_TEqual") >= 0 && lazyArgs.indexOf("KW_Else") >= 0, lazyArgs);
    assert(tokens("call f(1)").count("Eof_Real") == 2);
    assert(tokens("call f(1)\n").count("Eof_Real") == 1);
    foreach (operand; ["(3)", "[3]", `"3"`]) {
        auto binary = tokens("var reply = 2^" ~ operand);
        assert(binary.count("Arith_Caret") == 1 && binary.indexOf("Left_Caret") < 0, binary);
    }
    auto osh = new ShellOptions();
    auto original = tokens("echo `echo \\$x` \"a `touch unwanted` b\"");
    auto arms = tokens(`case "$x" in (a | b) touch unwanted ;& ?) echo second ;;& *) echo last ;; esac`);
    assert(arms.count("Right_CasePat") == 3 && arms.count("Op_LParen") == 1);
    assert(arms.count("Op_DSemi ") == 1 && arms.count("Op_SemiAmp") == 1 && arms.count("Op_DSemiAmp") == 1);
    assertThrown!ParseError(tokens("case bare in x) touch unwanted ;; esac"));
    assertThrown!ParseError(tokens("echo before\ncase $x in x) touch unwanted ;;"));
    auto nestedCase = tokens("proc check { case $x in x) case $y in y) echo hi ;; esac ;; esac }");
    assert(nestedCase.count("KW_Case") == 2 && nestedCase.count("KW_Esac") == 2);
    assert(nestedCase.count("Right_CasePat") == 2 && nestedCase.count("Op_DSemi ") == 2);
    assert(original.count("Left_Backtick") == 2 && original.count("Eof_Backtick") == 2);
    assert(original.count("Lit_EscapedChar") == 1 && original.indexOf("VSub_DollarName") < 0);
    assert(options.get("no_parse_backticks"));
    assertThrown!ParseError(tokens("echo first\necho `echo x #`"));
    assertThrown!ParseError(tokens("echo first\necho `echo x # comment`"));
    assert(options.get("no_parse_backticks"));
    auto braces = tokens("echo path{1..3} {x,y} {fd_1} suffix{a}b");
    assert(braces.count("Lit_RedirVarName") == 2);
    assert(braces.count("Lit_LBrace") == 2 && braces.count("Lit_RBrace") == 2);
    assertThrown!ParseError(sourceTokenReport("echo first\ncmd { echo hi; }", osh, "[ -c flag ]", false));
    assert(sourceTokenReport("{ echo hi; }", osh, "[ -c flag ]", false).output.count("Lit_LBrace") == 1);

    auto directory = buildPath(tempDir(), format("grease-source-tokens-%s", getpid()));
    mkdir(directory);
    scope (exit) rmdirRecurse(directory);
    auto sentinel = buildPath(directory, "unwanted");
    auto capture = format(`touch "%s"`, sentinel);
    auto index = format(`echo ${x[$(%s)]:-$((1 + $(%s)))}`, capture, capture);
    assert(sourceTokenReport(index, osh, "[ -c flag ]", false).output.count("Eof_RParen") == 2);
    assertThrown!ParseError(sourceTokenReport(format(`echo ${x[$(%s) +]}`, capture), osh, "[ -c flag ]", false));
    assert(!exists(sentinel));
    auto command = format(`cmd (^[x], ^(echo ${x:-$(%s)})) >"%s"`, capture, sentinel);
    auto nested = tokens(command);
    assert(nested.count("Eof_RParen") == 2 && nested.indexOf("Left_CaretBracket") >= 0);
    assert(nested.indexOf("Left_CaretParen") >= 0 && nested.indexOf("Redir_Great") >= 0);
    auto body = "${x:-$(" ~ capture ~ ")}\n";
    auto inspected = tokens(command ~ "\ncat <<E\n" ~ body ~ "E\n");
    assert(inspected.count("Eof_RParen") == 3 && inspected.count("VTest_ColonHyphen") == 2);
    assert(inspected.count("Eof_Real") == 2 && inspected.count("Undefined_Tok") == 1);
    assert(tokens("cat <<'E'\n" ~ body ~ "E\n").count("Left_DollarBrace") == 0);
    assert(tokens("cat <<A | cat <<B\n" ~ body ~ "A\n${z:-" ~ body ~ "}\nB\n")
        .count("VTest_ColonHyphen") == 3);
    assertThrown!ParseError(tokens("echo first\ncat <<E\n${x:-$(" ~ capture ~ ")\nE\n"));
    assertThrown!ParseError(tokens("echo first\ncat <<E\n${x:-$(" ~ capture ~ "}\nE\n"));
    assertThrown!ParseError(tokens("echo first\ncmd (^(echo bad)"));
    assert(!exists(sentinel));
}

unittest {
    import yshd.program : sourceTokenReport;

    foreach (strict; [false, true]) {
        auto options = new ShellOptions(strict);
        string tokens(string source) {
            return sourceTokenReport(source, options, "[ -c flag ]", false).output;
        }
        auto condition = tokens("if ! cat <<'E'\nx\nE  \t\r\n\nthen echo y; fi\n");
        assert(condition.indexOf(`   14 Undefined_Tok        'E  \t\r\n'
   15 Op_Newline           '\n'
   16 KW_Then              'then'`) >= 0, condition);
        auto pipeline = tokens("while cat <<-A | cat <<B\n\tx\n\tA\ny\nB\ndo echo y; done\n");
        assert(pipeline.indexOf(`   18 Undefined_Tok        'A\n'`) >= 0, pipeline);
        assert(pipeline.indexOf(`   22 Undefined_Tok        'B\n'
   23 KW_Do                'do'`) >= 0, pipeline);
        auto finalLine = tokens("cat <<E\nx\nE");
        assert(finalLine.indexOf(`    8 Undefined_Tok        'E'
    9 Eof_Real             ''`) >= 0, finalLine);
    }
}

unittest {
    import std.exception : collectException;
    import yshd.program : sourceTokenReport;

    // Tab prefixes belong to the virtual reader, even when the next
    // physical line resumes in command mode or closes a substitution.
    foreach (strict; [false, true]) {
        auto source = "cat <<-E\n\t${x:-$(echo a\n\t\t  echo b\n\t)}!\n\tE\n";
        auto report = sourceTokenReport(source, new ShellOptions(strict), "[ -c flag ]", false);
        assert(report.diagnostic == "(28 tokens)\n");
        assert(report.output == `
    0 Lit_Chars            'cat'
    1 WS_Space             ' '
    2 Redir_DLessDash      '<<-'
    3 Lit_Chars            'E'
    4 Op_Newline           '\n'
    5 Lit_CharsWithoutPrefix ''
    6 Left_DollarBrace     '${'
    7 VSub_Name            'x'
    8 VTest_ColonHyphen    ':-'
    9 Left_DollarParen     '$('
   10 Lit_Chars            'echo'
   11 WS_Space             ' '
   12 Lit_Chars            'a'
   13 Op_Newline           '\n'
   14 Lit_CharsWithoutPrefix ''
   15 WS_Space             '  '
   16 Lit_Chars            'echo'
   17 WS_Space             ' '
   18 Lit_Chars            'b'
   19 Op_Newline           '\n'
   20 Lit_CharsWithoutPrefix ''
   21 Eof_RParen           ')'
   22 Right_DollarBrace    '}'
   23 Lit_Chars            '!\n'
   24 Eof_Real             ''
   25 Lit_CharsWithoutPrefix ''
   26 Undefined_Tok        'E\n'
   27 Eof_Real             ''
`[1 .. $], report.output);
    }

    auto joined = "cat <<-E\n\tfirst\n\t\t${x:-\"$(echo a)\"tail}\n\tE\n";
    auto error = collectException!ParseError(
        sourceTokenReport(joined, new ShellOptions(true), "[ -c flag ]", false));
    assert(error !is null && error.msg.indexOf("OILS-ERR-17") >= 0);
    assert(error.sourceSpan.source is joined && error.sourceSpan.offset == joined.indexOf('"'));
    assert(sourceTokenReport(joined, new ShellOptions(), "[ -c flag ]", false)
        .output.indexOf("Eof_RParen") >= 0);
}

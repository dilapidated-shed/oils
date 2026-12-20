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

private struct SourceSpan {
    size_t start;
    size_t end;
    BraceWordPart[] parts;
    string kind;
    bool expression;
    bool document;
    bool quoted;
    bool stripTabs;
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

    // Deferred bodies have their own source spans. More than one header
    // can precede the newline that starts the first body.
    void hereDocument(string bytes, bool quoted, bool stripTabs) {
        auto original = originalBytes(bytes);
        if (!original.length || original != bytes) unsupported(0);
        auto start = offset(original);
        spans_ ~= SourceSpan(start, start + bytes.length, null, null, false, true, quoted, stripTabs);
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
                case '@':
                    if (size < bytes.length && nameStart(bytes[size])) {
                        do { ++size; } while (size < bytes.length && namePart(bytes[size]));
                        kind = "Lit_Splice";
                    } else if (bytes.startsWith("@[")) {
                        ++size;
                        kind = "Lit_AtLBracket";
                    } else kind = "Lit_At";
                    break;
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
            spans_ ~= SourceSpan(offset(original) + start, offset(original) + original.length, null, null, true);
        // ExprCommand reads its terminator in expression mode. When that
        // terminator is EOF the outer command lexer reads it again.
        if ((id == "KW_Call" || id == "Lit_Equals") && offset(original) + original.length == source_.length)
            expressionEof_ = true;
    }

    void expressionSpan(string bytes) {
        auto original = originalBytes(bytes);
        if (!original.length || original != bytes) unsupported(0);
        const start = offset(original);
        spans_ ~= SourceSpan(start, start + original.length, null, null, true);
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
        import yshd.program : commandFragmentClose, parseProgram;
        import yshd.state : ReturnMode;
        import yshd.lexer : HereDocumentPolicy;
        if (bytes.startsWith("$((")) unsupported(offset(bytes));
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
        auto inner = bytes[2 .. end];
        auto child = new SourceTokenTape(inner, options_);
        parseProgram(inner, ReturnMode.shell, options_, null, false, false, false,
            null, null, HereDocumentPolicy.disallow, null, null, null, null, child);
        emit(output, kind, bytes[0 .. 2]);
        child.appendTokens(output);
        emit(output, "Eof_RParen", bytes[end .. end + 1]);
        return end + 1;
    }

    private size_t expressionSub(ref SourceToken[] output, string bytes, bool quoted) {
        import yshd.program : ProgramParser;
        if (bytes[0] == '$' && options_ !is null && !options_.get("parse_ysh_expr_sub"))
            unsupported(offset(bytes));
        const close = quoted ? ProgramParser.substitutionClose(bytes, 1, '[', ']') : bytes.length - 1;
        if (close <= 2 || close >= bytes.length || bytes[close] != ']') unsupported(offset(bytes));
        emit(output, bytes[0] == '$' ? "Left_DollarBracket" : "Lit_AtLBracket", bytes[0 .. 2]);
        expression(output, bytes[2 .. close]);
        emit(output, "Op_RBracket", bytes[close .. close + 1]);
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

    // Test operands in double quotes have a different lexer than unquoted
    // patterns. Preserve the original physical bytes, including escapes and
    // line endings, and re-enter the command parser for nested captures.
    private void parameterWord(ref SourceToken[] output, string bytes, bool quoted) {
        import yshd.lexer : ParameterWordMode;
        while (bytes.length) {
            const ch = bytes[0];
            size_t size = 1;
            string kind;
            if (ch == '$') {
                // A nested parameter begins in the unquoted argument grammar.
                size = bytes.startsWith("$[") ? expressionSub(output, bytes, true) : variable(output, bytes);
            } else if (ch == '"' || (!quoted && ch == '\'')) {
                auto lexer = new Lexer(bytes, true, 0, false, options_, [], 0, true, ParameterWordMode.argument);
                auto token = lexer.next();
                if (token.kind != TokenKind.doubleQuoted && token.kind != TokenKind.stringValue)
                    unsupported(offset(bytes));
                size = lexer.offset;
                quote(output, bytes[0 .. size], ch == '"');
            } else if (ch == '\\') {
                if (bytes.length == 1) unsupported(offset(bytes));
                size = 2;
                if (bytes[1] == '\n') kind = "Ignored_LineCont";
                else if (!quoted || "$`\"\\}".indexOf(bytes[1]) >= 0) kind = "Lit_EscapedChar";
                else { size = 1; kind = "Lit_BadBackslash"; }
            } else if (ch == '`' || ch == '}') {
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
            bytes = bytes[size .. $];
        }
    }

    private size_t bracedVariable(ref SourceToken[] output, string bytes, bool quoted, bool document) {
        import yshd.program : ProgramParser, hasParameterPrefix, parameterExpansionClose;
        import yshd.lexer : HereDocumentPolicy;
        const close = parameterExpansionClose(bytes, 1, quoted, options_, null, HereDocumentPolicy.disallow, null);
        auto parameter = bytes[2 .. close];
        // Expandable documents have a virtual lexer and their own deferred
        // input. Only the simple, contiguous name form is translated there.
        if (document && parameterNameId(parameter) != "VSub_Name") unsupported(offset(bytes));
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
        if (suffix.startsWith("[@]") || suffix.startsWith("[*]")) {
            emit(output, "VOp2_LBracket", suffix[0 .. 1]);
            emit(output, suffix[1] == '@' ? "Lit_At" : "Arith_Star", suffix[1 .. 2]);
            emit(output, "Arith_RBracket", suffix[2 .. 3]);
            suffix = suffix[3 .. $];
        }
        if (suffix.length) {
            auto id = ProgramParser.parameterOperatorId(suffix, prefix == "!", end);
            if (!id.length || prefix == "#" || id == "VOp2_Colon") unsupported(offset(suffix));
            emit(output, id, suffix[0 .. end]);
            const inheritQuote = id.startsWith("VTest_") || id.startsWith("VOpYsh_");
            parameterWord(output, suffix[end .. $], quoted && inheritQuote);
        }
        emit(output, "Right_DollarBrace", bytes[close .. close + 1]);
        return close + 1;
    }

    private size_t variable(ref SourceToken[] output, string bytes, bool doubleQuoted = false,
            bool document = false) {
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
                return bracedVariable(output, bytes, doubleQuoted, document);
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
            bool triple = false, bool j8Escapes = false, bool stripTabs = false, bool document = false) {
        const doubleQuoted = delimiter == '"';
        auto body = bytes;
        auto start = output.length;
        size_t[] lineStarts;
        while (body.length) {
            const lineStart = body.ptr == bytes.ptr || bytes[body.ptr - bytes.ptr - 1] == '\n';
            if (stripTabs && lineStart && body[0] == '\t') {
                while (body.length && body[0] == '\t') body = body[1 .. $];
                emit(output, "Lit_CharsWithoutPrefix", "");
                if (!body.length) break;
            }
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
                size = variable(output, body, true, document);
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
            quoteBody(output, body, '"', false, false, span.stripTabs, true);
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
            case TokenKind.processSubIn: case TokenKind.processSubOut:
                literal(output, source_[literalStart .. start]);
                if (commandSub(output, part.source) != part.source.length) unsupported(start);
                literalStart = past;
                break;
            case TokenKind.extendedGlobOpen:
                literal(output, source_[literalStart .. start]);
                if (extendedGlob(output, part.source) != part.source.length) unsupported(start);
                literalStart = past;
                break;
            case TokenKind.backtickSubstitution:
                unsupported(start);
                break;
            case TokenKind.at:
                if (part.source.startsWith("@(")) {
                    literal(output, source_[literalStart .. start]);
                    if (commandSub(output, part.source) != part.source.length) unsupported(start);
                    literalStart = past;
                    break;
                }
                if (part.source.startsWith("@[")) {
                    literal(output, source_[literalStart .. start]);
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

    private void appendTokens(ref SourceToken[] tokens) {
        sort!((left, right) => left.start < right.start)(spans_);
        size_t cursor;
        GapState state;
        foreach (span; spans_) {
            if (span.start < cursor) unsupported(span.start);
            gap(tokens, source_[cursor .. span.start], state);
            if (span.document) renderDocument(tokens, span);
            else if (span.expression) expression(tokens, source_[span.start .. span.end]);
            else if (span.kind.length) emit(tokens, span.kind, source_[span.start .. span.end]);
            else renderWord(tokens, span);
            cursor = span.end;
            state = span.document ? GapState.lineStart : GapState.afterWord;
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
    assertThrown!ParseError(sourceTokenReport("echo $(echo $((1 + 2)))", options, label, false));
    assertThrown!ParseError(sourceTokenReport("echo value ∧ # trailing", options, label, false));
    auto strict = new ShellOptions(true);
    assertThrown!ParseError(sourceTokenReport("echo 12\"value\"", strict, label, false));
    assertThrown!ParseError(sourceTokenReport(`echo "$"`, strict, label, false));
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
    assertThrown!ParseError(sourceTokenReport("echo first\ncmd { echo hi; }", osh, "[ -c flag ]", false));
    assert(sourceTokenReport("{ echo hi; }", osh, "[ -c flag ]", false).output.count("Lit_LBrace") == 1);

    auto directory = buildPath(tempDir(), format("grease-source-tokens-%s", getpid()));
    mkdir(directory);
    scope (exit) rmdirRecurse(directory);
    auto sentinel = buildPath(directory, "unwanted");
    auto capture = format(`touch "%s"`, sentinel);
    auto command = format(`cmd (^[x], ^(echo ${x:-$(%s)})) >"%s"`, capture, sentinel);
    auto nested = tokens(command);
    assert(nested.count("Eof_RParen") == 2 && nested.indexOf("Left_CaretBracket") >= 0);
    assert(nested.indexOf("Left_CaretParen") >= 0 && nested.indexOf("Redir_Great") >= 0);
    assertThrown!ParseError(tokens(command ~ "\ncat <<E\n${x:-$(" ~ capture ~ ")}\nE\n"));
    assertThrown!ParseError(tokens("echo first\ncmd (^(echo bad)"));
    assert(!exists(sentinel));
}

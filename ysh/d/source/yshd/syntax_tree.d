module yshd.syntax_tree;

import std.string : indexOf, startsWith;
import yshd.braces : BraceWordPart;
import yshd.lexer : TokenKind;

package enum SyntaxNodeKind { leaf, record, array }

package struct SyntaxField {
    string name;
    SyntaxNode value;
}

/// Display nodes for the abbreviated ASDL view. The command and expression
/// parsers supply their structure without running an evaluator.
package final class SyntaxNode {
    SyntaxNodeKind kind;
    string label;
    string left = "(";
    string right = ")";
    SyntaxField[] fields;
    // The contents of a word and the token that anchors it are independent.
    SyntaxNode wordStart;
    // Match ASDL's repeated-object display where the parser shares a node.
    bool trackIdentity;

    static SyntaxNode leaf(string contents) {
        auto node = new SyntaxNode;
        node.kind = SyntaxNodeKind.leaf;
        node.label = contents;
        return node;
    }

    static SyntaxNode record(string label, SyntaxField[] fields) {
        auto node = new SyntaxNode;
        node.kind = SyntaxNodeKind.record;
        node.label = label;
        node.fields = fields;
        return node;
    }

    static SyntaxNode group(string label, SyntaxNode[] children) {
        SyntaxField[] fields;
        foreach (child; children) fields ~= SyntaxField(null, child);
        return record(label, fields);
    }

    static SyntaxNode array(SyntaxNode[] children) {
        auto node = group("", children);
        node.kind = SyntaxNodeKind.array;
        return node;
    }

    static SyntaxNode token(string id, string contents) {
        auto node = group("", [leaf(id), leaf(contents)]);
        node.left = "<";
        node.right = ">";
        return node;
    }
}

/// Return no node if any of this command's children lacks a translation.
package bool completeSyntax(SyntaxNode[] children) {
    foreach (child; children) if (child is null) return false;
    return true;
}

package SyntaxNode syntaxCommandList(SyntaxNode[] children) {
    if (!completeSyntax(children)) return null;
    return children.length == 1 ? children[0] :
        SyntaxNode.record("command.CommandList", [SyntaxField("children", SyntaxNode.array(children))]);
}

package SyntaxNode syntaxSentence(SyntaxNode child, string terminator, string spelling) {
    if (child is null) return null;
    return SyntaxNode.record("command.Sentence", [
        SyntaxField("child", child),
        SyntaxField("terminator", SyntaxNode.token(terminator, spelling)),
    ]);
}

package SyntaxNode syntaxOperators(string command, SyntaxNode[] children, SyntaxNode[] ops, SyntaxNode negated = null) {
    if (!completeSyntax(children)) return null;
    SyntaxField[] fields;
    if (negated !is null) fields ~= SyntaxField("negated", negated);
    fields ~= SyntaxField("children", SyntaxNode.array(children));
    fields ~= SyntaxField("ops", SyntaxNode.array(ops));
    return SyntaxNode.record(command, fields);
}

package SyntaxNode syntaxRedirectedCommand(SyntaxNode child, SyntaxNode[] redirects) {
    if (child is null || !completeSyntax(redirects)) return null;
    auto redirectField = SyntaxField("redirects", SyntaxNode.array(redirects));
    if (child.label == "command.Simple")
        return SyntaxNode.record(child.label, child.fields ~ redirectField);
    if (child.label != "C")
        return SyntaxNode.record("command.Redirect", [SyntaxField("child", child), redirectField]);

    SyntaxNode[] words;
    foreach (field; child.fields) words ~= field.value;
    auto simple = syntaxSimpleCommand(words, []);
    if (simple is null) return null;
    simple.fields ~= redirectField;
    return simple;
}

package SyntaxNode syntaxSimpleCommand(SyntaxNode[] words, SyntaxNode[] bindings) {
    auto blame = words[0].wordStart;
    if (blame is null) return null;
    return SyntaxNode.record("command.Simple", [
        SyntaxField("blame_tok", blame),
        SyntaxField("more_env", SyntaxNode.array(bindings)),
        SyntaxField("words", SyntaxNode.array(words)),
        SyntaxField("is_last_cmd", SyntaxNode.leaf("F")),
    ]);
}

package struct SyntaxShellBinding {
    SyntaxNode left;
    string name;
    SyntaxNode value;
}

package SyntaxNode syntaxBoundCommand(SyntaxNode[] words, SyntaxShellBinding[] bindings) {
    foreach (binding; bindings) if (binding.value is null) return null;
    SyntaxNode[] pairs;
    if (words.length) {
        foreach (binding; bindings) pairs ~= SyntaxNode.record("EnvPair", [
            SyntaxField("left", binding.left),
            SyntaxField("name", SyntaxNode.leaf(binding.name)),
            SyntaxField("val", binding.value),
        ]);
        return syntaxSimpleCommand(words, pairs);
    }
    foreach (binding; bindings) {
        binding.left.trackIdentity = true;
        auto lhs = SyntaxNode.record("sh_lhs.Name", [
            SyntaxField("left", binding.left),
            SyntaxField("name", SyntaxNode.leaf(binding.name)),
        ]);
        pairs ~= SyntaxNode.record("AssignPair", [
            SyntaxField("left", binding.left),
            SyntaxField("lhs", lhs),
            SyntaxField("op", SyntaxNode.leaf("assign_op.Equal")),
            SyntaxField("rhs", binding.value),
        ]);
    }
    return SyntaxNode.record("command.ShAssignment", [
        SyntaxField("left", bindings[0].left),
        SyntaxField("pairs", SyntaxNode.array(pairs)),
    ]);
}

private bool nameStart(char ch) {
    return ch == '_' || 'a' <= ch && ch <= 'z' || 'A' <= ch && ch <= 'Z';
}

private bool nameContinue(char ch) {
    return nameStart(ch) || '0' <= ch && ch <= '9';
}

private bool variableName(string name) {
    if (!name.length || !nameStart(name[0])) return false;
    foreach (ch; name[1 .. $]) if (!nameContinue(ch)) return false;
    return true;
}

/// Convert only simple substitutions whose entire spelling is retained.
private SyntaxNode simpleVariable(string source) {
    if (source.length < 2 || source[0] != '$') return null;
    auto name = source[1 .. $];
    if (variableName(name) || (name.length == 1 && '0' <= name[0] && name[0] <= '9'))
        return SyntaxNode.group("$", [SyntaxNode.leaf(name)]);
    if (name.length == 1) {
        string id;
        switch (name[0]) {
        case '@': id = "VSub_At"; break;
        case '*': id = "VSub_Star"; break;
        case '?': id = "VSub_QMark"; break;
        case '#': id = "VSub_Pound"; break;
        case '$': id = "VSub_Dollar"; break;
        case '!': id = "VSub_Bang"; break;
        case '-': id = "VSub_Hyphen"; break;
        default: return null;
        }
        return SyntaxNode.group("$", [SyntaxNode.leaf(id)]);
    }
    if (name[0] == '{' && name[$ - 1] == '}' && variableName(name[1 .. $ - 1]))
        return SyntaxNode.group("$" ~ "{", [SyntaxNode.leaf("VSub_Name"), SyntaxNode.leaf(name[1 .. $ - 1])]);
    return null;
}

private SyntaxNode escapedLiteral(string spelling, string token = "Lit_EscapedChar") {
    return SyntaxNode.record("word_part.EscapedLiteral", [
        SyntaxField("token", SyntaxNode.token(token, spelling)),
        SyntaxField("ch", SyntaxNode.leaf(spelling[1 .. $])),
    ]);
}

/// These spellings have dedicated tokens even inside argument words.
package string literalId(string spelling) {
    if (spelling.length <= 2) {
        bool decimal = spelling.length != 0;
        foreach (ch; spelling) decimal = decimal && '0' <= ch && ch <= '9';
        if (decimal) return "Lit_Number";
    }
    switch (spelling) {
    case "for": return "KW_For";
    case "while": return "KW_While";
    case "until": return "KW_Until";
    case "do": return "KW_Do";
    case "done": return "KW_Done";
    case "in": return "KW_In";
    case "case": return "KW_Case";
    case "esac": return "KW_Esac";
    case "if": return "KW_If";
    case "fi": return "KW_Fi";
    case "then": return "KW_Then";
    case "else": return "KW_Else";
    case "elif": return "KW_Elif";
    case "function": return "KW_Function";
    case "time": return "KW_Time";
    case "const": return "KW_Const";
    case "var": return "KW_Var";
    case "setvar": return "KW_SetVar";
    case "setglobal": return "KW_SetGlobal";
    case "call": return "KW_Call";
    case "proc": return "KW_Proc";
    case "typed": return "KW_Typed";
    case "func": return "KW_Func";
    case "¬": return "KW_Bang";
    case "break": return "ControlFlow_Break";
    case "continue": return "ControlFlow_Continue";
    case "return": return "ControlFlow_Return";
    case "exit": return "ControlFlow_Exit";
    case "...": return "Lit_TDot";
    default: return "Lit_Chars";
    }
}

private enum QuoteSyntax { doubleQuoted, hereDocument, strictHereDocument }
package alias CaptureSyntaxParser = SyntaxNode delegate(string, bool, out size_t);

/// Quoted literal tokens end at physical line boundaries. A substitution may
/// span several lines, and here-document quotes remain literal.
private bool syntaxQuotedParts(string source, ref SyntaxNode[] parts, QuoteSyntax mode,
        CaptureSyntaxParser capture) {
    const hereDocument = mode != QuoteSyntax.doubleQuoted;
    size_t start;
    size_t i;
    while (i < source.length) {
        auto ch = source[i];
        if (ch == '\n') {
            parts ~= SyntaxNode.token("Lit_Chars", source[start .. ++i]);
            start = i;
            continue;
        }
        if (ch != '$' && ch != '`' && ch != '\\' && !(hereDocument && ch == '"')) { ++i; continue; }
        if (start < i) parts ~= SyntaxNode.token("Lit_Chars", source[start .. i]);
        auto end = i + 1;
        SyntaxNode part;
        const suffix = source[i .. $];
        if (ch == '`' || suffix.startsWith("$(") || suffix.startsWith("$[")) {
            if (capture is null) return false;
            size_t consumed;
            part = capture(suffix, true, consumed);
            if (part is null) return false;
            end = i + consumed;
        } else if (ch == '"') {
            part = SyntaxNode.token("Right_DoubleQuote", source[i .. end]);
        } else if (end == source.length) {
            if (!hereDocument || (ch == '\\' && mode == QuoteSyntax.strictHereDocument)) return false;
            part = SyntaxNode.token(ch == '$' ? "Lit_Dollar" : "Lit_BadBackslash", source[i .. end]);
        } else if (ch == '\\') {
            auto next = source[end];
            if (next == '\n') {
                start = i = ++end;
                continue;
            }
            if (next == '"') {
                const spelling = source[i .. ++end];
                part = hereDocument ? SyntaxNode.token("Lit_BackslashDoubleQuote", spelling)
                    : escapedLiteral(spelling, "Lit_BackslashDoubleQuote");
            } else if ("$`\\".indexOf(next) >= 0) part = escapedLiteral(source[i .. ++end]);
            else if (mode == QuoteSyntax.hereDocument) part = SyntaxNode.token("Lit_BadBackslash", source[i .. end]);
            else return false;
        } else {
            auto next = source[end];
            if (next == '{') {
                auto close = source[end .. $].indexOf('}');
                if (close < 0) return false;
                end += close + 1;
            } else if (nameStart(next)) {
                do { ++end; } while (end < source.length && nameContinue(source[end]));
            } else if ("0123456789@*?#$!-".indexOf(next) >= 0) {
                ++end;
            }
            if (hereDocument && end == i + 1 && next != '(' && next != '[')
                part = SyntaxNode.token("Lit_Dollar", source[i .. end]);
            else part = simpleVariable(source[i .. end]);
            if (part is null) return false;
        }
        parts ~= part;
        start = i = end;
    }
    if (start < i) parts ~= SyntaxNode.token("Lit_Chars", source[start .. i]);
    return true;
}

private SyntaxNode syntaxDoubleQuoted(string source, CaptureSyntaxParser capture) {
    SyntaxNode[] parts;
    return syntaxQuotedParts(source, parts, QuoteSyntax.doubleQuoted, capture) ? SyntaxNode.group("DQ", parts) : null;
}

package SyntaxNode syntaxHereDocumentInput(string source, bool quoted, bool strictBackslash,
        CaptureSyntaxParser capture) {
    SyntaxNode[] parts;
    if (quoted) {
        while (source.length) {
            const newline = source.indexOf('\n');
            const end = newline < 0 ? source.length : newline + 1;
            parts ~= SyntaxNode.token("Lit_Chars", source[0 .. end]);
            source = source[end .. $];
        }
    } else {
        auto mode = strictBackslash ? QuoteSyntax.strictHereDocument : QuoteSyntax.hereDocument;
        if (!syntaxQuotedParts(source, parts, mode, capture)) return null;
    }
    return SyntaxNode.array(parts);
}

private SyntaxNode syntaxWordStart(BraceWordPart source, SyntaxNode part) {
    if (part.left == "<") return part;
    switch (part.label) {
    case "SQ": return SyntaxNode.token("Left_SingleQuote", "'");
    case "DQ": return SyntaxNode.token("Left_DoubleQuote", "\"");
    case "word_part.EscapedLiteral": return part.fields[0].value;
    case "word_part.Splice":
    case "word_part.ArithSub":
    case "word_part.TildeSub":
    case "CommandSub":
    case "ExprSub": return part.fields[0].value;
    case "${": return SyntaxNode.token("Left_DollarBrace", "${");
    case "$":
        string id = part.fields[0].value.label;
        if (nameStart(source.source[1])) id = "VSub_DollarName";
        else if ('0' <= source.source[1] && source.source[1] <= '9') id = "VSub_Number";
        return SyntaxNode.token(id, source.source);
    default:
        return null;
    }
}

package enum SyntaxTilde { leading, assignment, literal }

private bool hasTokenId(SyntaxNode part, string id) {
    return part.left == "<" && part.fields[0].value.label == id;
}

// A tilde prefix must contain only unquoted literal name characters.
private SyntaxNode[] syntaxTildes(SyntaxNode[] parts, SyntaxTilde mode) {
    if (mode == SyntaxTilde.literal) return parts;
    import std.algorithm.searching : any;
    if (!parts.any!(part => hasTokenId(part, "Lit_Tilde"))) return parts;
    const assignment = mode == SyntaxTilde.assignment;
    SyntaxNode[] expanded;
    bool allowTilde = true;
    for (size_t i; i < parts.length; ++i) {
        auto part = parts[i];
        if (allowTilde && hasTokenId(part, "Lit_Tilde")) {
            auto end = i + 1;
            bool hasUser = end < parts.length && hasTokenId(parts[end], "Lit_Chars");
            if (hasUser) ++end;
            if (end == parts.length || hasTokenId(parts[end], "Lit_Slash") ||
                    (assignment && hasTokenId(parts[end], "Lit_Colon"))) {
                auto fields = [SyntaxField("left", part)];
                if (hasUser) {
                    auto name = parts[i + 1];
                    fields ~= SyntaxField("name", name);
                    fields ~= SyntaxField("user_name", name.fields[1].value);
                }
                expanded ~= SyntaxNode.record("word_part.TildeSub", fields);
                i = end - 1;
                // TildeDetectAssign consumes a slash together with bare ~/.
                if (!hasUser && end < parts.length && hasTokenId(parts[end], "Lit_Slash")) {
                    expanded ~= parts[end];
                    i = end;
                    allowTilde = assignment;
                }
                continue;
            }
            // A failed assignment candidate retains the tilde, the optional
            // name, and the part that ruled it out before resuming the scan.
            if (assignment) {
                expanded ~= parts[i .. end + 1];
                i = end;
                continue;
            }
        }
        expanded ~= part;
        allowTilde = assignment && hasTokenId(part, "Lit_Colon");
    }
    return expanded;
}

/// Convert the actual parts returned by ProgramParser.readScalarWord.
package SyntaxNode syntaxWord(BraceWordPart[] parsed, CaptureSyntaxParser capture = null,
        SyntaxTilde tildeMode = SyntaxTilde.leading) {
    if (!parsed.length) return null;
    SyntaxNode[] parts;
    string literal;
    void endLiteral() {
        if (!literal.length) return;
        parts ~= SyntaxNode.token(literalId(literal), literal);
        literal = "";
    }
    size_t expectedOffset = parsed[0].token.offset;
    foreach (part; parsed) {
        const spelling = part.source;
        if (part.token.offset != expectedOffset) return null;
        expectedOffset += spelling.length;
        SyntaxNode node;
        switch (part.token.kind) {
        case TokenKind.stringValue:
            if (spelling.length < 2 || spelling[0] != '\'' || spelling.startsWith("'''")) return null;
            node = SyntaxNode.group("SQ", [SyntaxNode.leaf(part.token.text)]);
            break;
        case TokenKind.doubleQuoted:
            if (spelling.length < 2 || spelling.startsWith("\"\"\"")) return null;
            node = syntaxDoubleQuoted(part.token.text, capture);
            break;
        case TokenKind.dollar:
            node = simpleVariable(spelling);
            if (node !is null) break;
            goto case;
        case TokenKind.processSubIn:
        case TokenKind.processSubOut:
        case TokenKind.backtickSubstitution:
        case TokenKind.at:
            if (capture !is null) {
                size_t consumed;
                node = capture(spelling, false, consumed);
                if (consumed != spelling.length) return null;
            }
            break;
        case TokenKind.charValue:
            if (spelling.length != 2 || spelling[0] != '\\') return null;
            node = escapedLiteral(spelling);
            break;
        case TokenKind.tilde: node = SyntaxNode.token("Lit_Tilde", spelling); break;
        case TokenKind.colon: node = SyntaxNode.token("Lit_Colon", spelling); break;
        case TokenKind.plus:
        case TokenKind.percent:
            node = SyntaxNode.token("Lit_Other", spelling);
            break;
        case TokenKind.equal:
            if (variableName(literal)) {
                node = SyntaxNode.token("Lit_VarLike", literal ~ spelling);
                literal = "";
            } else node = SyntaxNode.token("Lit_Equals", spelling);
            break;
        case TokenKind.leftBracket:
        case TokenKind.rightBracket:
            if (parsed.length != 1) return null;
            const id = spelling == "[" ? "Lit_LBracket" : "Lit_RBracket";
            node = SyntaxNode.token(id, spelling);
            break;
        default:
            foreach (ch; spelling) {
                if (ch == '/') {
                    endLiteral();
                    parts ~= SyntaxNode.token("Lit_Slash", "/");
                } else if (nameContinue(ch) || ch == '-' || ch == '.' || cast(ubyte)ch >= 128) {
                    literal ~= ch;
                } else return null;
            }
            continue;
        }
        if (node is null) return null;
        endLiteral();
        parts ~= node;
    }
    endLiteral();
    parts = syntaxTildes(parts, tildeMode);
    auto word = SyntaxNode.group("w", parts);
    if (parts.length) word.wordStart = syntaxWordStart(parsed[0], parts[0]);
    return word;
}

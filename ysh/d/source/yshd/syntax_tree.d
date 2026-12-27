module yshd.syntax_tree;

import std.string : indexOf, startsWith;
import yshd.braces : BraceWordPart;
import yshd.lexer : TokenKind, TripleQuoteMargins;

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

package SyntaxNode syntaxSimpleCommand(SyntaxNode[] words, SyntaxNode[] bindings, SyntaxNode typed = null,
        SyntaxNode block = null) {
    auto blame = words[0].wordStart;
    if (blame is null) return null;
    auto fields = [
        SyntaxField("blame_tok", blame),
        SyntaxField("more_env", SyntaxNode.array(bindings)),
        SyntaxField("words", SyntaxNode.array(words)),
    ];
    if (typed !is null) fields ~= SyntaxField("typed_args", typed);
    if (block !is null) fields ~= SyntaxField("block", block);
    fields ~= SyntaxField("is_last_cmd", SyntaxNode.leaf("F"));
    return SyntaxNode.record("command.Simple", fields);
}

package struct SyntaxShellBinding {
    SyntaxNode left;
    string name;
    SyntaxNode value;
    SyntaxNode index;
    bool append;
}

package SyntaxNode syntaxBoundCommand(SyntaxNode[] words, SyntaxShellBinding[] bindings, SyntaxNode typed = null,
        SyntaxNode block = null) {
    foreach (binding; bindings) if (binding.value is null) return null;
    SyntaxNode[] pairs;
    if (words.length) {
        foreach (binding; bindings) pairs ~= SyntaxNode.record("EnvPair", [
            SyntaxField("left", binding.left),
            SyntaxField("name", SyntaxNode.leaf(binding.name)),
            SyntaxField("val", binding.value),
        ]);
        return syntaxSimpleCommand(words, pairs, typed, block);
    }
    if (typed !is null || block !is null) return null;
    foreach (binding; bindings) {
        binding.left.trackIdentity = true;
        auto fields = [
            SyntaxField("left", binding.left),
            SyntaxField("name", SyntaxNode.leaf(binding.name)),
        ];
        if (binding.index !is null) fields ~= SyntaxField("index", binding.index);
        auto lhs = SyntaxNode.record(binding.index is null ? "sh_lhs.Name" : "sh_lhs.IndexedName", fields);
        pairs ~= SyntaxNode.record("AssignPair", [
            SyntaxField("left", binding.left),
            SyntaxField("lhs", lhs),
            SyntaxField("op", SyntaxNode.leaf(binding.append ? "assign_op.PlusEqual" : "assign_op.Equal")),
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

package string parameterNameId(string name) {
    if (!name.length) return null;
    if (variableName(name)) return "VSub_Name";
    bool decimal = true;
    foreach (ch; name) decimal = decimal && '0' <= ch && ch <= '9';
    if (decimal) return "VSub_Number";
    if (name.length != 1) return null;
    switch (name[0]) {
    case '@': return "VSub_At";
    case '*': return "VSub_Star";
    case '?': return "VSub_QMark";
    case '#': return "VSub_Pound";
    case '$': return "VSub_Dollar";
    case '!': return "VSub_Bang";
    case '-': return "VSub_Hyphen";
    default: return null;
    }
}

package SyntaxNode syntaxBareParameter(string name) {
    auto id = parameterNameId(name);
    return id.length ? SyntaxNode.group("${", [SyntaxNode.leaf(id), SyntaxNode.leaf(name)]) : null;
}

/// Convert only simple substitutions whose entire spelling is retained.
private SyntaxNode simpleVariable(string source) {
    if (source.length < 2 || source[0] != '$') return null;
    auto name = source[1 .. $];
    if (name.length > 2 && name[0] == '{' && name[$ - 1] == '}')
        return syntaxBareParameter(name[1 .. $ - 1]);
    auto id = parameterNameId(name);
    if (!id.length || (id == "VSub_Number" && name.length != 1)) return null;
    return SyntaxNode.group("$", [SyntaxNode.leaf(
        id == "VSub_Name" || id == "VSub_Number" ? name : id)]);
}

private SyntaxNode escapedLiteral(string spelling, string token = "Lit_EscapedChar") {
    return SyntaxNode.record("word_part.EscapedLiteral", [
        SyntaxField("token", SyntaxNode.token(token, spelling)),
        SyntaxField("ch", SyntaxNode.leaf(spelling[1 .. $])),
    ]);
}

// The expression lexer consumes the entire opener. In a command the
// parser recognizes the third quote after reading an empty string.
package string singleQuoteId(char prefix, bool triple) {
    switch (prefix) {
    case 'u': return triple ? "Left_UTSingleQuote" : "Left_USingleQuote";
    case 'b': return triple ? "Left_BTSingleQuote" : "Left_BSingleQuote";
    case 'r': return triple ? "Left_RTSingleQuote" : "Left_RSingleQuote";
    case 0: return triple ? "Left_TSingleQuote" : "Left_SingleQuote";
    default: return null;
    }
}

package SyntaxNode syntaxPrefixedSingleQuote(BraceWordPart atom, bool expression) {
    auto raw = atom.source;
    if (raw.length < 3) return null;
    const prefixSize = raw[0] == '\'' ? 0 : 1;
    const triple = raw[prefixSize .. $].startsWith("'''");
    auto id = singleQuoteId(prefixSize ? raw[0] : '\0', triple);
    if (id is null || raw[prefixSize] != '\'') return null;
    auto left = SyntaxNode.token(id, expression ? raw[0 .. prefixSize + (triple ? 3 : 1)] : "'");
    return SyntaxNode.record("SingleQuoted", [
        SyntaxField("left", left),
        SyntaxField("sval", SyntaxNode.leaf(atom.token.text)),
        SyntaxField("right", SyntaxNode.token("Right_SingleQuote", "'")),
    ]);
}

package SyntaxNode syntaxAnsiQuoted(string value) {
    return SyntaxNode.record("SingleQuoted", [
        SyntaxField("left", SyntaxNode.token("Left_DollarSingleQuote", "$'")),
        SyntaxField("sval", SyntaxNode.leaf(value)),
        SyntaxField("right", SyntaxNode.token("Right_SingleQuote", "'")),
    ]);
}

package string extendedGlobId(char operation) {
    switch (operation) {
    case ',': return "ExtGlob_Comma";
    case '@': return "ExtGlob_At";
    case '*': return "ExtGlob_Star";
    case '+': return "ExtGlob_Plus";
    case '?': return "ExtGlob_QMark";
    case '!': return "ExtGlob_Bang";
    default: assert(0, "Unknown extended glob opener");
    }
}

package string parameterLiteralId(char ch, bool quoted) {
    switch (ch) {
    case '/': return "Lit_Slash";
    case '#': return "Lit_Pound";
    case '%': return "Lit_Percent";
    case '$': return "Lit_Dollar";
    case '~': return quoted ? null : "Lit_Tilde";
    default:
        return !quoted && "<>@!?+*".indexOf(ch) >= 0 ? "Lit_Other" : null;
    }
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

private enum QuoteSyntax { doubleQuoted, tripleDoubleQuoted, parameterWord, hereDocument, strictHereDocument }
package alias CaptureSyntaxParser = SyntaxNode delegate(string, bool, out size_t, TokenKind);

/// Quoted literal tokens end at physical line boundaries. A substitution may
/// span several lines, and here-document quotes remain literal.
private bool syntaxQuotedParts(string source, ref SyntaxNode[] parts, QuoteSyntax mode,
        CaptureSyntaxParser capture) {
    const hereDocument = mode == QuoteSyntax.hereDocument || mode == QuoteSyntax.strictHereDocument;
    const parameterWord = mode == QuoteSyntax.parameterWord;
    size_t start;
    size_t i;
    while (i < source.length) {
        auto ch = source[i];
        if (ch == '\n') {
            parts ~= SyntaxNode.token("Lit_Chars", source[start .. ++i]);
            start = i;
            continue;
        }
        const parameterToken = parameterWord && "/#%\"".indexOf(ch) >= 0;
        const literalQuote = ch == '"' && (hereDocument || mode == QuoteSyntax.tripleDoubleQuoted);
        if (ch != '$' && ch != '`' && ch != '\\' && !literalQuote && !parameterToken) {
            ++i;
            continue;
        }
        if (start < i) parts ~= SyntaxNode.token("Lit_Chars", source[start .. i]);
        auto end = i + 1;
        SyntaxNode part;
        const suffix = source[i .. $];
        if (ch == '`' || suffix.startsWith("$(") || suffix.startsWith("$[") ||
                (capture !is null && suffix.startsWith("${")) ||
                (parameterWord && (ch == '"' || suffix.startsWith("$'")))) {
            if (capture is null) return false;
            size_t consumed;
            // Nested substitutions in a quoted parameter word use the
            // unquoted sub-grammar. Quoted words have their own boundaries.
            const nestedUnquoted = parameterWord && (ch == '`' || suffix.startsWith("${"));
            part = capture(suffix, !nestedUnquoted, consumed, TokenKind.eof);
            if (part is null) return false;
            end = i + consumed;
        } else if (parameterToken) {
            part = SyntaxNode.token(parameterLiteralId(ch, true), source[i .. end]);
        } else if (ch == '"') {
            part = SyntaxNode.token("Right_DoubleQuote", source[i .. end]);
        } else if (end == source.length) {
            if ((!hereDocument && !parameterWord) ||
                    (ch == '\\' && mode == QuoteSyntax.strictHereDocument)) return false;
            part = SyntaxNode.token(ch == '$' ? "Lit_Dollar" : "Lit_BadBackslash", source[i .. end]);
        } else if (ch == '\\') {
            auto next = source[end];
            if (next == '\n') {
                start = i = ++end;
                continue;
            }
            if (parameterWord && (next == '"' || next == '}')) {
                part = escapedLiteral(source[i .. ++end]);
            } else if (next == '"') {
                const spelling = source[i .. ++end];
                part = hereDocument ? SyntaxNode.token("Lit_BackslashDoubleQuote", spelling)
                    : escapedLiteral(spelling, "Lit_BackslashDoubleQuote");
            } else if ("$`\\".indexOf(next) >= 0) part = escapedLiteral(source[i .. ++end]);
            else if (mode == QuoteSyntax.hereDocument || parameterWord)
                part = SyntaxNode.token("Lit_BadBackslash", source[i .. end]);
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
            if ((hereDocument || parameterWord) && end == i + 1 && next != '(' && next != '[')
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

package SyntaxNode syntaxDoubleQuoted(string source, CaptureSyntaxParser capture) {
    SyntaxNode[] parts;
    return syntaxQuotedParts(source, parts, QuoteSyntax.doubleQuoted, capture) ? SyntaxNode.group("DQ", parts) : null;
}

// Match word_compile.RemoveLeadingSpaceDQ on the original physical token
// spans. The evaluator's trimmed string has lost both the token identities
// and the empty literals immediately before a substitution.
private SyntaxNode[] trimQuotedSyntax(string body, SyntaxNode[] parts) {
    if (parts.length < 2) return parts;
    string literal(SyntaxNode part) {
        return hasTokenId(part, "Lit_Chars") ? part.fields[1].value.label : null;
    }
    auto margins = TripleQuoteMargins(literal(parts[0]), literal(parts[$ - 1]), true);
    if (margins.skipFirst) parts = parts[1 .. $];
    const indent = margins.indent;
    if (!indent.length) return parts;
    parts = parts[0 .. $ - 1];
    foreach (ref part; parts) {
        if (!hasTokenId(part, "Lit_Chars")) continue;
        auto bytes = part.fields[1].value.label;
        const start = bytes.ptr - body.ptr;
        if (start > 0 && body[start - 1] == '\n' && bytes.startsWith(indent))
            part = SyntaxNode.token("Lit_CharsWithoutPrefix", bytes[indent.length .. $]);
    }
    return parts;
}

package SyntaxNode syntaxFullDoubleQuote(string raw, CaptureSyntaxParser capture, bool expression) {
    const dollar = raw.startsWith(`$"`);
    const triple = raw[dollar ? 1 : 0 .. $].startsWith(`"""`);
    const delimiter = triple ? 3 : 1;
    const opening = (dollar ? 1 : 0) + delimiter;
    if (raw.length < opening + delimiter) return null;
    auto body = raw[opening .. $ - delimiter];
    SyntaxNode[] parts;
    auto mode = triple ? QuoteSyntax.tripleDoubleQuoted : QuoteSyntax.doubleQuoted;
    if (!syntaxQuotedParts(body, parts, mode, capture)) return null;
    if (triple) parts = trimQuotedSyntax(body, parts);
    auto id = triple ? (expression && dollar ? "Left_DollarTDoubleQuote" : "Left_TDoubleQuote")
        : "Left_DollarDoubleQuote";
    return SyntaxNode.record("DoubleQuoted", [
        SyntaxField("left", SyntaxNode.token(id, triple && !expression ? `"` : raw[0 .. opening])),
        SyntaxField("parts", SyntaxNode.array(parts)),
        SyntaxField("right", SyntaxNode.token("Right_DoubleQuote", `"`)),
    ]);
}

package SyntaxNode syntaxQuotedParameterWord(string source, CaptureSyntaxParser capture) {
    SyntaxNode[] parts;
    if (!syntaxQuotedParts(source, parts, QuoteSyntax.parameterWord, capture)) return null;
    return SyntaxNode.group(parts.length ? "w" : "rhs_word.Empty", parts);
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
    case "SingleQuoted":
    case "DoubleQuoted":
    case "word_part.EscapedLiteral": return part.fields[0].value;
    case "word_part.Splice":
    case "word_part.ArithSub":
    case "word_part.ExtGlob":
    case "word_part.TildeSub":
    case "BracedVarSub":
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
package enum SyntaxWordMode { command, literalBraces, parameterOperand, extendedGlob }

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

package string conditionalOperatorId(string spelling) {
    import std.algorithm.searching : canFind;
    import yshd.bracket : unaryTestOperators, fileBinaryOperators;
    switch (spelling) {
    case "=": return "BoolBinary_GlobEqual";
    case "==": return "BoolBinary_GlobDEqual";
    case "!=": return "BoolBinary_GlobNEqual";
    case "=~": return "BoolBinary_EqualTilde";
    case "<": return "Op_Less";
    case ">": return "Op_Great";
    case "¬": return "KW_Bang";
    case "]]": case "⟧": return "Lit_DRightBracket";
    case "-eq": case "-ne": case "-lt": case "-le": case "-gt": case "-ge":
        return "BoolBinary_" ~ spelling[1 .. $];
    default:
        if (unaryTestOperators.canFind(spelling)) return "BoolUnary_" ~ spelling[1 .. $];
        if (fileBinaryOperators.canFind(spelling)) return "BoolBinary_" ~ spelling[1 .. $];
        return null;
    }
}

// DBracket and BashRegex share the same boundaries for both the abbreviated
// tree and the lossless token report. The tree additionally groups parens.
package string conditionalLiteralId(string literal, bool regex, out size_t size) {
    char ch = literal[0];
    size = 1;
    if (nameContinue(ch) || ch == '-' || ch == '.' || cast(ubyte)ch >= 128) {
        while (size < literal.length) {
            ch = literal[size];
            if (!(nameContinue(ch) || ch == '-' || ch == '.' || cast(ubyte)ch >= 128)) break;
            ++size;
        }
        if (!regex) {
            auto id = conditionalOperatorId(literal[0 .. size]);
            if (id !is null) return id;
        }
        return "Lit_Chars";
    }
    if (regex) {
        if (ch == '(') return "BashRegex_LParen";
        if (ch == ')') return "Right_BashRegexGroup";
        if (" \t\r".indexOf(ch) >= 0) {
            while (size < literal.length && " \t\r".indexOf(literal[size]) >= 0) ++size;
            return "Lit_Chars";
        }
    } else {
        if (literal.length > 1 && conditionalOperatorId(literal[0 .. 2]) !is null) ++size;
        auto id = conditionalOperatorId(literal[0 .. size]);
        if (id !is null) return id;
    }
    switch (ch) {
    case '~': return "Lit_Tilde";
    case '/': return "Lit_Slash";
    case ':': return regex ? "Lit_Other" : "Lit_Colon";
    case '#': return regex ? "Lit_Other" : "Lit_Pound";
    case '$': return regex ? "Lit_Other" : "Lit_Dollar";
    case '!': return regex ? "Lit_Other" : "KW_Bang";
    case '\n': case '&': case ';': case '<': case '>': return "Lit_Chars";
    default: return "Lit_Other";
    }
}

// DBracket and BashRegex use different literal token IDs from command words.
// Quotes and substitutions still share the ordinary word tree renderer.
package SyntaxNode syntaxConditionalWord(BraceWordPart[] parsed, CaptureSyntaxParser capture, bool regex) {
    if (!parsed.length) return null;
    if (regex && parsed.length == 1 && parsed[0].token.kind == TokenKind.rightParen)
        return SyntaxNode.token("Op_RParen", parsed[0].source);
    SyntaxNode[][] groups = [[]];
    string literal;
    bool valid = true;

    void flushLiterals() {
        for (size_t start; valid && start < literal.length;) {
            size_t size;
            auto id = conditionalLiteralId(literal[start .. $], regex, size);
            const end = start + size;
            if (id == "BashRegex_LParen") {
                groups ~= cast(SyntaxNode[])null;
                start = end;
                continue;
            } else if (id == "Right_BashRegexGroup") {
                if (groups.length == 1) { valid = false; break; }
                auto child = groups[$ - 1];
                groups.length--;
                auto fields = [SyntaxField("left", SyntaxNode.token("BashRegex_LParen", "("))];
                if (child.length) fields ~= SyntaxField("child", SyntaxNode.group("w", child));
                fields ~= SyntaxField("right", SyntaxNode.token("Right_BashRegexGroup", ")"));
                groups[$ - 1] ~= SyntaxNode.record("word_part.BashRegexGroup", fields);
                start = end;
                continue;
            } else if (regex && groups.length == 1 && "\n&;<>".indexOf(literal[start]) >= 0)
                valid = false;
            if (valid) groups[$ - 1] ~= SyntaxNode.token(id, literal[start .. end]);
            start = end;
        }
        literal = "";
    }

    size_t expected = parsed[0].token.offset;
    foreach (part; parsed) {
        auto spelling = part.source;
        if (part.token.offset != expected) flushLiterals();
        expected = part.token.offset + spelling.length;
        switch (part.token.kind) {
        case TokenKind.dollar:
            if (spelling == "$") { literal ~= spelling; continue; }
            goto case;
        case TokenKind.stringValue:
        case TokenKind.doubleQuoted:
        case TokenKind.charValue:
        case TokenKind.processSubIn:
        case TokenKind.processSubOut:
        case TokenKind.backtickSubstitution:
        case TokenKind.extendedGlobOpen:
            flushLiterals();
            if (!valid) return null;
            auto word = syntaxWord([part], capture, SyntaxTilde.literal);
            if (word is null || word.fields.length != 1) return null;
            groups[$ - 1] ~= word.fields[0].value;
            break;
        default:
            literal ~= spelling;
            break;
        }
    }
    flushLiterals();
    if (!valid || groups.length != 1) return null;
    return SyntaxNode.group("w", syntaxTildes(groups[0], SyntaxTilde.leading));
}

/// Convert the actual parts returned by ProgramParser.readScalarWord.
package SyntaxNode syntaxWord(BraceWordPart[] parsed, CaptureSyntaxParser capture = null,
        SyntaxTilde tildeMode = SyntaxTilde.leading, SyntaxWordMode mode = SyntaxWordMode.command) {
    if (!parsed.length) return null;
    const parameterOperand = mode == SyntaxWordMode.parameterOperand;
    const extendedGlob = mode == SyntaxWordMode.extendedGlob;
    SyntaxNode[] parts;
    string literal;
    void endLiteral() {
        if (!literal.length) return;
        parts ~= SyntaxNode.token(parameterOperand ? "Lit_Chars" : literalId(literal), literal);
        literal = "";
    }
    size_t expectedOffset = parsed[0].token.offset;
    for (size_t index; index < parsed.length; ++index) {
        auto part = parsed[index];
        const spelling = part.source;
        // These lexer modes retain all text except line continuations.
        if (part.token.offset != expectedOffset) {
            if (!parameterOperand && !extendedGlob) return null;
            endLiteral();
        }
        expectedOffset = part.token.offset + spelling.length;
        SyntaxNode node;
        switch (part.token.kind) {
        case TokenKind.stringValue:
            if ((parameterOperand || extendedGlob) && spelling.startsWith("$'")) {
                node = syntaxAnsiQuoted(part.token.text);
                break;
            }
            if (parsed.length == 1 && spelling.length &&
                    ("rub".indexOf(spelling[0]) >= 0 || spelling.startsWith("'''"))) {
                node = syntaxPrefixedSingleQuote(part, false);
                break;
            }
            if (spelling.length < 2 || spelling[0] != '\'' || spelling.startsWith("'''")) return null;
            node = SyntaxNode.group("SQ", [SyntaxNode.leaf(part.token.text)]);
            break;
        case TokenKind.doubleQuoted:
            if (spelling.length < 2) return null;
            node = spelling.startsWith(`"""`) ? syntaxFullDoubleQuote(spelling, capture, false)
                : syntaxDoubleQuoted(part.token.text, capture);
            break;
        case TokenKind.dollar:
            if (spelling.startsWith(`$"`)) {
                node = syntaxFullDoubleQuote(spelling, capture, false);
                break;
            }
            node = simpleVariable(spelling);
            if (node !is null) break;
            goto case;
        case TokenKind.processSubIn:
        case TokenKind.processSubOut:
        case TokenKind.backtickSubstitution:
        case TokenKind.extendedGlobOpen:
        case TokenKind.at:
            if (capture !is null) {
                size_t consumed;
                node = capture(spelling, false, consumed, part.token.kind);
                if (consumed != spelling.length) return null;
            }
            break;
        case TokenKind.charValue:
            if ((spelling.length != 2 && spelling != "\\✱") || spelling[0] != '\\') return null;
            node = escapedLiteral(spelling);
            break;
        case TokenKind.tilde: node = SyntaxNode.token("Lit_Tilde", spelling); break;
        case TokenKind.colon: node = SyntaxNode.token("Lit_Colon", spelling); break;
        case TokenKind.star:
        case TokenKind.starStar:
            endLiteral();
            foreach (_; spelling) parts ~= SyntaxNode.token("Lit_Star", "*");
            continue;
        case TokenKind.question: node = SyntaxNode.token("Lit_QMark", spelling); break;
        case TokenKind.comma: node = SyntaxNode.token("Lit_Comma", spelling); break;
        case TokenKind.bang: node = SyntaxNode.token("KW_Bang", spelling); break;
        case TokenKind.caret:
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
            if (variableName(literal)) {
                node = SyntaxNode.token("Lit_ArrayLhsOpen", literal ~ spelling);
                literal = "";
            } else if (index + 1 < parsed.length && parsed[index + 1].token.offset == expectedOffset &&
                    parsed[index + 1].token.kind == TokenKind.leftBracket) {
                node = SyntaxNode.token("KW_DLeftBracket", "[[");
                ++index;
                ++expectedOffset;
            } else node = SyntaxNode.token("Lit_LBracket", spelling);
            break;
        case TokenKind.rightBracket:
            // The two/three byte array assignment suffix is not a glob token.
            if (index + 1 < parsed.length && parsed[index + 1].token.offset == expectedOffset &&
                    (parsed[index + 1].token.kind == TokenKind.equal ||
                     (parsed[index + 1].token.kind == TokenKind.plus && index + 2 < parsed.length &&
                      parsed[index + 2].token.offset == expectedOffset + 1 &&
                      parsed[index + 2].token.kind == TokenKind.equal))) return null;
            node = SyntaxNode.token("Lit_RBracket", spelling);
            break;
        default:
            if (!extendedGlob && !parameterOperand && spelling == "✱") {
                node = SyntaxNode.token("Lit_PathStar", spelling);
                break;
            }
            if (extendedGlob && part.token.kind == TokenKind.name) {
                const id = spelling.length == 1 && "@*+!?$".indexOf(spelling[0]) >= 0
                    ? "Lit_Other" : "Lit_Chars";
                parts ~= SyntaxNode.token(id, spelling);
                continue;
            }
            if (parameterOperand && part.token.kind == TokenKind.name) {
                foreach (i, ch; spelling) {
                    if (auto id = parameterLiteralId(ch, false)) {
                        endLiteral();
                        parts ~= SyntaxNode.token(id, spelling[i .. i + 1]);
                    } else {
                        literal ~= ch;
                        if (ch == '\n') endLiteral();
                    }
                }
                continue;
            }
            foreach (ch; spelling) {
                if (ch == '/') {
                    endLiteral();
                    parts ~= SyntaxNode.token("Lit_Slash", "/");
                } else if (mode == SyntaxWordMode.literalBraces && (ch == '{' || ch == '}')) {
                    endLiteral();
                    parts ~= SyntaxNode.token(ch == '{' ? "Lit_LBrace" : "Lit_RBrace", ch == '{' ? "{" : "}");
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

unittest {
    import std.algorithm.searching : count;
    import yshd.program : syntaxTreeText;
    import yshd.options : ShellOptions;
    auto options = new ShellOptions(true);
    const multiline = `"""
  $name
  inside "quotes"
  $(touch unwanted)
  """`;
    auto argument = syntaxTreeText("cat <<< " ~ multiline, options);
    assert(argument.indexOf("is_multiline:T") >= 0 && argument.indexOf(`left:<Left_TDoubleQuote "\"">`) >= 0);
    assert(argument.count(`<Lit_CharsWithoutPrefix "">`) == 2, argument);
    assert(argument.count("Right_DoubleQuote") == 3 && argument.indexOf("CommandSub") >= 0);
    auto declaration = syntaxTreeText("var x = $" ~ multiline, options);
    assert(declaration.indexOf(`left:<Left_DollarTDoubleQuote "$\"\"\"">`) >= 0);
    auto tuple = syntaxTreeText("var x = r'''raw''', u'''\\u{3bc}''', b'''\\y61'''", options);
    assert(tuple.indexOf("Left_RTSingleQuote") >= 0 && tuple.indexOf("left:...0x") >= 0);
    assert(tuple.indexOf("Left_UTSingleQuote") >= 0 && tuple.indexOf("Left_BTSingleQuote") >= 0);
}

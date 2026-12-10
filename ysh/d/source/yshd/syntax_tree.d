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

private SyntaxNode escapedLiteral(string spelling) {
    return SyntaxNode.record("word_part.EscapedLiteral", [
        SyntaxField("token", SyntaxNode.token("Lit_EscapedChar", spelling)),
        SyntaxField("ch", SyntaxNode.leaf(spelling[1 .. $])),
    ]);
}

/// These spellings have dedicated tokens even inside argument words.
private string literalId(string spelling) {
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

/// The shell lexer validates the whole quoted token and preserves its spelling.
/// In this view, only literal runs and simple variable parts have a translation.
package SyntaxNode syntaxDoubleQuoted(string source) {
    SyntaxNode[] parts;
    size_t start;
    size_t i;
    while (i < source.length) {
        auto ch = source[i];
        if (ch == '`' || ch == '\n') return null;
        if (ch != '$' && ch != '\\') { ++i; continue; }
        if (start < i) parts ~= SyntaxNode.token("Lit_Chars", source[start .. i]);
        auto end = i + 1;
        if (end == source.length) return null;
        auto next = source[end];
        SyntaxNode part;
        if (ch == '\\') {
            if ("$`\\\"".indexOf(next) < 0) return null;
            part = escapedLiteral(source[i .. ++end]);
        } else {
            if (next == '{') {
                auto close = source[end .. $].indexOf('}');
                if (close < 0) return null;
                end += close + 1;
            } else if (nameStart(next)) {
                do { ++end; } while (end < source.length && nameContinue(source[end]));
            } else {
                ++end;
            }
            part = simpleVariable(source[i .. end]);
            if (part is null) return null;
        }
        parts ~= part;
        start = i = end;
    }
    if (start < i) parts ~= SyntaxNode.token("Lit_Chars", source[start .. i]);
    return SyntaxNode.group("DQ", parts);
}

/// Convert the actual parts returned by ProgramParser.readScalarWord.
package SyntaxNode syntaxWord(BraceWordPart[] parsed) {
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
            node = syntaxDoubleQuoted(part.token.text);
            break;
        case TokenKind.dollar:
            node = simpleVariable(spelling);
            break;
        case TokenKind.charValue:
            if (spelling.length != 2 || spelling[0] != '\\') return null;
            node = escapedLiteral(spelling);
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
    return SyntaxNode.group("w", parts);
}

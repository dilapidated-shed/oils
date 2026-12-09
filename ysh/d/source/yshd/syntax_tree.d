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
        parts ~= SyntaxNode.token("Lit_Chars", literal);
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
                } else if (nameContinue(ch) || ch == '-' || ch == '.') {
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

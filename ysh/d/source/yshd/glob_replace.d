module yshd.glob_replace;

import std.string : indexOf;
import yshd.eggex : EreError, searchEre;
import yshd.value : FatalRuntimeError;

enum GlobReplaceMode { first, all, prefix, suffix }

/// Ordinary glob substitution uses POSIX leftmost-longest matches. Pattern
/// and replacement have already passed through shell word evaluation.
final class GlobReplacer {
    private string expression;
    private string replacement;
    private GlobReplaceMode mode;

    this(string pattern, string replacement, GlobReplaceMode mode) {
        auto nul = pattern.indexOf('\0');
        if (nul >= 0) pattern = pattern[0 .. nul];
        expression = globToEre(pattern);
        if (mode == GlobReplaceMode.prefix) expression = "^" ~ expression;
        if (mode == GlobReplaceMode.suffix) expression ~= "$";
        this.replacement = replacement;
        this.mode = mode;
    }

    string replace(string subject) const {
        if (mode == GlobReplaceMode.all && !expression.length) return subject;
        string result;
        size_t searchFrom, copiedThrough;
        while (mode != GlobReplaceMode.all || searchFrom < subject.length) {
            try {
                auto match = searchEre(expression, 0, subject, searchFrom);
                if (match is null) break;
                auto start = cast(size_t)match.starts[0];
                auto end = cast(size_t)match.ends[0];
                result ~= subject[copiedThrough .. start];
                result ~= replacement;
                copiedThrough = end;
                if (mode != GlobReplaceMode.all || end == subject.length) break;
                // A nonempty glob can still match empty input at an invalid
                // multibyte sequence. Keep that byte and advance the search.
                searchFrom = end == start ? end + 1 : end;
            } catch (EreError error) {
                throw new FatalRuntimeError(error.msg);
            }
        }
        return result ~ subject[copiedThrough .. $];
    }
}

private void appendLiteral(ref string expression, char ch) {
    if (".|^$()+*?[]{}\\".indexOf(ch) >= 0) expression ~= '\\';
    expression ~= ch;
}

private size_t classEnd(string pattern, size_t start) {
    size_t depth = 1;
    for (size_t index = start + 1; index < pattern.length; ++index) {
        if (pattern[index] == '\\' && index + 1 < pattern.length) ++index;
        else if (pattern[index] == '[') ++depth;
        else if (pattern[index] == ']' && --depth == 0) return index;
    }
    return pattern.length;
}

private void appendBracketExpression(ref string expression, string contents) {
    expression ~= '[';
    if (contents.length && "!^".indexOf(contents[0]) >= 0) {
        expression ~= '^';
        contents = contents[1 .. $];
    }
    bool literalHyphen, literalRightBracket;
    string ordinary;
    for (size_t index = 0; index < contents.length; ++index) {
        auto ch = contents[index];
        if (ch != '\\' || index + 1 == contents.length) {
            ordinary ~= ch;
            continue;
        }
        switch (contents[++index]) {
        case '-': literalHyphen = true; break;
        case ']': literalRightBracket = true; break;
        default:
            ordinary ~= '\\';
            ordinary ~= contents[index];
            break;
        }
    }
    // POSIX gives these literals their intended meaning at the bracket
    // boundaries. libc does not consistently treat backslash as protection.
    if (literalRightBracket) expression ~= ']';
    expression ~= ordinary;
    if (literalHyphen) expression ~= '-';
    expression ~= ']';
}

/// Translate the GlobToERE subset used by Oils' pattern substitution.
private string globToEre(string pattern) {
    string expression;
    for (size_t index = 0; index < pattern.length; ++index) {
        auto ch = pattern[index];
        switch (ch) {
        case '*': expression ~= ".*"; break;
        case '?': expression ~= '.'; break;
        case '\\':
            appendLiteral(expression, index + 1 < pattern.length ? pattern[++index] : ch);
            break;
        case '[':
            auto end = classEnd(pattern, index);
            if (end == pattern.length) {
                for (; index < end; ++index) {
                    char literal = pattern[index];
                    if (literal == '\\' && index + 1 < end) literal = pattern[++index];
                    appendLiteral(expression, literal);
                }
                return expression;
            }
            appendBracketExpression(expression, pattern[index + 1 .. end]);
            index = end;
            break;
        default: appendLiteral(expression, ch); break;
        }
    }
    return expression;
}

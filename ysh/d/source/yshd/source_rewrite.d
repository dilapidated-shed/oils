module yshd.source_rewrite;

import std.algorithm.sorting : sort;
import std.array : appender;
import std.string : indexOf, stripLeft;

import yshd.braces : BraceWordPart, detectBraceWord;
import yshd.expr : ParseError;
import yshd.lexer : TokenKind;

package struct RewriteWord {
    string spelling;
    BraceWordPart[] parts;
}

package enum QuotedRewriteKind { simple, braced, command, backtick, expression }

package struct QuotedRewritePart {
    QuotedRewriteKind kind;
    size_t start, end;
}

/// The parser observes only the command nodes visited by tools/ysh_ify.py.
/// Collect original byte ranges before writing anything, so a missing rewrite
/// cannot produce an apparently successful, partially translated script.
package final class SourceRewrite {
    private struct Edit {
        size_t start, end;
        string text;
    }

    private string original;
    private Edit[] edits;
    private bool clipToCursor;
    private size_t cursor;

    this(string original, bool clipToCursor = false) {
        this.original = original;
        this.clipToCursor = clipToCursor;
    }

    bool isOriginal(string source) const {
        return source.ptr == original.ptr && source.length == original.length;
    }

    void reach(string source, size_t end) {
        if (!clipToCursor) return;
        auto position = originalOffset(source, end);
        if (position > cursor) cursor = position;
    }

    private size_t originalOffset(string source, size_t index) {
        if (index > source.length || source.ptr < original.ptr ||
                source.ptr + source.length > original.ptr + original.length)
            throw new ParseError("Source rewrite lost the original byte range");
        return cast(size_t)(source.ptr - original.ptr) + index;
    }

    void replace(string source, size_t start, size_t end, string text, bool observeEnd = true) {
        if (start > end) throw new ParseError("Source rewrite lost the original byte range");
        auto position = originalOffset(source, end);
        if (observeEnd && clipToCursor && position > cursor) cursor = position;
        if (source[start .. end] == text) return;
        edits ~= Edit(position - (end - start), position, text);
    }

    void unsupported(string source, size_t offset, string form) {
        auto error = new ParseError("ysh-ify rewrite is not yet translated for " ~ form);
        if (source.ptr >= original.ptr && source.ptr + source.length <= original.ptr + original.length)
            error.locate(original, cast(size_t)(source.ptr - original.ptr) + offset);
        throw error;
    }

    string finish() {
        sort!((a, b) => a.start < b.start || (a.start == b.start && a.end < b.end))(edits);
        auto output = appender!string;
        auto end = clipToCursor ? cursor : original.length;
        if (clipToCursor) {
            auto tail = original[end .. $].stripLeft;
            if (tail.length && tail[0] == '#' && tail.indexOf('\n') < 0)
                unsupported(tail, 0, "a backtick capture with a final comment and no newline");
        }
        size_t start;
        foreach (edit; edits) {
            if (edit.start < start) throw new ParseError("Overlapping byte ranges in source rewrite");
            if (edit.start > end) break;
            output.put(original[start .. edit.start]);
            auto replacement = edit.text;
            if (edit.end > end) {
                // A rewrite of a whole word can include identical suffix bytes
                // that the reference cursor does not print inside backticks.
                auto suffix = original[end .. edit.end];
                if (suffix.length > replacement.length || replacement[$ - suffix.length .. $] != suffix)
                    unsupported(original, end, "a clipped backtick word replacement");
                replacement = replacement[0 .. $ - suffix.length];
            }
            output.put(replacement);
            start = edit.end < end ? edit.end : end;
        }
        output.put(original[start .. end]);
        return output.data;
    }

    void command(RewriteWord[] words, QuotedRewritePart[] delegate(string) inspectQuote,
            string delegate(string) rewriteBacktick) {
        if (!words.length) return;
        auto first = words[0].spelling;
        // The reference's dot rewrite returns immediately, before visiting
        // any arguments to the builtin.
        if (first == ".") {
            replace(first, 0, first.length, "source");
            return;
        }

        size_t assignments;
        while (assignments < words.length && assignmentNameEnd(words[assignments].spelling))
            ++assignments;
        if (assignments) {
            if (assignments != words.length) unsupported(first, 0, "environment prefix assignments");
            foreach (index, ref word; words) {
                const equal = assignmentNameEnd(word.spelling);
                reach(word.spelling, equal + 1);
                auto rhs = assignmentValue(word, equal + 1, inspectQuote, rewriteBacktick);
                auto prefix = index == 0 ? "setvar " : "";
                auto comma = index + 1 < words.length ? "," : "";
                replace(word.spelling, 0, word.spelling.length,
                    prefix ~ word.spelling[0 .. equal] ~ " = " ~ rhs ~ comma, false);
            }
            return;
        }

        size_t begin, end = words.length;
        if (first == "[" && words.length >= 3) {
            auto closing = words[$ - 1].spelling;
            if (closing != "]") unsupported(first, 0, "a bracket command without its closing argument");
            replace(first, 0, first.length, "test");
            auto prior = words[$ - 2].spelling;
            auto tail = cast(size_t)(closing.ptr - prior.ptr) + closing.length;
            replace(prior.ptr[0 .. tail], prior.length, tail, "");
            begin = 1;
            --end;
        }
        foreach (word; words[begin .. end])
            replace(word.spelling, 0, word.spelling.length, rewriteWord(word, inspectQuote, rewriteBacktick), false);
    }

    private string assignmentValue(RewriteWord word, size_t rhsStart,
            QuotedRewritePart[] delegate(string) inspectQuote, string delegate(string) rewriteBacktick) {
        auto rhs = word.spelling[rhsStart .. $];
        if (!rhs.length) return "''";
        BraceWordPart[] parts;
        foreach (part; word.parts) {
            auto end = part.source.ptr + part.source.length;
            if (end <= rhs.ptr) continue;
            if (part.source.ptr < rhs.ptr)
                unsupported(rhs, 0, "an unrecognized shell assignment word");
            parts ~= part;
        }
        if (!parts.length) unsupported(rhs, 0, "a shell assignment word without source parts");
        auto output = rewriteWord(RewriteWord(rhs, parts), inspectQuote, rewriteBacktick);
        auto first = parts[0];
        if (parts.length == 1) {
            if (first.token.kind == TokenKind.backtickSubstitution ||
                    first.token.kind == TokenKind.dollar && rhs.length > 1 && "{([".indexOf(rhs[1]) >= 0 ||
                    first.token.kind == TokenKind.tilde) return output;
            if (first.token.kind == TokenKind.dollar || first.token.kind == TokenKind.doubleQuoted)
                return "\"" ~ output ~ "\"";
            return "'" ~ output ~ "'";
        }
        // Adjacent D punctuation tokens frequently form one OSH literal
        // token, for example the dash in a file name.
        foreach (part; parts) {
            if (part.token.kind == TokenKind.tilde || part.token.kind == TokenKind.extendedGlobOpen)
                unsupported(rhs, 0, "a compound shell assignment with tilde or extended glob");
            if (part.token.kind == TokenKind.dollar || part.token.kind == TokenKind.charValue ||
                    part.token.kind == TokenKind.doubleQuoted || part.token.kind == TokenKind.stringValue ||
                    part.token.kind == TokenKind.backtickSubstitution)
                return "\"" ~ output ~ "\"";
        }
        return "'" ~ output ~ "'";
    }

    private static size_t assignmentNameEnd(string spelling) {
        auto equal = spelling.indexOf('=');
        if (equal <= 0) return 0;
        foreach (index, byte_; spelling[0 .. equal]) {
            if (!(byte_ >= 'a' && byte_ <= 'z' || byte_ >= 'A' && byte_ <= 'Z' || byte_ == '_' ||
                    index && byte_ >= '0' && byte_ <= '9')) return 0;
        }
        return cast(size_t)equal;
    }

    private string rewriteWord(RewriteWord word, QuotedRewritePart[] delegate(string) inspectQuote,
            string delegate(string) rewriteBacktick) {
        if (!word.parts.length || detectBraceWord(word.parts).present) return word.spelling;
        if (clipToCursor && word.parts[0].token.kind == TokenKind.tilde && terminalTilde(word.spelling)) {
            reach(word.spelling, 0);
            return word.spelling;
        }
        auto output = appender!string;
        size_t start;
        foreach (part; word.parts) {
            auto offset = cast(size_t)(part.source.ptr - word.spelling.ptr);
            output.put(word.spelling[start .. offset]);
            auto spelling = part.source;
            switch (part.token.kind) {
            case TokenKind.charValue:
                if (spelling.length != 2 || spelling[0] != '\\')
                    unsupported(spelling, 0, "a multi-byte shell escape");
                output.put("'" ~ spelling[1 .. $] ~ "'");
                reach(spelling, spelling.length);
                break;
            case TokenKind.dollar:
                output.put(specialParameter(spelling));
                reach(spelling, skippedDollarPart(spelling) ? 0 : spelling.length);
                break;
            case TokenKind.doubleQuoted:
                output.put(rewriteDoubleQuote(part, word.spelling == spelling, inspectQuote, rewriteBacktick));
                break;
            case TokenKind.backtickSubstitution:
                output.put(backtick(spelling, rewriteBacktick));
                reach(spelling, spelling.length);
                break;
            case TokenKind.extendedGlobOpen:
                output.put(spelling);
                reach(spelling, 0);
                break;
            case TokenKind.stringValue:
                output.put(spelling);
                reach(spelling, spelling.length - 1);
                break;
            default:
                output.put(spelling);
                reach(spelling, spelling.length);
                break;
            }
            start = offset + spelling.length;
        }
        output.put(word.spelling[start .. $]);
        return output.data;
    }

    private static string specialParameter(string spelling) {
        if (spelling == "$@" || spelling == "$*") return "$[join(ARGV)]";
        if (spelling == "$#") return "$Argc";
        return spelling;
    }

    private static bool skippedDollarPart(string spelling) {
        return spelling.length >= 2 && ("?$!-[".indexOf(spelling[1]) >= 0 ||
            spelling.length >= 3 && spelling[1 .. 3] == "((");
    }

    private static bool terminalTilde(string spelling) {
        // OSH combines a leading tilde and a terminal Lit_Chars username.
        foreach (byte_; spelling[1 .. $]) {
            if (!(byte_ >= 0x80 || byte_ >= 'a' && byte_ <= 'z' || byte_ >= 'A' && byte_ <= 'Z' ||
                    byte_ >= '0' && byte_ <= '9' || "_.-".indexOf(byte_) >= 0)) return false;
        }
        return true;
    }

    private string backtick(string spelling, string delegate(string) rewriteBacktick) {
        auto body = spelling[1 .. $ - 1];
        if (body.indexOf('\\') >= 0) unsupported(spelling, 0, "a backtick capture with escapes");
        return "$(" ~ rewriteBacktick(body) ~ ")";
    }

    private string rewriteDoubleQuote(BraceWordPart part, bool wholeWord,
            QuotedRewritePart[] delegate(string) inspectQuote, string delegate(string) rewriteBacktick) {
        auto quoted = part.token.text;
        auto spelling = part.source;
        if (spelling.length != quoted.length + 2 || quoted.ptr != spelling.ptr + 1) {
            unsupported(spelling, 0, "a prefixed or triple double-quoted word");
        }
        auto expansions = inspectQuote(quoted);
        if (wholeWord && expansions.length == 1 && expansions[0].start == 0 && expansions[0].end == quoted.length) {
            final switch (expansions[0].kind) {
            case QuotedRewriteKind.simple:
                auto name = quoted[1];
                if (quoted == "$@" || name >= 'a' && name <= 'z' || name >= 'A' && name <= 'Z' || name == '_' ||
                        name >= '0' && name <= '9') {
                    reach(spelling, spelling.length);
                    return quoted == "$@" ? "@ARGV" : quoted;
                }
                break;
            case QuotedRewriteKind.braced:
            case QuotedRewriteKind.command:
                reach(spelling, spelling.length);
                return quoted;
            case QuotedRewriteKind.backtick:
                reach(spelling, spelling.length);
                return backtick(quoted, rewriteBacktick);
            case QuotedRewriteKind.expression:
                break;
            }
        }
        auto end = quoted.length ? spelling.length - 1 : 0;
        if (expansions.length && expansions[$ - 1].end == quoted.length) {
            auto last = expansions[$ - 1];
            if (last.kind == QuotedRewriteKind.expression ||
                    last.kind == QuotedRewriteKind.simple && skippedDollarPart(quoted[last.start .. last.end]))
                end = last.start + 1;
        }
        reach(spelling, end);
        return "\"" ~ rewriteInterior(quoted, expansions, rewriteBacktick) ~ "\"";
    }

    string rewriteInterior(string quoted, QuotedRewritePart[] expansions, string delegate(string) rewriteBacktick) {
        auto output = appender!string;
        size_t start;
        foreach (part_; expansions) {
            auto expansion = quoted[part_.start .. part_.end];
            output.put(quoted[start .. part_.start]);
            if (part_.kind == QuotedRewriteKind.simple) output.put(specialParameter(expansion));
            else if (part_.kind == QuotedRewriteKind.backtick) output.put(backtick(expansion, rewriteBacktick));
            else output.put(expansion);
            start = part_.end;
        }
        output.put(quoted[start .. $]);
        return output.data;
    }
}

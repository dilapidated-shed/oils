module yshd.source_rewrite;

import std.algorithm.sorting : sort;
import std.array : appender;
import std.string : indexOf, lastIndexOf, startsWith, stripLeft;

import yshd.braces : BraceWordPart, detectBraceWord;
import yshd.expr : ParseError;
import yshd.lexer : TokenKind;
import yshd.syntax_tree : SyntaxTilde, syntaxWord;

package struct RewriteWord {
    string spelling;
    BraceWordPart[] parts;
}

package enum QuotedRewriteKind { simple, braced, command, backtick, expression, escape, continuation }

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
        // A redirect can rewind PrintUntil. The bytes after the last
        // operator are not printed until the next visit, so an environment
        // quote at this position comes before them.
        string deferred;
    }

    private struct Mask {
        string source;
        size_t start;
    }

    private string original;
    private Edit[] edits;
    private Mask[] masks;
    private Mask[] fragments;
    private size_t pendingDocument = size_t.max;
    private bool clipToCursor;
    private size_t[] visits;

    this(string original, bool clipToCursor = false) {
        this.original = original;
        this.clipToCursor = clipToCursor;
    }

    void reach(string source, size_t end) {
        visit(originalOffset(source, end));
    }

    private size_t cursor() const {
        return visits.length ? visits[$ - 1] : 0;
    }

    // Visits normally append in order. Keep the few closing tokens of
    // enclosing commands at the end when their bodies are visited later.
    private void visit(size_t position) {
        visits ~= position;
        auto i = visits.length - 1;
        while (i && visits[i - 1] > position) {
            visits[i] = visits[i - 1];
            --i;
        }
        visits[i] = position;
    }

    private size_t precedingCursor(size_t start) const {
        foreach_reverse (position; visits) {
            if (position <= start) return position;
        }
        return 0;
    }

    // Redirect removal pads out the operator and operand. Parse the
    // resulting command words but edit only the corresponding input bytes.
    void pushMask(string masked, string source, size_t start) {
        if (start > source.length || masked.length > source.length - start)
            throw new ParseError("Source rewrite lost the masked command range");
        masks ~= Mask(masked, originalOffset(source, start));
    }

    void popMask() { masks = masks[0 .. $ - 1]; }

    // A pipeline or &&/|| clause keeps only its own header and queued
    // bodies. The fresh newline between them isn't a source byte. Record
    // each physical piece, including pieces of an enclosing fragment.
    void recordFragment(string copy, string source, size_t offset) {
        auto start = originalOffset(source, offset);
        if (copy.length > original.length - start || original[start .. start + copy.length] != copy)
            throw new ParseError("Source rewrite lost a here-document fragment");
        fragments ~= Mask(copy, start);
    }

    string originalSpan(string source, size_t start, size_t end) {
        auto left = originalOffset(source, start);
        auto right = originalOffset(source, end);
        if (left > right) throw new ParseError("Reversed here-document source span");
        return original[left .. right];
    }

    // DoRedirect prints the complete body before the next command on the
    // same header. PrintUntil then moves back to that command's first
    // visited word. Keep the emitted bytes and shorten the consumed range.
    private void resumeHeader(size_t position) {
        if (pendingDocument == size_t.max) return;
        auto edit = &edits[pendingDocument];
        if (position < edit.end && position >= edit.start) {
            if (visits.length && visits[$ - 1] == edit.end) visits.length--;
            edit.end = position;
            visit(position);
        }
        pendingDocument = size_t.max;
    }

    void documents(string source, size_t start, size_t end, string text) {
        auto left = originalOffset(source, start);
        auto right = originalOffset(source, end);
        resumeHeader(left);
        auto through = right < left ? left : right;
        pendingDocument = edits.length;
        edits ~= Edit(left, through, text, original[right .. through]);
        visit(through);
    }

    size_t cursorThrough(string source, size_t end) {
        auto start = originalOffset(source, 0);
        auto at = precedingCursor(originalOffset(source, end));
        return at < start ? 0 : at - start;
    }

    void ordinaryRedirects(string source, size_t first, size_t last, size_t at) {
        resumeHeader(originalOffset(source, first));
        if (at > first) {
            auto split = last < at ? last : at;
            auto position = originalOffset(source, at);
            edits ~= Edit(position, position, source[first .. split], source[split .. at]);
        }
        reach(source, last > at ? last : at);
    }

    // for_iter.Args writes its replacement before SkipUntil(do), dropping
    // any unvisited bytes (including a previous command separator).
    void implicitLoop(string source, size_t start, size_t end, string name) {
        auto at = precedingCursor(originalOffset(source, start));
        replace(original, at, originalOffset(source, end), "for " ~ name ~ " in @ARGV {");
    }

    // _DoSimple writes the opening RHS quote before printing the bytes
    // leading up to the environment binding (even a preceding semicolon).
    private void writeBefore(string word, string text) {
        if (!text.length) return;
        auto position = originalOffset(word, 0);
        if (pendingDocument != size_t.max && position < edits[pendingDocument].end) {
            edits[pendingDocument].text ~= text;
            return;
        }
        auto at = precedingCursor(position);
        if (edits.length && edits[$ - 1].end == at &&
                (edits[$ - 1].start == at || edits[$ - 1].deferred.length))
            edits[$ - 1].text ~= text;
        else edits ~= Edit(at, at, text);
    }

    private size_t originalOffset(string source, size_t index) {
        if (index <= source.length) foreach_reverse (mask; masks) {
            if (source.ptr >= mask.source.ptr &&
                    source.ptr + source.length <= mask.source.ptr + mask.source.length)
                return mask.start + cast(size_t)(source.ptr - mask.source.ptr) + index;
        }
        if (index <= source.length) foreach_reverse (part; fragments) {
            auto point = source.ptr + index;
            if (point >= part.source.ptr && point <= part.source.ptr + part.source.length)
                return part.start + cast(size_t)(point - part.source.ptr);
        }
        if (index > source.length || source.ptr < original.ptr ||
                source.ptr + source.length > original.ptr + original.length)
            throw new ParseError("Source rewrite lost the original byte range");
        return cast(size_t)(source.ptr - original.ptr) + index;
    }

    void replace(string source, size_t start, size_t end, string text, bool observeEnd = true) {
        if (start > end) throw new ParseError("Source rewrite lost the original byte range");
        if (pendingDocument != size_t.max) resumeHeader(originalOffset(source, start));
        auto position = originalOffset(source, end);
        if (observeEnd) visit(position);
        if (source[start .. end] == text) return;
        // A later prefix may insert a quote just before unchanged trailing
        // bytes of the previous word (e.g. the closing double quote).
        if (!observeEnd) {
            while (end > start && text.length && source[end - 1] == text[$ - 1]) {
                --end;
                --position;
                text = text[0 .. $ - 1];
            }
        }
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
            if (!clipToCursor || edit.end < end) output.put(edit.deferred);
            start = edit.end < end ? edit.end : end;
        }
        output.put(original[start .. end]);
        return output.data;
    }

    void command(RewriteWord[] words, QuotedRewritePart[] delegate(string) inspectQuote,
            string delegate(string) rewriteBacktick) {
        if (!words.length) return;
        size_t assignments;
        while (assignments < words.length && assignmentNameEnd(words[assignments].spelling))
            ++assignments;
        if (assignments == words.length) {
            if (pendingDocument != size_t.max) resumeHeader(originalOffset(words[0].spelling, 0));
            foreach (index, ref word; words) {
                const equal = assignmentNameEnd(word.spelling);
                auto prefix = index == 0 ? "setvar " : "";
                auto comma = index + 1 < words.length ? "," : "";
                reach(word.spelling, equal + 1);
                auto rhs = assignmentValue(word, equal + 1, comma, inspectQuote, rewriteBacktick);
                replace(word.spelling, 0, word.spelling.length,
                    prefix ~ word.spelling[0 .. equal] ~ " = " ~ rhs, false);
            }
            return;
        }

        foreach (word; words[0 .. assignments]) {
            const start = assignmentNameEnd(word.spelling) + 1;
            auto rhs = assignmentValue(word, start, "", inspectQuote, rewriteBacktick, true);
            if (start < word.spelling.length) replace(word.spelling, start, word.spelling.length, rhs, false);
        }
        words = words[assignments .. $];
        auto first = words[0].spelling;
        if (pendingDocument != size_t.max) resumeHeader(originalOffset(first, 0));
        // The reference's dot rewrite returns immediately, before visiting
        // any arguments to the builtin.
        if (first == ".") {
            replace(first, 0, first.length, "source");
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

    private string assignmentValue(RewriteWord word, size_t rhsStart, string comma,
            QuotedRewritePart[] delegate(string) inspectQuote, string delegate(string) rewriteBacktick,
            bool environment = false) {
        auto rhs = word.spelling[rhsStart .. $];
        if (!rhs.length) {
            if (!environment) return "''" ~ comma;
            writeBefore(word.spelling, "''");
            return "";
        }
        BraceWordPart[] parts;
        foreach (part; word.parts) {
            auto end = part.source.ptr + part.source.length;
            if (end <= rhs.ptr) continue;
            if (part.source.ptr < rhs.ptr)
                unsupported(rhs, 0, "an unrecognized shell assignment word");
            parts ~= part;
        }
        if (!parts.length) unsupported(rhs, 0, "a shell assignment word without source parts");
        // _GetRhsStyle counts OSH parts. Reuse the shell word builder to
        // combine e.g. foo-bar, separate slash tokens and detect ~user.
        auto tree = syntaxWord(parts, null, SyntaxTilde.assignment);
        // Lit_TPound is a single shell token even though the expression
        // lexer reads each # separately.
        const single = tree is null ? parts.length == 1 || rhs == "###" : tree.fields.length == 1;
        auto delimiter = "\"";
        if (single) {
            auto kind = parts[0].token.kind;
            if (kind == TokenKind.backtickSubstitution || kind == TokenKind.processSubIn ||
                    kind == TokenKind.processSubOut || kind == TokenKind.tilde ||
                    kind == TokenKind.dollar && rhs.length > 1 && "{([".indexOf(rhs[1]) >= 0)
                delimiter = "";
            else if (rhs == "$" || kind != TokenKind.dollar && kind != TokenKind.doubleQuoted)
                delimiter = "'";
        }
        // DoRhsWord prints its closing quote and comma at the last
        // visited token. The remaining original bytes follow that cursor.
        auto value = new SourceRewrite(rhs, true);
        auto output = value.rewriteWord(RewriteWord(rhs, parts), inspectQuote, rewriteBacktick, true);
        auto end = value.cursor;
        if (tree !is null && tree.fields.length && tree.fields[$ - 1].value.label == "word_part.TildeSub")
            end = cast(size_t)rhs.lastIndexOf('~');
        if (environment) writeBefore(word.spelling, delimiter);
        if (pendingDocument != size_t.max) resumeHeader(originalOffset(rhs, 0));
        reach(rhs, end);
        auto tail = rhs[end .. $];
        if (tail.length > output.length || output[$ - tail.length .. $] != tail)
            unsupported(rhs, end, "a clipped assignment word");
        return (environment ? "" : delimiter) ~ output[0 .. $ - tail.length] ~ delimiter ~ comma ~ tail;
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
            string delegate(string) rewriteBacktick, bool assignment = false) {
        if (!word.parts.length || !assignment && detectBraceWord(word.parts).present) return word.spelling;
        if (!assignment && word.parts[0].token.kind == TokenKind.tilde && terminalTilde(word.spelling)) {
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
                if (spelling.startsWith("$\"")) {
                    output.put(rewriteDoubleQuote(spelling, word.spelling == spelling, inspectQuote, rewriteBacktick));
                    break;
                }
                output.put(specialParameter(spelling));
                reach(spelling, skippedDollarPart(spelling) ? 0 : spelling.length);
                break;
            case TokenKind.doubleQuoted:
                output.put(rewriteDoubleQuote(spelling, word.spelling == spelling, inspectQuote, rewriteBacktick));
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
        return "$(" ~ rewriteBacktick(body) ~ ")";
    }

    private string rewriteDoubleQuote(string spelling, bool wholeWord,
            QuotedRewritePart[] delegate(string) inspectQuote, string delegate(string) rewriteBacktick) {
        // Work on the source bytes. Triple-quote evaluation strips indentation.
        const size_t prefix = spelling[0] == '$' ? 1 : 0;
        const size_t width = spelling[prefix .. $].startsWith("\"\"\"") ? 3 : 1;
        const opening = prefix + width;
        auto quoted = spelling[opening .. $ - width];
        // In the lossless token stream the third opening quote anchors
        // a triple string, so the other two survive whole-word unquoting.
        auto before = width == 3 ? spelling[0 .. opening - 1] : "";
        auto expansions = inspectQuote(quoted);
        auto raw = quoted;
        trimContinuations(quoted, expansions, false);
        size_t leading, first;
        while (first < expansions.length && expansions[first].kind == QuotedRewriteKind.continuation &&
                expansions[first].start == leading)
            leading = expansions[first++].end;
        if (wholeWord && first + 1 == expansions.length && expansions[first].start == leading &&
                expansions[first].end == quoted.length) {
            auto part = quoted[leading .. $];
            final switch (expansions[first].kind) {
            case QuotedRewriteKind.simple:
                auto name = part[1];
                if (part == "$@" || name >= 'a' && name <= 'z' || name >= 'A' && name <= 'Z' || name == '_' ||
                        name >= '0' && name <= '9') {
                    reach(spelling, spelling.length);
                    return before ~ (part == "$@" ? "@ARGV" : part);
                }
                break;
            case QuotedRewriteKind.braced:
            case QuotedRewriteKind.command:
                reach(spelling, spelling.length);
                return before ~ quoted;
            case QuotedRewriteKind.backtick:
                reach(spelling, spelling.length);
                return before ~ quoted[0 .. leading] ~ backtick(part, rewriteBacktick);
            case QuotedRewriteKind.escape:
            case QuotedRewriteKind.expression:
            case QuotedRewriteKind.continuation:
                break;
            }
        }
        auto end = quoted.length ? opening + quoted.length : 0;
        if (expansions.length && expansions[$ - 1].end == quoted.length) {
            auto last = expansions[$ - 1];
            if (last.kind == QuotedRewriteKind.expression || last.kind == QuotedRewriteKind.escape ||
                    last.kind == QuotedRewriteKind.simple && skippedDollarPart(quoted[last.start .. last.end]))
                end = last.start + opening;
        }
        reach(spelling, end);
        return spelling[0 .. opening] ~ rewriteInterior(raw, expansions, rewriteBacktick) ~ spelling[$ - width .. $];
    }

    // A continued newline isn't a word part. The reference cursor copies
    // it only when it visits a later part.
    private static void trimContinuations(ref string body, ref QuotedRewritePart[] parts, bool stripTabs) {
        while (parts.length && parts[$ - 1].kind == QuotedRewriteKind.continuation &&
                parts[$ - 1].end == body.length) {
            auto end = parts[$ - 1].start;
            if (stripTabs) {
                auto start = end;
                while (start && body[start - 1] == '\t') --start;
                if (!start || body[start - 1] == '\n') end = start;
            }
            body = body[0 .. end];
            parts = parts[0 .. $ - 1];
        }
    }

    // DoRedirect emits no header trivia if the document has no parts.
    static bool trimHereDocument(ref string body, ref QuotedRewritePart[] parts, bool stripTabs) {
        trimContinuations(body, parts, stripTabs);
        if (!body.length) return false;
        if (parts.length && parts[$ - 1].end == body.length) {
            auto last = parts[$ - 1];
            if (last.kind == QuotedRewriteKind.expression ||
                    last.kind == QuotedRewriteKind.simple && skippedDollarPart(body[last.start .. last.end])) {
                body = body[0 .. last.start];
                parts = parts[0 .. $ - 1];
            }
        }
        return true;
    }

    string rewriteInterior(string quoted, QuotedRewritePart[] expansions,
            string delegate(string) rewriteBacktick, bool hereDocument = false) {
        auto output = appender!string;
        size_t start;
        foreach (part_; expansions) {
            auto expansion = quoted[part_.start .. part_.end];
            output.put(quoted[start .. part_.start]);
            if (part_.kind == QuotedRewriteKind.simple) output.put(specialParameter(expansion));
            else if (part_.kind == QuotedRewriteKind.backtick) output.put(backtick(expansion, rewriteBacktick));
            else if (hereDocument && part_.kind == QuotedRewriteKind.escape)
                output.put("'" ~ expansion[1 .. $] ~ "'");
            else output.put(expansion);
            start = part_.end;
        }
        output.put(quoted[start .. $]);
        return output.data;
    }
}

unittest {
    import std.exception : assertThrown;
    import yshd.options : ShellOptions;
    import yshd.program : rewriteShellSource;

    auto osh = new ShellOptions();
    assert(rewriteShellSource("cat >out 3<<EOF\n\\$@ $@ $# \\\\ \\\"\nEOF\n", osh) ==
        "cat >out 3<<< \"\"\"\n'$'@ $[join(ARGV)] $Argc '\\' \\\"\n\"\"\"\n");
    assert(rewriteShellSource("declare -a x=(\"$@\" b)\ntry echo \"$@\"\n", osh) ==
        "declare -a x=(\"$@\" b)\ntry echo @ARGV\n");
    assert(rewriteShellSource("name=a-b path=~user/bin home=~user\n", osh) ==
        "setvar name = 'a-b', path = \"~user/bin\", home = ~user\n");
    assert(rewriteShellSource("A=one B=\"$@\" [ \"$x\" ] >file\n", osh) ==
        "'A=one'\" B=@ARGV\" test $x >file\n");
    assert(rewriteShellSource("echo \"a $@\"; A=one . \"$x\"\n", osh) ==
        "echo \"a $[join(ARGV)]'\"; A=one' source \"$x\"\n");
    assert(rewriteShellSource("while foo; do A= B=one cmd; done\n", osh) ==
        "while foo {''' A= B=one' cmd; }\n");
    assert(rewriteShellSource("A=\"\\$\" cmd\n", osh) == "\"A=\"\"\\$\" cmd\n");
    assert(rewriteShellSource("A=\"\\\n$@\\\n\" cmd\n", osh) == "\"A=@ARGV\" cmd\n");
    assert(rewriteShellSource("cat 3<<A 4<<'B' # header\nfirst $@\nA\nsecond $#\nB\necho \"$@\"\n", osh) ==
        "cat 3<<< \"\"\" 4<<'B' # header\nfirst $[join(ARGV)]\n\"\"\"\n" ~
        "<<< ''' # header\nfirst $@\nA\nsecond $#\n'''\necho @ARGV\n");
    assert(rewriteShellSource("cat <<A <<B <<C\nA\nB\nC\n", osh) ==
        "cat <<< \"\"\"\"\"\"\n<<< \"\"\"\"\"\"\n<<< \"\"\"\"\"\"\n");
    assert(rewriteShellSource("cat <<-A <<B\n\t\\\nA\n$@\\\nB\n", osh) ==
        "cat <<< \"\"\"\"\"\"\n<<< \"\"\"\n\t\\\nA\n$[join(ARGV)]\"\"\"\n");
    assertThrown!ParseError(rewriteShellSource("A=one cat <<A <<B\nfirst\nA\nunfinished\n", osh));
    assert(rewriteShellSource("cat <<A >out <<B\nfirst\nA\nsecond\nB\n", osh) ==
        "cat <<< \"\"\" >out <<B\nfirst\n\"\"\"\n>out <<< \"\"\"\nfirst\nA\nsecond\n\"\"\"\n");
    // The reference printer revisits the header, including the previous
    // document's raw bytes, when it moves to the next pipeline stage.
    assert(rewriteShellSource("cat <<A | cat <<B\nleft $@\nA\nright $#\nB\n", osh) ==
        "cat <<< \"\"\" | cat <<B\nleft $[join(ARGV)]\n\"\"\"\n" ~
        "cat <<< \"\"\"\nleft $@\nA\nright $Argc\n\"\"\"\n");
    assert(rewriteShellSource("cat <<A; X=one echo \"$@\"\n$@\nA\n", osh) ==
        "cat <<< \"\"\"; X=one echo \"$@\"\n$[join(ARGV)]\n\"\"\"\n'one' echo @ARGV\n$@\nA\n");
    assertThrown!ParseError(rewriteShellSource("cat <<A | cat <<B\nok\nA\nmissing\n", osh));
    assert(rewriteShellSource("echo earlier\ncat <<EOF >out\nfoo\nEOF\n", osh) ==
        "echo earlier\ncat <<< \"\"\" >out\nfoo\n\"\"\"\n>out\nfoo\nEOF\n");
    assert(rewriteShellSource("echo earlier\nfor name; do echo \"$name\"; done\n", osh) ==
        "echo earlierfor name in @ARGV { echo $name; }\n");
    assert(rewriteShellSource("echo >out \"$@\" plain 2>err last\n", osh) ==
        "echo >out @ARGV plain 2>err last>out \"$@\" plain 2>err last\n");
    assert(rewriteShellSource("cat <<E >out\nfoo\nE\nA=two echo hi\n", osh) ==
        "cat <<< \"\"\" >out\nfoo\n\"\"\"\n'>out\nfoo\nE\nA=two' echo hi\n");
    assert(rewriteShellSource("f() { echo \"$@\"; } >out\n", osh) ==
        "proc f f() { echo \"$@\"; } >out\n");
    assertThrown!ParseError(rewriteShellSource("cat <<EOF >out\nunfinished\n", osh));

    auto ysh = new ShellOptions(true);
    assert(rewriteShellSource("try { echo \"$@\" }; echo $\"$@\"\n", ysh) ==
        "try { echo \"$@\" }; echo @ARGV\n");
    assert(rewriteShellSource("echo \"\"\"\n    hi $@\n    \"\"\"\n", ysh) ==
        "echo \"\"\"\n    hi $[join(ARGV)]\n    \"\"\"\n");
}

module yshd.pattern;

import std.array : join;
import std.string : indexOf, toStringz;
import yshd.libc_patterns : fnmatch;
version (linux) import yshd.libc_patterns : FNM_CASEFOLD;
import libcPatterns = yshd.libc_patterns;
import yshd.value : FatalRuntimeError, WordExpansionFailure, YshError;
import yshd.state : Memory;

enum bool extendedGlobSupported = __traits(compiles, libcPatterns.FNM_EXTMATCH);

class ExtendedGlobFailure : WordExpansionFailure {
    this(string pattern) { super("failglob: Extended glob " ~ pattern ~ " matched no files"); }
}

/// Quoting belongs to each fragment, not to the whole concatenated word.
/// Keep it until a consumer chooses literal text or a shell pattern.
struct WordFragment {
    string text;
    bool quoted;
    bool splitEligible;
    bool arrayPart;
    string[] elements;
    char extendedOperator = '\0';
    bool pathStar;
    ShellWord[] extendedArms;
}

struct ShellWord {
    WordFragment[] fragments;
    bool hasArray;
    bool hasExtendedGlob;

    void append(string text, bool quoted, bool splitEligible = false) {
        fragments ~= WordFragment(text, quoted, splitEligible);
    }

    // Only the word parser can create this operator. Preserve the spelling for
    // literal consumers, noglob, unmatched patterns, and diagnostics.
    void appendLiteral(string spelling) {
        auto fragment = WordFragment(spelling);
        fragment.pathStar = spelling == "✱";
        fragments ~= fragment;
    }

    void appendArray(string[] elements, bool quoted = true) {
        fragments ~= WordFragment("", quoted, !quoted, true, elements);
        hasArray = true;
    }

    void appendWord(ShellWord word) {
        fragments ~= word.fragments;
        hasArray = hasArray || word.hasArray;
        hasExtendedGlob = hasExtendedGlob || word.hasExtendedGlob;
    }

    void appendExtendedGlob(char operation, ShellWord[] arms) {
        WordFragment fragment;
        fragment.extendedOperator = operation == ',' ? '@' : operation;
        fragment.extendedArms = arms;
        fragments ~= fragment;
        hasExtendedGlob = true;
        foreach (arm; arms) hasArray = hasArray || arm.hasArray;
    }

    string text(bool allowExtendedGlob = false, string arraySeparator = " ") const {
        if (hasExtendedGlob) {
            if (!allowExtendedGlob) throw new FatalRuntimeError("Extended glob not allowed in this word");
            string result;
            appendPattern(result, false);
            return result;
        }
        string result;
        foreach (fragment; fragments)
            result ~= fragment.arrayPart ? fragment.elements.join(arraySeparator) : fragment.text;
        return result;
    }

    private ShellWord[] argumentFrames() {
        ShellWord[] frames = [ShellWord.init];
        foreach (fragment; fragments) {
            if (!fragment.arrayPart) {
                frames[$ - 1].fragments ~= fragment;
                continue;
            }
            foreach (index, element; fragment.elements) {
                if (index) frames ~= ShellWord.init;
                frames[$ - 1].append(element, fragment.quoted, fragment.splitEligible);
            }
        }
        return frames;
    }

    // Assignment builtins use the same argument frames as ordinary commands,
    // with splitting and filename expansion disabled.
    string[] assignmentBuiltinArguments() {
        if (hasExtendedGlob) throw new FatalRuntimeError("Extended glob not allowed in this word");
        string[] result;
        foreach (frame; hasArray ? argumentFrames() : [this]) {
            if (frame.fragments.length) result ~= frame.text();
        }
        return result;
    }

    package bool hasGlob(bool literalOnly = false) const {
        bool leftBracket;
        foreach (fragment; fragments) {
            if (fragment.pathStar) return true;
            if (fragment.quoted || (literalOnly && fragment.splitEligible)) continue;
            foreach (ch; fragment.text) {
                if (ch == '*' || ch == '?') return true;
                if (ch == '[') leftBracket = true;
                else if (ch == ']' && leftBracket) return true;
            }
        }
        return false;
    }

    string fnmatchPattern() const {
        string result;
        appendPattern(result, true);
        return result;
    }

    private bool hasPathStar() const {
        foreach (fragment; fragments) if (fragment.pathStar) return true;
        return false;
    }

    // For directory traversal, replace only the outermost groups with `*`.
    // The full pattern keeps each nested group and each arm's quote boundaries.
    private void appendPattern(ref string result, bool escapeQuoted, bool coarse = false,
            bool quoteValues = false) const {
        foreach (fragment; fragments) {
            if (fragment.pathStar && escapeQuoted) {
                result ~= '*';
                continue;
            }
            if (fragment.extendedOperator) {
                if (coarse) {
                    result ~= '*';
                    continue;
                }
                result ~= fragment.extendedOperator;
                result ~= '(';
                foreach (index, arm; fragment.extendedArms) {
                    if (index) result ~= '|';
                    arm.appendPattern(result, escapeQuoted);
                }
                result ~= ')';
                continue;
            }
            auto text = fragment.arrayPart ? fragment.elements.join(" ") : fragment.text;
            const literal = fragment.quoted || (quoteValues && fragment.splitEligible);
            if (!escapeQuoted || !literal) {
                result ~= text;
                continue;
            }
            foreach (char ch; text) {
                if ("\\*?[]-:!()|".indexOf(ch) >= 0) result ~= '\\';
                result ~= ch;
            }
        }
    }

    string erePattern() const {
        if (hasExtendedGlob) throw new FatalRuntimeError("Extended glob not allowed in this word");
        string result;
        foreach (fragment; fragments) foreach (char ch; fragment.text) {
            if (fragment.quoted && ".^$*+?{}[]\\|()".indexOf(ch) >= 0) result ~= '\\';
            result ~= ch;
        }
        return result;
    }
}

private bool isFieldDelimiter(string ifs, string character) {
    import yshd.split : firstShellCharacter;
    if (character[0] < 128) return ifs.indexOf(character[0]) >= 0;
    while (ifs.length) {
        auto delimiter = firstShellCharacter(ifs);
        if (character == delimiter) return true;
        ifs = ifs[delimiter.length .. $];
    }
    return false;
}

/// IFS splitting applies to unquoted expansion characters, never to
/// literal text or quoted fragments. Preserve fragment quoting for globbing.
ShellWord[] splitShellWord(ShellWord word, string ifs) {
    import yshd.split : firstShellCharacter;
    ShellWord[] fields;
    ShellWord field;
    bool present, whitespace;
    void emit() { fields ~= field; field = ShellWord.init; present = false; whitespace = false; }
    foreach (fragment; word.fragments) {
        if (fragment.pathStar) {
            if (whitespace && present) emit();
            field.fragments ~= fragment;
            present = true;
            continue;
        }
        if (!fragment.text.length && fragment.quoted) {
            if (whitespace && present) emit();
            present = true;
            field.append("", true);
        }
        for (size_t i; i < fragment.text.length;) {
            auto character = firstShellCharacter(fragment.text[i .. $]);
            i += character.length;
            auto ch = character[0];
            bool delimiter = fragment.splitEligible && !fragment.quoted && isFieldDelimiter(ifs, character);
            if (delimiter && (ch == ' ' || ch == '\t' || ch == '\n')) {
                if (present) whitespace = true;
            } else if (delimiter) {
                emit(); // Non-whitespace IFS delimiters also delimit empty fields.
            } else {
                if (whitespace && present) emit();
                field.append(character, fragment.quoted);
                present = true;
            }
        }
    }
    if (present) fields ~= field;
    return fields;
}

unittest {
    string[] fields(string text, string ifs) {
        ShellWord word;
        word.append(text, false, true);
        string[] values;
        foreach (field; splitShellWord(word, ifs)) values ~= field.text();
        return values;
    }
    assert(fields("ça界b🌐ç", " ç界🌐") == ["", "a", "b", ""]);
    assert(fields("éçè", "ç") == ["é", "è"]);
    assert(fields("\xc3 \xa7", "ç ") == ["\xc3", "\xa7"]);
    assert(fields("ç\xa7x", "\xa7") == ["ç", "x"]);
    assert(fields("a\xffb", "\xff") == ["a", "b"]);
    assert(fields("a\xed\xa0\x80b", " ") == ["a\xed\xa0\x80b"]);
}

string[] expandShellWord(ShellWord word, Memory mem, bool commandPosition = false) {
    import yshd.glob : globPaths;
    bool simple = mem.options.get("simple_word_eval");
    bool noGlob = mem.options.get("noglob");
    string[] result;

    if (word.hasExtendedGlob) {
        if (simple) throw new FatalRuntimeError("Extended glob not allowed in this word");
        if (word.hasArray) throw new FatalRuntimeError("Extended globs and arrays can't appear in the same word");
        string pattern;
        word.appendPattern(pattern, !noGlob);
        if (noGlob) return [pattern];
        if (pattern.canFindNul()) throw new YshError("shell patterns cannot contain NUL bytes");

        string coarse;
        word.appendPattern(coarse, true, true);
        // Extended glob arguments are one pattern, irrespective of IFS.
        foreach (path; globPaths(coarse, mem)) {
            if (matchesFnmatchPattern(pattern, path, false)) result ~= path;
        }
        if (result.length) return result;
        if (mem.options.get("failglob")) throw new ExtendedGlobFailure(pattern);
        if (mem.options.get("nullglob")) return [];
        return [unescapeGlob(pattern)];
    }

    void expandPattern(string pattern, string literal, bool preserveLiteral = false) {
        if (!noGlob) {
            auto paths = globPaths(pattern, mem);
            if (paths.length) { result ~= paths; return; }
            if (mem.options.get("failglob")) {
                import yshd.traps : shellQuote;
                throw new WordExpansionFailure("failglob: Pattern " ~ shellQuote(literal) ~ " matched no files");
            }
            if (mem.options.get("nullglob")) return;
        }
        result ~= simple && !preserveLiteral ? unescapeGlob(literal) : literal;
    }

    // A literal glob operator opts the whole evaluated word into string
    // evaluation. Substituted bytes alone never opt in. Strict array checks
    // happen before glob options such as noglob, just as in Oils.
    if (simple && !commandPosition && word.hasGlob(true)) {
        if (word.hasArray && mem.options.get("strict_array"))
            throw new FatalRuntimeError("This word should yield a string, but it contains an array");
        auto text = word.text();
        if (word.hasPathStar()) {
            // A path supplied by the caller can itself contain glob punctuation.
            // Keep it literal when adjoining an explicit wildcard.
            string pattern;
            word.appendPattern(pattern, true, false, true);
            expandPattern(pattern, text, true);
        } else expandPattern(text, text);
        return result;
    }

    foreach (frame; word.hasArray ? word.argumentFrames() : [word]) {
        if (!frame.fragments.length) continue;
        if (simple) { result ~= frame.text(); continue; }
        auto cell = mem.findDynamicCell("IFS");
        auto ifs = cell is null ? " \t\n" : cell.value.stringValue;
        foreach (field; splitShellWord(frame, ifs)) {
            if (field.hasGlob()) expandPattern(field.fnmatchPattern(), field.text());
            else result ~= field.text();
        }
    }
    return result;
}

package string unescapeGlob(string pattern) {
    import yshd.value : InterpreterFailure;
    string result;
    for (size_t index; index < pattern.length; ++index) {
        char ch = pattern[index];
        if (ch == '\\' && index + 1 < pattern.length) {
            ch = pattern[++index];
            if (ch == '@') ch = '\\';
            else if ("\\*?[]-:!()|".indexOf(ch) < 0)
                throw new InterpreterFailure("Unexpected escaped character in glob pattern");
        }
        result ~= ch;
    }
    return result;
}

bool matchesShellPattern(ShellWord word, string subject, bool ignoreCase) {
    return matchesFnmatchPattern(word.fnmatchPattern(), subject, ignoreCase);
}

package bool matchesFnmatchPattern(string pattern, string subject, bool ignoreCase) {
    // Match libc's byte-string boundary explicitly rather than truncating.
    if (pattern.canFindNul() || subject.canFindNul())
        throw new YshError("shell patterns cannot contain NUL bytes");
    version (linux) enum caseFold = FNM_CASEFOLD;
    else enum caseFold = 0;
    version (linux) {} else {
        if (ignoreCase) throw new YshError("nocasematch is not translated on this target");
    }
    int flags = ignoreCase ? caseFold : 0;
    // The Oils libc wrapper enables extended matching for dynamic patterns too.
    static if (extendedGlobSupported) flags |= libcPatterns.FNM_EXTMATCH;
    return fnmatch(pattern.toStringz(), subject.toStringz(), flags) == 0;
}

private bool canFindNul(string value) {
    foreach (char ch; value) if (ch == '\0') return true;
    return false;
}

unittest {
    ShellWord word;
    word.append("*", true);
    word.append(".h", false);
    assert(matchesShellPattern(word, "*.h", false));
    assert(!matchesShellPattern(word, "header.h", false));
    ShellWord mixed;
    mixed.append("prefix[", true);
    mixed.append("*", false);
    mixed.append("]", true);
    assert(matchesShellPattern(mixed, "prefix[abc]", false));
    ShellWord slash;
    slash.append("a\\*", false);
    assert(!matchesShellPattern(slash, "a\\tail", false));
    assert(matchesShellPattern(slash, "a*", false));
}

unittest {
    static if (extendedGlobSupported) {
        ShellWord first, second, nested;
        first.append("a*", true);
        second.append("b", false);
        nested.appendExtendedGlob('+', [second]);
        ShellWord pattern;
        pattern.appendExtendedGlob(',', [first, nested, ShellWord.init]);
        pattern.append(".txt", false);
        assert(matchesShellPattern(pattern, "a*.txt", false));
        assert(matchesShellPattern(pattern, "bbb.txt", false));
        assert(matchesShellPattern(pattern, ".txt", false));
        assert(!matchesShellPattern(pattern, "apple.txt", false));

        ShellWord dynamicPattern, quotedPattern;
        dynamicPattern.append("@(a|b)", false, true);
        quotedPattern.append("@(a|b)", true);
        assert(matchesShellPattern(dynamicPattern, "a", false));
        assert(!matchesShellPattern(quotedPattern, "a", false));
        assert(matchesShellPattern(quotedPattern, "@(a|b)", false));
    }
}

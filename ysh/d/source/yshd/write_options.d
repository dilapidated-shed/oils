module yshd.write_options;

import std.algorithm.searching : startsWith;
import yshd.io_ysh : WriteEncoding, renderWrite, attachedBoolean;
import yshd.value : UsageError, ValueKind, YshDict, YshTypeError;

struct WriteOption {
    string name;
    string flag;
    bool takesWord;
    string help;
}

/// The editor and the builtin use the same declarations. A flag consuming
/// a word has a Str value in a typed call. A switch takes an explicit Bool.
immutable WriteOption[] writeOptions = [
    WriteOption("sep", "--sep", true, "Str between words. The default is a newline."),
    WriteOption("end", "--end", true, "Str after the last word. The default is a newline."),
    WriteOption("json", "--json", false, "Bool. Quote each word as JSON. Takes precedence over j8."),
    WriteOption("j8", "--j8", false, "Bool. Quote each word as J8, preserving invalid UTF-8 bytes."),
    WriteOption("n", "-n", false, "Bool. Suppress the ending, including a custom end."),
];

/// Parse the already expanded words once. Typed values override the
/// corresponding flags, including when a Bool explicitly disables one.
package string writeOutput(string[] words, YshDict named) {
    string separator = "\n", ending = "\n";
    bool noNewline, json, j8;

    void setOption(string name, string word, bool enabled) {
        switch (name) {
        case "sep": separator = word; break;
        case "end": ending = word; break;
        case "json": json = enabled; break;
        case "j8": j8 = enabled; break;
        case "n": noNewline = enabled; break;
        default: assert(0, name);
        }
    }

    size_t first;
    flags: while (first < words.length) {
        auto word = words[first];
        if (word.length < 2 || word[0] != '-') break;
        ++first;
        if (word == "--") break;
        foreach (ref option; writeOptions) {
            if (word != option.flag) {
                // Keep the attached forms accepted by the existing word parser.
                if (!word.startsWith(option.flag)) continue;
                auto suffix = word[option.flag.length .. $];
                if (option.flag != "-n") {
                    if (suffix[0] != '=') continue;
                    suffix = suffix[1 .. $];
                }
                if (option.takesWord) setOption(option.name, suffix, true);
                else setOption(option.name, null, attachedBoolean(suffix));
                continue flags;
            }
            if (option.takesWord && first == words.length)
                throw new UsageError(word ~ " requires an argument");
            setOption(option.name, option.takesWord ? words[first++] : null, true);
            continue flags;
        }
        throw new UsageError("write: invalid flag " ~ word);
    }

    if (named !is null) foreach (name, value; named) {
        bool known;
        foreach (ref option; writeOptions) {
            if (name != option.name) continue;
            if (value.kind != (option.takesWord ? ValueKind.stringValue : ValueKind.boolean))
                throw new YshTypeError("write: " ~ name ~ " expects " ~ (option.takesWord ? "Str" : "Bool"));
            setOption(name, value.stringValue, value.booleanValue);
            known = true;
            break;
        }
        if (!known) throw new UsageError("write: unknown named argument " ~ name);
    }
    auto encoding = json ? WriteEncoding.json : (j8 ? WriteEncoding.j8 : WriteEncoding.plain);
    return renderWrite(words[first .. $], separator, noNewline ? "" : ending, encoding);
}

module yshd.fc;

import std.algorithm.comparison : max, min;
import std.ascii : isDigit;
import std.string : strip;
import yshd.help_resources : argumentRepr = resourcePathRepr;
import yshd.state : Memory;
import yshd.value : UsageError;

// A negative offset counts back from the current command. Values outside the
// history only affect the direction and intersection of the requested range.
private long historyIndex(string word, long current) {
    auto digits = strip(word, " \t\r\n\v\f");
    bool negative = digits.length && digits[0] == '-';
    if (negative || (digits.length && digits[0] == '+')) digits = digits[1 .. $];
    if (!digits.length) throw new UsageError("fc: got invalid argument " ~ argumentRepr(word));
    long number;
    foreach (digit; digits) {
        if (!isDigit(digit)) throw new UsageError("fc: got invalid argument " ~ argumentRepr(word));
        if (number <= current) number = number * 10 + (digit - '0');
    }
    return negative && number ? current - number : number;
}

// builtin/readline_osh.py:Fc implements listing only. The documented negative
// FIRST operand is a position, even without a preceding "--".
int runFc(string[] words, Memory mem) {
    bool list, omitNumbers, reverse;
    size_t index;
    while (index < words.length) {
        auto word = words[index];
        if (word.length < 2 || word[0] != '-' || isDigit(word[1])) break;
        ++index;
        if (word == "--") break;
        foreach (position, flag; word[1 .. $]) {
            switch (flag) {
            case 'l': list = true; break;
            case 'n': omitNumbers = true; break;
            case 'r': reverse = true; break;
            case 'e':
                // Consume an attached or separate editor name without running it.
                if (position + 2 == word.length) {
                    if (index == words.length) throw new UsageError("fc: expected argument to '-e'");
                    ++index;
                }
                break;
            default: throw new UsageError("fc: doesn't accept flag -" ~ flag);
            }
            if (flag == 'e') break;
        }
    }
    auto entries = mem.history.editorEntries();
    const current = cast(long)entries.length;
    const first = index < words.length ? historyIndex(words[index++], current) : max(1L, current - 16);
    const last = index < words.length ? historyIndex(words[index++], current) : current - 1;
    if (index < words.length && mem.options.get("strict_arg_parse"))
        throw new UsageError("fc: got too many arguments");
    if (!list) throw new UsageError("fc: command editing isn't yet implemented");

    // Only visit existing entries. In particular, never print a missing item
    // for index zero or list the fc command itself on an empty history.
    const lower = max(1L, min(first, last));
    const upper = min(current - 1, max(first, last));
    if (lower > upper) return 0;
    foreach (offset; 0L .. upper - lower + 1) {
        const number = reverse || first > last ? upper - offset : lower + offset;
        if (!omitNumbers) mem.outputFile.write(number);
        mem.outputFile.writeln("\t ", entries[cast(size_t)number - 1]);
    }
    return 0;
}

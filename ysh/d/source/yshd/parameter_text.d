module yshd.parameter_text;

import std.bigint : BigInt;
import std.conv : to;
import std.format : format;
import yshd.io_ysh : utf8ScalarLength;
import yshd.source_report : formatSourcePrefix;
import yshd.state : Memory;
import yshd.value : FatalRuntimeError;

// Escape HTML text and quoted attributes once, without interpreting the
// input as shell source or assuming that existing ampersands start entities.
package string escapeHtmlParameter(string value) {
    import std.array : appender;
    auto result = appender!string();
    foreach (char ch; value) {
        switch (ch) {
        case '&': result.put("&amp;"); break;
        case '<': result.put("&lt;"); break;
        case '>': result.put("&gt;"); break;
        case '"': result.put("&quot;"); break;
        case '\'': result.put("&#39;"); break;
        default: result.put(ch); break;
        }
    }
    return result.data;
}

// Length and slicing count Unicode scalars. Keep the original bytes, including
// malformed bytes in parts of a string that the operation never examines.
private class InvalidCharacter : FatalRuntimeError {
    this(string message) { super(message); }
}

private size_t sequenceWidth(ubyte first) {
    if (first < 0x80) return 1;
    if ((first & 0xe0) == 0xc0) return 2;
    if ((first & 0xf0) == 0xe0) return 3;
    if ((first & 0xf8) == 0xf0) return 4;
    return 0;
}

// Classify only failures from the common decoder, using data_lang/utf8.h's
// order of checks and the original byte offset for diagnostics.
private string invalidSequence(string bytes) {
    const first = cast(ubyte)bytes[0];
    const width = sequenceWidth(first);
    if (!width) return "Bad encoding";
    foreach (i; 1 .. width) {
        if (i >= bytes.length || !bytes[i]) return "Truncated bytes";
        if ((bytes[i] & 0xc0) != 0x80) return "Bad encoding";
    }
    if (first == 0xed) return "Surrogate range";
    if (first >= 0xf4) return "Integer too large";
    return "Overlong";
}

private size_t nextCharacter(string value, size_t offset) {
    const width = utf8ScalarLength(value, offset);
    if (!width) throw new InvalidCharacter(format("UTF-8 decode: %s at offset %s in string of %s bytes",
        invalidSequence(value[offset .. $]), offset, value.length));
    return offset + width;
}

package string parameterLength(string value, string name, Memory mem) {
    size_t count;
    try {
        for (size_t offset; offset < value.length; ++count) offset = nextCharacter(value, offset);
    } catch (InvalidCharacter error) {
        if (mem.options.get("strict_word_eval")) {
            error.locate(name, 0, name.length);
            throw error;
        }
        mem.diagnostic(formatSourcePrefix(mem.sourcePosition(name, 0)) ~ "warning: " ~ error.msg);
        return "-1";
    }
    return to!string(count);
}

private size_t sliceBoundary(string value, size_t start, BigInt count) {
    if (count >= 0) {
        const limit = count >= value.length ? value.length : to!size_t(count);
        for (size_t i; i < limit && start < value.length; ++i) start = nextCharacter(value, start);
        return start;
    }
    // A negative length is an end position relative to the end of the
    // string. PreviousUtf8Char checks the width while scanning backwards.
    enum invalidStart = "Invalid start of UTF-8 sequence";
    if (-count > value.length) throw new InvalidCharacter(invalidStart);
    auto offset = value.length;
    foreach (_; 0 .. to!size_t(-count)) {
        const end = offset;
        while (offset && (value[offset - 1] & 0xc0) == 0x80) --offset;
        if (!offset) throw new InvalidCharacter(invalidStart);
        --offset;
        if (sequenceWidth(cast(ubyte)value[offset]) != end - offset)
            throw new InvalidCharacter(invalidStart);
    }
    return offset;
}

package string sliceParameterText(string value, BigInt begin, BigInt count, bool hasLength, Memory mem) {
    try {
        const start = sliceBoundary(value, 0, begin);
        const end = hasLength ? sliceBoundary(value, start, count) : value.length;
        return end > start ? value[start .. end] : "";
    } catch (InvalidCharacter error) {
        if (mem.options.get("strict_word_eval")) throw error;
        mem.diagnostic("[??? no location ???] warning: " ~ error.msg);
        return "";
    }
}

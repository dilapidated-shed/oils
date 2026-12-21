module yshd.command_spans;

// Syntax-only observations. Every offset belongs to the input of one
// parser pass. Only the editor knows whether a suffix was supplied for it.
import std.string : stripLeft, stripRight, startsWith;
import yshd.func_proc : FunctionParameter;

package struct FieldSpan {
    string kind;
    size_t label, start, end;
    string name;
    CallSite site;
    bool literal;
    string word;
}

package struct Declaration {
    size_t end;
    bool command;
    string name;
    FunctionParameter[] parameters;
    string rest;
    bool shadow;
}

package final class CallSite {
    string name;
    bool command;
    size_t start, end;
    size_t opening = size_t.max;
    size_t insertion, wordsEnd;
    bool needComma, hasNamedSpread, deferred, uncertainFlags, namedOnly;
    FieldSpan[] fields;

    void add(string kind, size_t label, size_t start, size_t end, string key = null) {
        fields ~= FieldSpan(kind, label, start, end, key, this);
        if (end > this.end) this.end = end;
    }
}

package final class CommandSpans {
    string source;
    CallSite[] sites;
    Declaration[] declarations;
    struct Statement { size_t start, end; }
    Statement[] statements;

    this(string source) { this.source = source; }

    // The redirect parser masks text in a separate, equal-length copy.
    // Never locate a token by searching for its spelling.
    private struct Mask { string bytes; size_t origin; }
    private Mask[] masks;

    size_t offset(string part) const {
        if (part.ptr >= source.ptr && part.ptr + part.length <= source.ptr + source.length)
            return cast(size_t)(part.ptr - source.ptr);
        foreach_reverse (mask; masks)
            if (part.ptr >= mask.bytes.ptr && part.ptr + part.length <= mask.bytes.ptr + mask.bytes.length)
                return mask.origin + cast(size_t)(part.ptr - mask.bytes.ptr);
        return size_t.max;
    }

    void mask(string bytes, string original) {
        const at = offset(original);
        if (at != size_t.max && bytes.length == original.length) masks ~= Mask(bytes, at);
    }

    void statement(string input, size_t begin, size_t end) {
        if (input !is source) return;
        end = begin + input[begin .. end].stripRight.length;
        // Only trim a comment after a complete parser-owned site. A
        // literal '#' inside the last word stays part of that word.
        size_t last = begin;
        foreach_reverse (site; sites) {
            if (site.start < begin) break;
            if (site.end > last && site.end <= end) last = site.end;
        }
        if (last > begin && input[last .. end].stripLeft.startsWith("#")) end = last;
        statements ~= Statement(begin, end);
    }

    void shadow(string input, size_t end, string name) {
        if (input is source)
            declarations ~= Declaration(end, false, name, null, null, true);
    }

    void declare(string input, size_t end, bool command, string name,
            FunctionParameter[] parameters, string rest) {
        if (input is source) declarations ~= Declaration(end, command, name, parameters, rest);
    }

    CallSite command(size_t start) {
        auto site = new CallSite;
        site.start = start;
        site.command = true;
        sites ~= site;
        return site;
    }

    CallSite arguments(size_t base, size_t open, size_t head, size_t headEnd, string name) {
        if (base == size_t.max) return null;
        if (head == size_t.max) {
            // A typed command packet belongs to the command's existing
            // words. Some other productions (e.g. return) also use ().
            foreach_reverse (site; sites)
                if (site.command && site.opening == base + open) return site;
            return null;
        }
        auto site = new CallSite;
        site.start = base + head;
        site.name = name;
        site.opening = base + open;
        site.add("callee", site.start, site.start, base + headEnd);
        sites ~= site;
        return site;
    }
}

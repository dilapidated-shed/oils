module yshd.debug_frame;

import std.array : appender;
import std.format : format;
import std.string : endsWith;

import yshd.state : Memory, SourcePosition;

struct DebugSite {
    SourcePosition position;
    // Only proc and source entries contribute to the retained shell arrays.
    string shellName;
    string definitionLabel;
    bool sourceFrame;
}

final class DebugFrame {
    private SourcePosition position;

    this(SourcePosition position) { this.position = position; }

    string render() const {
        auto text = appender!string;
        text.put(format("%s:%s\n    %s", position.label, position.line, position.lineText));
        if (!position.lineText.endsWith("\n")) text.put('\n');
        text.put("    ");
        foreach (ch; position.lineText[0 .. position.column])
            text.put(ch == '\t' ? '\t' : ' ');
        text.put('^');
        foreach (unused; 1 .. position.length) text.put('~');
        text.put('\n');
        return text.data;
    }
}

struct DebugScope {
    private Memory mem;
    @disable this(this);

    this(Memory mem, SourcePosition position, string shellName = null, string definitionLabel = null,
            bool sourceFrame = false) {
        if (!position.lineText.length) return;
        this.mem = mem;
        mem.debugStack ~= DebugSite(position, shellName, definitionLabel, sourceFrame);
    }

    ~this() {
        if (mem !is null) --mem.debugStack.length;
    }
}

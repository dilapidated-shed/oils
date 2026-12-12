module yshd.source_report;

import std.conv : to;
import std.string : indexOf;
import yshd.io_ysh : encodeJ8String;
import yshd.state : Memory, SourcePosition;
import yshd.trace : canOmitJ8Quotes;
import yshd.value : YshError;

/// The source label is verbatim for synthetic sources and escaped for files.
string formatSourcePrefix(const SourcePosition position) {
    string label = position.label;
    if (position.pathLabel && !canOmitJ8Quotes(label)) label = encodeJ8String(label);
    return label ~ ":" ~ to!string(position.line) ~ ": ";
}

string formatSourceExcerpt(const SourcePosition position) {
    string line = position.lineText;
    while (line.length && " \t\v\f\r\n".indexOf(line[$ - 1]) >= 0) line = line[0 .. $ - 1];
    string result = "  " ~ line ~ "\n  ";
    foreach (ch; position.lineText[0 .. position.column]) result ~= ch == '\t' ? '\t' : ' ';
    result ~= '^';
    foreach (_; 1 .. position.length) result ~= '~';
    return result ~ "\n";
}

string formatSourceDiagnostic(const SourcePosition position, string message) {
    return formatSourceExcerpt(position) ~ formatSourcePrefix(position) ~ message;
}

void reportSourceError(Memory mem, YshError error, string prefix = "") {
    const span = error.sourceSpan;
    if (span.source is null) {
        mem.diagnostic("ysh-d: " ~ prefix ~ error.msg);
        return;
    }
    auto position = mem.sourcePosition(span.source, span.offset, span.length);
    // A nested lexer only knows the offset within its own input. Report
    // invisible characters against the original line shown in the excerpt.
    auto suffix = span.showByteColumn ? " (at byte " ~ to!string(position.column) ~ " of this line)" : "";
    mem.diagnostic(formatSourceDiagnostic(position, prefix ~ error.msg ~ suffix));
}

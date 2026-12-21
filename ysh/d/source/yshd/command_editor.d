module yshd.command_editor;

import std.algorithm : canFind;
import std.conv : to;
import std.stdio : File;
import std.string : endsWith, replace, startsWith, strip, toLower;
import std.utf : validate;

import yshd.command_spans : CallSite, FieldSpan;
import yshd.edit_model : EditModel, Interface;

private enum none = size_t.max;

private struct Focus {
    EditModel model;
    size_t cursor;
    size_t index = none;

    @property FieldSpan field() {
        return index == none ? FieldSpan("gap", cursor, cursor, cursor) : model.fields[index];
    }

    void select(size_t i) {
        index = i;
        cursor = field.start;
    }

    void locate() {
        index = none;
        if (model.trace is null) return;
        CallSite owner;
        foreach (site; model.trace.sites) {
            if (site.start > cursor) continue;
            if (site.end < cursor && model.text[site.end .. cursor].strip(" \t").length) continue;
            if (site.end == cursor && cursor != model.text.length && !site.command) continue;
            if (owner is null || (site.start >= owner.start && site.end <= owner.end)) owner = site;
        }
        if (owner is null) return;
        foreach (i, f; model.fields) {
            if (f.site !is owner || cursor < f.label) continue;
            index = i;
            if (cursor < f.end) break;
        }
    }
}

/// The editor takes source and semantic actions only. There is no shell
/// Memory, command lookup, registered completion or evaluation path.
final class CommandEditor {
    private Focus focus;
    private Focus[] history;
    private string refusal;
    private string info;

    this(string source, size_t cursor) {
        source.validate();
        if (cursor > source.length || (cursor < source.length && (source[cursor] & 0xc0) == 0x80))
            throw new Exception("cursor must be a UTF-8 byte boundary");
        focus = Focus(new EditModel(source), cursor);
        focus.locate();
    }

    private void accept(Focus next) {
        history ~= focus;
        focus = next;
    }

    private void named(string key) {
        auto site = focus.field.site;
        if (!key.length || site is null) { refusal = "Select a call and supply a name."; return; }
        size_t match = none;
        foreach (i, f; focus.model.fields) if (f.site is site && f.name == key && f.kind != "prefix") {
            if (match != none) { refusal = "More than one value has this name. Navigate to one."; return; }
            match = i;
        }
        if (match != none) { focus.select(match); return; }
        auto spec = focus.model.describe(site);
        if (site.hasNamedSpread || site.uncertainFlags) {
            refusal = "Expansion could already supply that name.";
            return;
        }
        if (!spec.known || (!spec.names.canFind(key) && !spec.rest.length)) {
            refusal = "No declaration for that named argument.";
            return;
        }
        auto current = focus.field;
        bool completing = current.kind == "prefix";
        if (completing && !key.startsWith(current.name)) { refusal = "Name does not match this prefix."; return; }
        if (focus.model.missing && !completing) { refusal = "Fill the existing hole first."; return; }
        auto text = focus.model.text;
        auto pos = site.insertion;
        bool packet = site.opening != none;
        // Insert after all written operands but before a typed block argument.
        // Preserve comments, trailing commas, spreads and evaluation order.
        auto before = text[0 .. completing ? current.start : pos];
        auto after = text[pos .. $];
        if (!packet) before ~= " (";
        else if (!completing && site.needComma) before ~= ", ";
        else if (before.endsWith(",") || before.endsWith(";")) before ~= " ";
        before ~= key ~ " ↦ ";
        if (!packet) after = ")" ~ after;
        auto model = new EditModel(before ~ after);
        foreach (i, f; model.fields) {
            if (f.site.start != site.start || f.kind != "named" || f.name != key ||
                    f.start != before.length || f.end != before.length) continue;
            auto next = Focus(model, before.length, i);
            accept(next);
            return;
        }
        refusal = "That insertion does not form a single named field here.";
    }

    private void change(string value, bool appendWord = false) {
        auto f = focus.field;
        if (f.site is null || !value.length) { refusal = "Select a field and supply a value."; return; }
        auto text = focus.model.text;
        if (appendWord) {
            if (!f.site.command || f.site.wordsEnd <= f.site.start) {
                refusal = "Select a command with an existing name.";
                return;
            }
            auto at = f.site.wordsEnd;
            f = FieldSpan("word", at, at, at, null, f.site);
        }
        string left = text[0 .. f.start];
        if (appendWord || (f.kind == "option" && f.start == f.end)) left ~= " ";
        auto model = new EditModel(left ~ value ~ text[f.end .. $]);
        foreach (i, other; model.fields) {
            if (other.start == left.length && other.end == left.length + value.length &&
                    other.kind == (f.kind == "slot" ? "positional" : f.kind) &&
                    other.name == f.name && other.site.start == f.site.start) {
                accept(Focus(model, other.end, i));
                return;
            }
        }
        refusal = "Replacement must parse as one field in the same position.";
    }

    private string explain(Interface spec, string question, bool whole = false) {
        auto f = focus.field;
        if (focus.model.trace is null) return focus.model.diagnostic;
        if (f.site is null) return "Move to a command or a call with next or prev.";
        string answer = spec.known ? spec.purpose : "No declaration here for this call.";
        if (!whole && f.name.length) {
            answer ~= " " ~ f.name ~ " — ";
            if (auto detail = f.name in spec.details) answer ~= *detail;
            else answer ~= "No declared description.";
        }
        if (!whole && f.start == f.end)
            answer ~= f.kind == "parameter" ? " Choose a name with named." : " Supply a value with replace.";
        if (focus.model.suffix.length) answer ~= " Unclosed input needs " ~ focus.model.suffix;
        auto q = question.toLower();
        if (q.canFind("fail") || q.canFind("error"))
            answer ~= " No execution result is available.";
        else if (q.canFind("example") && spec.example.length) return spec.example;
        else if (spec.example.length && f.site.name == "write" && q.length &&
                (q.canFind("separat") || q.canFind("comma") || q.canFind("join")))
            return "Choose named:sep and supply a string with replace:', '. " ~ spec.example;
        else if (spec.example.length && f.site.name == "write" && q.canFind("newline"))
            return "To omit the final newline choose named:n and supply replace:true.";
        else if (whole && spec.known) {
            foreach (name; spec.names) answer ~= " " ~ name ~ " — " ~ spec.details[name];
            if (spec.rest.length) answer ~= " Additional names go into " ~ spec.rest ~ ".";
        }
        else if (spec.known) {
            auto available = spec.available(f.site, f.kind == "prefix" ? f.name : "");
            if (available == "unknown") answer ~= " Expansion makes the supplied names uncertain.";
            else if (available.length) answer ~= " Available names include " ~ available ~ ".";
            else answer ~= " No unused named parameters.";
        }
        return answer;
    }

    private void apply(string action) {
        auto m = focus.model;
        auto f = focus.field;
        refusal = info = null;
        if (action == "show") return;
        if (action == "undo") {
            if (!history.length) { refusal = "Nothing to undo."; return; }
            focus = history[$ - 1];
            history.length--;
        } else if (action == "options") info = m.describe(f.site).available(f.site,
            f.kind == "prefix" ? f.name : "");
        else if (action == "examples") {
            info = m.describe(f.site).example;
            if (!info.length) info = "unknown";
        } else if (action == "ask-tool") info = explain(m.describe(f.site), "", true);
        else if (action == "ask" || action.startsWith("ask:"))
            info = explain(m.describe(f.site), action.length > 3 ? action[4 .. $] : "");
        else if (action == "start" || action == "end") {
            auto statement = m.boundary(focus.cursor);
            focus.cursor = action == "start" ? statement.start : statement.end;
            focus.locate();
        } else if (action == "next" || action == "prev") {
            bool forward = action == "next";
            if (focus.index == none) {
                if (forward) {
                    foreach (i, field; m.fields)
                        if (field.label >= focus.cursor) { focus.select(i); return; }
                } else foreach_reverse (i, field; m.fields)
                    if (field.end <= focus.cursor) { focus.select(i); return; }
            } else if (forward && focus.index + 1 < m.fields.length) focus.select(focus.index + 1);
            else if (!forward && focus.index > 0) focus.select(focus.index - 1);
        } else if (action == "close") {
            if (!m.suffix.length || m.missing) { refusal = "No verified suffix or a value is missing."; return; }
            auto closed = Focus(new EditModel(m.text ~ m.suffix), m.text.length + m.suffix.length);
            if (closed.model.trace is null || closed.model.incomplete) { refusal = "Still incomplete."; return; }
            closed.locate();
            accept(closed);
        } else if (action.startsWith("named:")) named(action[6 .. $]);
        else if (action.startsWith("word:")) change(action[5 .. $], true);
        else if (action.startsWith("replace:")) change(action[8 .. $]);
        else refusal = "Unknown action.";
    }

    private static string escape(string s) {
        return s.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r");
    }

    private static string visible(string s) {
        import std.array : appender;
        import std.format : format;
        auto result = appender!string();
        foreach (dchar c; s) {
            if (c < 32 || (c >= 127 && c <= 159)) result.put(format("\\x%02x", cast(uint)c));
            else result.put(c);
        }
        return result.data;
    }

    private void display(File output, string action) {
        import std.string : split;
        auto row = step(action == "source" ? "show" : action).split("\t");
        auto f = focus.field;
        auto text = focus.model.text;
        if (action == "source") output.writeln("\n", visible(text));
        else output.writeln("\n", visible(text[0 .. f.start]), "⟨", visible(text[f.start .. f.end]),
                "⟩", visible(text[f.end .. $]));
        output.write(row[0], "   byte ", focus.cursor, "   ", f.kind);
        if (f.site !is null && f.site.name.length) output.write(" in ", visible(f.site.name));
        if (f.name.length) output.write("   ", visible(f.name));
        output.writeln();
        if (row[8].length) output.writeln(visible(row[8]));
        else if (action == "options") output.writeln("No unused declared names.");
        output.write("edit> ");
        output.flush();
    }

    string step(string action) {
        action.validate();
        apply(action);
        auto f = focus.field;
        auto m = focus.model;
        auto status = refusal.length ? "refused" : m.trace is null ? "invalid" : m.incomplete ? "incomplete" : "ok";
        auto note = refusal.length ? refusal : info.length || action == "options" ? info : m.diagnostic;
        return status ~ "\t" ~ focus.cursor.to!string ~ "\t" ~ f.start.to!string ~ "\t" ~
            f.end.to!string ~ "\t" ~ f.kind ~ "\t" ~ escape(f.site is null ? null : f.site.name) ~
            "\t" ~ escape(f.name) ~ "\t" ~ escape(m.text) ~ "\t" ~ escape(note);
    }
}

int runEditor(string[] args, File input, File output, File errors) {
    import core.sys.posix.unistd : isatty;
    import std.string : chomp;
    bool interactive = isatty(input.fileno()) && isatty(output.fileno()) && args.length <= 2;
    if (!args.length && interactive) {
        output.write("Enter Grease source to edit. Nothing here executes it.\nsource> ");
        output.flush();
        auto line = input.readln();
        if (!line.length) return 0;
        args = [line.chomp(), "end"];
    }
    if (args.length < 2) {
        errors.writeln("usage: grease --edit SOURCE BYTE|end [ACTION ...]");
        return 2;
    }
    try {
        auto editor = new CommandEditor(args[0], args[1] == "end" ? args[0].length : args[1].to!size_t);
        if (args.length > 2) foreach (action; args[2 .. $]) output.writeln(editor.step(action));
        else if (interactive) {
            output.writeln("next   prev   start   end   options   named:NAME   replace:VALUE   word:WORD");
            output.writeln("ask   ask:QUESTION   ask-tool   examples   close   undo   source   quit");
            editor.display(output, "show");
            foreach (line; input.byLineCopy()) {
                if (line == "quit") break;
                editor.display(output, line.idup);
            }
            output.writeln();
        }
        else {
            output.writeln(editor.step("show"));
            output.flush();
            foreach (line; input.byLineCopy()) {
                if (line == "quit") break;
                output.writeln(editor.step(line.idup));
                output.flush();
            }
        }
        return 0;
    } catch (Exception e) {
        errors.writeln("edit: ", e.msg);
        return 2;
    }
}

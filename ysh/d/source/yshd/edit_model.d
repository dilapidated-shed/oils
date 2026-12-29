module yshd.edit_model;

import std.algorithm : canFind, min, sort;
import std.string : join, startsWith, strip, stripRight;

import yshd.command_spans : CallSite, CommandSpans, FieldSpan, Declaration;
import yshd.lexer : Lexer, LexError, TokenKind, isPipelineOperator, HereDocumentPolicy;
import yshd.options : ShellOptions;
import yshd.program : CaptureBoundaries, parseProgram;
import yshd.state : ReturnMode;
import yshd.value : YshError;
import yshd.write_options : writeOptions;

package struct Interface {
    bool known;
    string[] names;
    string[string] details;
    string rest;
    string example;
    string purpose;

    void option(string name, string help) {
        names ~= name;
        details[name] = help;
    }

    string available(CallSite site, string prefix = "") {
        if (!known || site.hasNamedSpread || site.uncertainFlags) return "unknown";
        string[] result;
        outer: foreach (key; names) {
            if (!key.startsWith(prefix)) continue;
            foreach (field; site.fields) if (field.name == key && field.kind != "prefix") continue outer;
            result ~= key;
        }
        if (rest.length) result ~= "…" ~ rest;
        return result.join(" ");
    }
}

/// Each candidate gets a fresh parser. Never merge observations from a
/// rejected prefix with those from another attempt.
package final class EditModel {
    string text, suffix, diagnostic;
    CommandSpans trace;
    FieldSpan[] fields;
    bool incomplete, missing;
    private ShellOptions options;

    this(string source) {
        text = source;
        options = new ShellOptions(true);
        if (probe("", size_t.max)) {
            auto trimmed = text.stripRight(" \t");
            if (!trimmed.length || trimmed[$-1] == '\n' || trimmed[$-1] == ';') {
                auto site = trace.command(text.length);
                site.add("command", text.length, text.length, text.length);
                fields ~= site.fields;
            }
            return;
        }

        // Recovery only proposes closers reported by the lexer and at
        // most one empty value. A strict full parse has to confirm them.
        string quote;
        auto lexer = new Lexer(source, true, 0, true, options);
        size_t hole = size_t.max;
        TokenKind last;
        try {
            while (true) {
                auto token = lexer.next();
                if ((last == TokenKind.namedBind || last == TokenKind.equal) &&
                        (token.kind == TokenKind.eof || token.kind == TokenKind.rightParen ||
                         token.kind == TokenKind.rightBracket || token.kind == TokenKind.comma ||
                         token.kind == TokenKind.semicolon))
                    hole = token.offset;
                if (token.kind == TokenKind.eof) break;
                last = token.kind;
            }
        } catch (LexError error) {
            if (error.msg.startsWith("unterminated single-quoted")) quote = "'";
            else if (error.msg.startsWith("unterminated double-quoted")) quote = "\"";
            else if (lexer.unfinishedSubstitution < source.length) {
                // Quoted substitutions are a single token in the outer
                // scan. Ask the lexer for the inner boundaries separately.
                auto inner = new Lexer(source[lexer.unfinishedSubstitution .. $], true, 0, true, options);
                try {
                    while (true) {
                        auto token = inner.next();
                        if (token.kind == TokenKind.eof) break;
                        last = token.kind;
                    }
                } catch (LexError nested) { return; }
                if (last == TokenKind.equal || last == TokenKind.namedBind) hole = source.length;
                quote = inner.pendingClosers() ~ "\"";
            }
            else return;
        }
        auto close = quote ~ lexer.pendingClosers();
        if (close.length && probe(close, size_t.max)) return;
        if (hole != size_t.max && probe(close, hole)) return;
        if (isPipelineOperator(last) || last == TokenKind.andIf || last == TokenKind.orIf)
            probe(close, source.length, true);
        else if (last == TokenKind.name && close.length)
            probe(close, source.length, false, true);
    }

    private bool probe(string close, size_t hole, bool stage = false, bool prefix = false) {
        auto input = text;
        auto filler = prefix ? " ↦ null" : "null";
        if (hole != size_t.max) input = text[0 .. hole] ~ filler ~ text[hole .. $];
        input ~= close;
        auto candidate = new CommandSpans(input);
        auto captures = new CaptureBoundaries(input, options);
        captures.edits = candidate;
        try {
            parseProgram(input, ReturnMode.shell, options, null, false, false, false, null, null,
                HereDocumentPolicy.allow, captures);
        } catch (YshError error) {
            if (!diagnostic.length) diagnostic = error.msg;
            return false;
        }

        size_t physical(size_t at) {
            if (at > hole) at -= min(at - hole, filler.length);
            return min(at, text.length);
        }

        bool found = hole == size_t.max;
        foreach (site; candidate.sites) {
            foreach (ref field; site.fields) {
                if (prefix && field.kind == "named" && field.end == hole + filler.length &&
                        field.label + field.name.length == hole) {
                    found = true;
                    field.kind = "prefix";
                    field.start = field.label;
                } else if (field.start == hole && field.end == hole + filler.length &&
                        field.kind == (stage ? "command" : "named")) {
                    found = true;
                    if (stage) site.name = null;
                }
                field.label = physical(field.label);
                field.start = physical(field.start);
                field.end = physical(field.end);
            }
            site.start = physical(site.start);
            site.end = physical(site.end);
            if (site.opening != size_t.max) site.opening = physical(site.opening);
            site.wordsEnd = physical(site.wordsEnd);
            site.insertion = physical(site.insertion);
        }
        if (!found) return false;
        foreach (ref span; candidate.statements) {
            span.start = physical(span.start);
            span.end = physical(span.end);
        }
        foreach (ref decl; candidate.declarations) decl.end = physical(decl.end);
        diagnostic = null;
        trace = candidate;
        suffix = close;
        missing = hole != size_t.max;
        foreach (site; trace.sites) {
            if (isWrite(site)) flagFields(site);
            // A command ending inside f( or f(x, needs an insertion
            // point. Replacing the previous operand would lose source.
            if (suffix.length && site.opening != size_t.max && site.insertion == text.length &&
                    !site.needComma && !missing) {
                const pos = text.length;
                site.add(site.namedOnly || isWrite(site) ? "parameter" : "slot", pos, pos, pos);
            }
            if (suffix.length && isWrite(site) && site.fields.length) {
                // write accepts only names in this group. An unclosed,
                // bare name here cannot be a positional argument.
                auto last = &site.fields[$-1];
                if (last.kind == "positional" && last.end == text.length) {
                    auto raw = text[last.start .. last.end];
                    foreach (ref spec; writeOptions) if (spec.name.startsWith(raw)) {
                        last.name = raw;
                        last.kind = "prefix";
                        missing = true;
                        break;
                    }
                }
            }
            fields ~= site.fields;
        }
        // A value containing another call is selectable as a unit. NEXT
        // then descends into that call, even if both begin at one byte.
        fields.sort!((a,b) => a.label != b.label ? a.label < b.label : a.end > b.end);
        incomplete = missing || suffix.length != 0;
        return true;
    }

    private Declaration* declaration(CallSite site) {
        foreach_reverse (ref d; trace.declarations)
            if (d.end <= site.start && d.name == site.name) return &d;
        return null;
    }

    private bool isWrite(CallSite site) {
        return site.command && site.name == "write" && declaration(site) is null;
    }

    // A flag and its word form one logical field. The option terminator
    // and the first ordinary operand both end flag interpretation.
    private void flagFields(CallSite site) {
        FieldSpan[] result;
        bool flags = true;
        for (size_t i; i < site.fields.length; ++i) {
            auto field = site.fields[i];
            if (flags && field.kind == "word") {
                if (!field.literal) site.uncertainFlags = true;
                if (!field.literal || field.word == "--" || field.word.length < 2 || field.word[0] != '-') {
                    flags = false;
                    if (field.literal && field.word == "--") continue;
                } else foreach (ref option; writeOptions) if (option.flag == field.word) {
                    field.kind = option.takesWord ? "option" : "switch";
                    field.name = option.name;
                    if (option.takesWord) {
                        if (i + 1 < site.fields.length && site.fields[i+1].kind == "word") {
                            auto value = site.fields[++i];
                            field.start = value.start;
                            field.end = value.end;
                        } else {
                            missing = true;
                            field.start = field.end;
                        }
                    }
                    break;
                }
            }
            result ~= field;
        }
        site.fields = result;
    }

    Interface describe(CallSite site) {
        Interface result;
        if (site is null || !site.name.length) return result;
        result.known = true;
        if (auto decl = declaration(site)) {
            if (decl.shadow || decl.command != site.command) return Interface.init;
            result.purpose = (site.command ? "proc " : "func ") ~ site.name ~ " declared in this buffer.";
            foreach (param; decl.parameters)
                result.option(param.name, param.defaultSource.length ?
                    "Default expression is " ~ param.defaultSource ~ "." : "Required named parameter.");
            result.rest = decl.rest;
        } else if (isWrite(site) && !site.deferred) {
            foreach (ref spec; writeOptions) result.option(spec.name, spec.help);
            result.example = "write red blue (sep ↦ ', ')";
            result.purpose = "Write the operand words. Use sep between words and end after the last.";
        } else if (!site.command && (site.name == "toJson" || site.name == "toJson8")) {
            result.option("space", "Int indentation width. Zero gives compact output.");
            result.option("type_errors", "Bool. Fail on values that cannot be encoded.");
            result.example = "write -- $[" ~ site.name ~ "([1, 2], space ↦ 2)]";
            result.purpose = "Encode a value as " ~ (site.name == "toJson" ? "JSON." : "J8.");
        } else if (!site.command && site.name == "setVar") {
            result.option("global", "Bool. Set a global binding instead of a local binding.");
            result.purpose = "Set a variable by name.";
        } else result.known = false;
        return result;
    }

    CommandSpans.Statement boundary(size_t point) {
        if (trace !is null) foreach (span; trace.statements) {
            if (point >= span.start && point <= span.end) return span;
            if (point > span.end) {
                auto tail = text[span.end .. point].strip(" \t");
                if (!tail.length || (tail.startsWith("#") && !tail.canFind('\n'))) return span;
            }
        }
        return CommandSpans.Statement(point, point);
    }
}

module yshd.bind;

// builtin/readline_osh.py:Bind and pyext/line_input.c. Like the editor, use
// the host's GNU Readline. Never require it to start a batch shell.
import core.stdc.stdio : FILE;
import core.stdc.stdlib : free;
import core.sys.posix.dlfcn : dlsym;
import std.algorithm : clamp, sort;
import std.conv : to;
import std.stdio : File;
import std.string : fromStringz, indexOf, strip, stripRight, toStringz;

import yshd.state : Cell, Memory;
import yshd.terminal_editor : editingMemory, openReadline;
import yshd.value : UsageError, Value, ValueKind;

private alias Action = extern(C) int function(int, int);
private alias BindKey = extern(C) int function(const(char)*, Action);
private alias Translate = extern(C) int function(const(char)*, char*, int*);
private alias Named = extern(C) Action function(const(char)*);
private alias Sequences = extern(C) char** function(Action);
private alias Unbind = extern(C) int function(Action, void*);
private alias GetMap = extern(C) void* function();
private alias MapByName = extern(C) void* function(const(char)*);
private alias SetMap = extern(C) void function(void*);
private alias ListNames = extern(C) void function();
private alias FunctionNames = extern(C) const(char)** function();
private alias Dump = extern(C) void function(int);
private alias ReadFile = extern(C) int function(const(char)*);
private alias Parse = extern(C) int function(char*);
private alias Simple = extern(C) int function();
private alias Delete = extern(C) int function(int, int);
private alias Insert = extern(C) int function(const(char)*);

private void* library;

private T rl(T)(string name) {
    auto symbol = dlsym(library, ("rl_" ~ name).toStringz());
    if (!symbol) throw new UsageError("bind: GNU Readline lacks rl_" ~ name);
    return cast(T)symbol;
}

private bool haveReadline() {
    if (!library) library = openReadline();
    return library !is null;
}

private void initialize() {
    static bool initialized;
    if (initialized) return;
    if (!haveReadline()) throw new UsageError("bind: GNU Readline is unavailable");
    *rl!(const(char)**)("readline_name") = "oils";
    rl!Simple("initialize")();
    initialized = true;
}

// Enumerate the same functions as bind -l without initializing the terminal,
// reading inputrc or switching the current keymap. Only the vector belongs
// to the caller. Readline keeps ownership of the function names.
package string[] completionBindingNames(string prefix) {
    import std.string : startsWith;
    if (!haveReadline()) return null;
    rl!ListNames("initialize_funmap")();
    auto names = rl!FunctionNames("funmap_names")();
    if (!names) return null;
    scope (exit) free(names);
    string[] matching;
    for (size_t i; names[i]; ++i) {
        auto name = names[i].fromStringz();
        if (name.startsWith(prefix)) matching ~= name.idup;
    }
    return matching;
}

private struct Request {
    string flags;
    string keymap;
    char action = 0;
    string argument;
    string[] bindings;
    bool conflict;

    bool has(char flag) const { return flags.indexOf(flag) >= 0; }
}

private Request parseRequest(string[] words) {
    Request result;
    foreach (word; words) if (word.indexOf('\0') >= 0)
        throw new UsageError("bind: unexpected NUL byte");
    size_t index;
    while (index < words.length) {
        auto word = words[index];
        if (word == "--") { ++index; break; }
        if (word.length < 2 || word[0] != '-') break;
        ++index;
        foreach (i, flag; word[1 .. $]) {
            if ("lpsvPSVX".indexOf(flag) >= 0) { result.flags ~= flag; continue; }
            if ("mqurfx".indexOf(flag) < 0) throw new UsageError("bind: invalid flag -" ~ flag);
            auto argument = word[i + 2 .. $];
            if (!argument.length) {
                if (index == words.length) throw new UsageError("bind: expected argument to -" ~ flag);
                argument = words[index++];
            }
            if (flag == 'm') result.keymap = argument;
            else {
                if (result.action && result.action != flag) result.conflict = true;
                result.action = flag;
                result.argument = argument;
            }
            break;
        }
    }
    result.bindings = words[index .. $];
    return result;
}

private int query(string name, Action action, File output) {
    auto keys = rl!Sequences("invoking_keyseqs")(action);
    if (keys is null) {
        output.writeln(name, " is not bound to any keys.");
        return 1;
    }
    scope (exit) {
        for (size_t i; keys[i]; ++i) free(keys[i]);
        free(keys);
    }
    output.write(name, " can be invoked via ");
    for (size_t i; keys[i]; ++i) {
        if (i) output.write(keys[i + 1] ? ", " : ", and ");
        output.write('"', keys[i].fromStringz(), '"');
    }
    output.writeln(".");
    return 0;
}

private string keyBytes(string spelling) {
    auto buffer = new char[2 * spelling.length + 1];
    int count;
    if (rl!Translate("translate_keyseq")(spelling.toStringz(), buffer.ptr, &count) ||
            count <= 0 || count >= buffer.length)
        throw new Exception("invalid key sequence '" ~ spelling ~ "'");
    return buffer[0 .. count].idup;
}

// Readline owns the keymap and the C entrypoint. Keep Grease source in
// the interpreter, keyed by the actual bytes and map selected by Readline.
private struct CommandBinding {
    string spelling;
    string command;
}

struct ShellBindings {
    private CommandBinding[string][void*] commands;

    private void setCommand(string binding, void* keymap) {
        auto text = binding.strip();
        auto colon = text.indexOf(':');
        if (colon < 0) throw new Exception("missing colon separator");
        auto key = text[0 .. colon].stripRight();
        if (key.length <= 2 || key[0] != '"' || key[$ - 1] != '"')
            throw new Exception("expected a nonempty double-quoted key sequence");
        key = key[1 .. $ - 1];
        auto bytes = keyBytes(key);
        if (rl!BindKey("bind_keyseq")(key.toStringz(), &runKey) != 0)
            throw new Exception("cannot bind " ~ key);
        commands[keymap][bytes] = CommandBinding(key, text[colon + 1 .. $]);
    }

    private void remove(string key, void* keymap) {
        auto bytes = keyBytes(key);
        if (rl!BindKey("bind_keyseq")(key.toStringz(), null) != 0)
            throw new Exception("cannot unbind " ~ key);
        if (auto map = keymap in commands) (*map).remove(bytes);
    }

    private void show(void* keymap, File output) {
        import std.string : replace;
        auto map = keymap in commands;
        if (!map) return;
        foreach (key; (*map).keys.sort()) {
            auto binding = (*map)[key];
            auto text = binding.command.replace("\\", "\\\\").replace("\"", "\\\"");
            output.writeln("\"", binding.spelling, "\": \"", text, "\"");
        }
    }
}

private string parameter(Memory mem, string name, string fallback) {
    auto cell = mem.globalFrame.cells.get(name);
    if (!cell || cell.shellUndefined) return fallback;
    if (cell.value.kind == ValueKind.stringValue) return cell.value.stringValue;
    mem.diagnostic("bind: expected Str for " ~ name);
    return fallback;
}

private void runCommand(string command, Memory mem, ref string line, ref int point) {
    import yshd.program : executeProgram;
    void expose(string name, string value) {
        auto cell = new Cell(Value.str(value));
        cell.exported = true;
        mem.globalFrame.cells.set(name, cell);
    }
    scope (exit) {
        mem.globalFrame.cells.remove("READLINE_LINE");
        mem.globalFrame.cells.remove("READLINE_POINT");
    }
    expose("READLINE_LINE", line);
    expose("READLINE_POINT", to!string(point));
    executeProgram(mem.evalSource(command, "[ bind -x ]"), mem);
    auto updated = parameter(mem, "READLINE_LINE", line);
    if (updated.indexOf('\0') >= 0) throw new Exception("unexpected NUL byte in READLINE_LINE");
    line = updated;
    point = clamp(to!int(parameter(mem, "READLINE_POINT", to!string(point))), 0, cast(int)line.length);
}

private extern(C) int runKey(int count, int key) {
    auto mem = editingMemory();
    if (mem is null) return 1;
    // No exception may cross the Readline callback boundary.
    try {
        auto map = rl!GetMap("get_keymap")() in mem.bindings.commands;
        if (!map) return 1;
        auto keys = *rl!(char**)("executing_keyseq");
        auto length = *rl!(int*)("key_sequence_length");
        if (!keys || length <= 0) return 1;
        auto binding = keys[0 .. length].idup in *map;
        if (!binding) return 1;
        auto buffer = (*rl!(char**)("line_buffer")).fromStringz().idup;
        auto cursor = rl!(int*)("point");
        auto line = buffer;
        auto point = *cursor;
        auto redraw = rl!Simple("forced_update_display");
        rl!Simple("crlf")();
        scope (exit) redraw();
        runCommand(binding.command, mem, line, point);
        mem.outputFile.flush();
        if (line != buffer) {
            auto begin = rl!Simple("begin_undo_group");
            auto end = rl!Simple("end_undo_group");
            auto erase = rl!Delete("delete_text");
            auto insert = rl!Insert("insert_text");
            begin();
            erase(0, cast(int)buffer.length);
            *cursor = 0;
            insert(line.toStringz());
            end();
        }
        *cursor = point;
        return 0;
    } catch (Exception error) {
        mem.diagnostic("bind: " ~ error.msg);
        return 1;
    }
}

private void parseBinding(string text) {
    auto writable = (text ~ '\0').dup;
    if (rl!Parse("parse_and_bind")(writable.ptr)) throw new Exception("invalid binding: " ~ text);
}

package void selectEditingMode(string mode) {
    initialize();
    try { parseBinding("set editing-mode " ~ mode); }
    catch (Exception error) { throw new UsageError("set: " ~ error.msg); }
}

int runBind(string[] words, Memory mem) {
    auto request = parseRequest(words);
    if (request.conflict || (request.action && request.bindings.length)) {
        mem.diagnostic("bind: use only one of -q, -u, -r, -x, -f and no extra bindings");
        return 1;
    }
    initialize();
    auto current = rl!GetMap("get_keymap");
    auto selectMap = rl!SetMap("set_keymap");
    auto original = current();
    if (request.keymap !is null) {
        auto selected = rl!MapByName("get_keymap_by_name")(request.keymap.toStringz());
        if (!selected) { mem.diagnostic("bind: unknown keymap " ~ request.keymap); return 1; }
        selectMap(selected);
    }
    scope (exit) if (request.keymap !is null) selectMap(original);
    auto stream = rl!(FILE**)("outstream");
    auto previous = *stream;
    *stream = mem.outputFile.getFP();
    scope (exit) *stream = previous;
    try {
        if (request.has('l')) rl!ListNames("list_funmap_names")();
        foreach (flag; "pPsSvV") if (request.has(flag)) {
            string name = flag == 'p' || flag == 'P' ? "function_dumper" :
                          flag == 's' || flag == 'S' ? "macro_dumper" : "variable_dumper";
            rl!Dump(name)(flag >= 'a' ? 1 : 0);
        }
        auto arg = request.argument;
        switch (request.action) {
        case 'f':
            if (rl!ReadFile("read_init_file")(arg.toStringz())) throw new Exception("cannot read " ~ arg);
            break;
        case 'q', 'u':
            auto fn = rl!Named("named_function")(arg.toStringz());
            if (!fn) throw new Exception("unknown function name: " ~ arg);
            if (request.action == 'q') {
                if (query(arg, fn, mem.outputFile)) return 1;
            } else rl!Unbind("unbind_function_in_map")(fn, current());
            break;
        case 'x': mem.bindings.setCommand(arg, current()); break;
        case 'r': mem.bindings.remove(arg, current()); break;
        default: break;
        }
        if (request.has('X')) mem.bindings.show(current(), mem.outputFile);
        foreach (binding; request.bindings) parseBinding(binding);
    } catch (UsageError error) { throw error; }
    catch (Exception error) {
        mem.diagnostic("bind: " ~ error.msg);
        return 1;
    }
    return 0;
}

unittest {
    import std.exception : assertThrown;
    auto request = parseRequest(["-m", "vi", "-Xx", "\"\\C-j\": echo input"]);
    assert(request.has('X') && request.keymap == "vi" && request.action == 'x');
    assert(parseRequest(["-u", "copy", "-q", "paste"]).conflict);
    assertThrown!UsageError(parseRequest(["-x"]));
    assertThrown!UsageError(parseRequest(["-r", "bad\0bytes"]));
    auto mem = new Memory(File.tmpfile(), File.tmpfile());
    string line = "abc";
    int cursor = 1;
    runCommand(`READLINE_LINE="${READLINE_LINE} def"; READLINE_POINT=99`, mem, line, cursor);
    assert(line == "abc def" && cursor == 7);
    assert(mem.getCell("READLINE_LINE") is null && mem.getCell("READLINE_POINT") is null);
    assertThrown!Exception(runCommand("READLINE_POINT=oops", mem, line, cursor));
    assert(mem.getCell("READLINE_LINE") is null && mem.getCell("READLINE_POINT") is null);
}

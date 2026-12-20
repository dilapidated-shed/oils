module yshd.history;

import core.stdc.errno : errno, ENOENT;
import core.stdc.stdlib : free;
import core.sys.posix.stdlib : mkstemp, realpath;
import core.sys.posix.sys.stat : lstat, stat_t;
import core.sys.posix.unistd : close, fsync, unlink;
import std.ascii : isAlpha, isDigit;
import std.conv : ConvException, to;
import std.exception : ErrnoException;
import std.file : FileException, isFile, read, rename;
import std.path : buildPath, dirName;
import std.stdio : File, StdioException;
import std.string : fromStringz, indexOf, split, startsWith, toStringz;

import yshd.value : UsageError;
import yshd.help_resources : historyEntryRepr = resourcePathRepr;
import yshd.options : ShellOptions;
import yshd.program : HistoryWordSelections, selectHistoryWords;

struct HistoryExpansion {
    string line;
    string error;
    bool changed;
}

final class CommandHistory {
    private string[] entries;
    private string previousInput;

    // Entries are append-only within a storage slice. Clear and delete can
    // replace the slice, which lets an editor decide when to resynchronize.
    const(string)[] editorEntries() const { return entries; }

    void record(string line) {
        auto length = line.length;
        while (length && " \t\r\n\v\f".indexOf(line[length - 1]) >= 0) --length;
        if (!length || line == previousInput) return;
        previousInput = line;
        entries ~= line[0 .. length];
    }

    // History syntax operates on a physical input line before shell parsing.
    // Inserted text is copied into the result without scanning it again.
    HistoryExpansion expand(string line, ShellOptions options) const {
        if (!entries.length || line.indexOf('!') < 0) return HistoryExpansion(line);
        string expanded;
        size_t copiedThrough;
        size_t cursor;
        HistoryWordSelections selections;
        bool selectedWords;
        while (cursor < line.length) {
            const start = cursor;
            const marker = line[cursor++];
            if (marker == '#' || marker == '\0') break;
            if (marker == '\\' && cursor < line.length) { ++cursor; continue; }
            if (marker == '\'') {
                while (cursor < line.length && line[cursor] != '\0' && line[cursor] != '\'') ++cursor;
                if (cursor < line.length && line[cursor] == '\'') ++cursor;
                continue;
            }
            if (marker != '!' || cursor == line.length) continue;

            string replacement;
            size_t end = cursor;
            if (line[cursor] == '!') {
                replacement = entries[$ - 1];
                ++end;
            } else if ("^$*".indexOf(line[cursor]) >= 0) {
                auto previous = entries[$ - 1];
                if (!selectedWords) {
                    selections = selectHistoryWords(previous, options);
                    selectedWords = true;
                }
                string missing;
                switch (line[cursor]) {
                case '^': replacement = selections.firstArgument; missing = "No first word in "; break;
                case '$': replacement = selections.lastWord; missing = "No last word in "; break;
                case '*': replacement = selections.arguments; missing = "Couldn't find words in "; break;
                default: assert(0);
                }
                if (replacement is null) return HistoryExpansion(line, missing ~ historyEntryRepr(previous));
                ++end;
            } else {
                const digits = cursor + (line[cursor] == '-');
                end = digits;
                while (end < line.length && isDigit(line[end])) ++end;
                if (end > digits) {
                    replacement = numberedEntry(line[cursor .. end]);
                    if (replacement is null) return HistoryExpansion(line, line[start .. end] ~ ": not found");
                } else {
                    const substring = line[cursor] == '?';
                    const name = cursor + substring;
                    if (name == line.length || !searchInitial(line[name])) continue;
                    end = name + 1;
                    while (end < line.length && (searchInitial(line[end]) || isDigit(line[end]))) ++end;
                    if (end == name + 1 || end == line.length || " \t\r\n".indexOf(line[end]) < 0) continue;
                    replacement = searchedEntry(line[name .. end], substring);
                    if (replacement is null)
                        return HistoryExpansion(line, "'" ~ line[start .. end] ~ "' found no results");
                }
            }
            expanded ~= line[copiedThrough .. start] ~ replacement;
            cursor = copiedThrough = end;
        }
        if (!copiedThrough) return HistoryExpansion(line);
        return HistoryExpansion(expanded ~ line[copiedThrough .. $], null, true);
    }

    private string numberedEntry(string digits) const {
        long number;
        try { number = to!long(digits); }
        catch (ConvException) { return null; }
        if (number < 0) number += cast(long)entries.length + 1;
        if (number <= 0 || cast(ulong)number > entries.length) return null;
        return entries[cast(size_t)number - 1];
    }

    private static bool searchInitial(char character) {
        return isAlpha(character) || "_/.".indexOf(character) >= 0;
    }

    private string searchedEntry(string text, bool substring) const {
        // osh/history.py searches newest first, stopping before entry one.
        foreach_reverse (entry; entries[1 .. $]) {
            if (substring ? entry.indexOf(text) >= 0 : entry.startsWith(text)) return entry;
        }
        return null;
    }

    // Resolve existing symlinks so replacing the file preserves the link.
    // Only regular files are candidates for atomic replacement.
    private static string historyFile(string path, bool create) {
        if (path.indexOf('\0') >= 0) throw new FileException(path, "history path contains NUL");
        auto resolved = realpath(path.toStringz(), null);
        if (resolved !is null) {
            scope (exit) free(resolved);
            auto target = resolved.fromStringz().idup;
            if (target != "/dev/null" && !isFile(target))
                throw new FileException(path, "history requires a regular file");
            return target;
        }
        const error = errno;
        if (!create || error != ENOENT) throw new FileException(path, error);
        stat_t link;
        if (lstat(path.toStringz(), &link) == 0 || errno != ENOENT)
            throw new FileException(path, error);
        return path;
    }

    private void loadFile(string path) {
        auto input = cast(string)read(historyFile(path, false));
        foreach (entry; input.split('\n')) if (entry.length) entries ~= entry;
    }

    private void saveFile(string path) {
        auto target = historyFile(path, true);
        if (target == "/dev/null") return;

        auto temporary = (buildPath(dirName(target), ".grease-history.XXXXXX") ~ '\0').dup;
        auto descriptor = mkstemp(temporary.ptr);
        if (descriptor < 0) throw new FileException(path, errno);
        scope (failure) unlink(temporary.ptr);
        File file;
        try { file.fdopen(descriptor, "wb"); }
        catch (ErrnoException error) { close(descriptor); throw error; }
        foreach (entry; entries) {
            file.rawWrite(entry);
            file.rawWrite("\n");
        }
        file.flush();
        if (fsync(descriptor) < 0) throw new FileException(path, errno);
        file.close();
        rename(temporary[0 .. $ - 1], target);
    }

    private int transfer(string path, bool saving, File errors = File.init) {
        if (!path.length) return 1;
        string diagnostic;
        try {
            if (saving) saveFile(path);
            else loadFile(path);
            return 0;
        } catch (FileException error) { diagnostic = error.msg; }
        catch (ErrnoException error) { diagnostic = error.msg; }
        catch (StdioException error) { diagnostic = error.msg; }
        if (errors.isOpen) errors.writeln("history: ", diagnostic);
        return 1;
    }

    void load(string path) { transfer(path, false); }
    void save(string path) { transfer(path, true); }

    int run(string[] arguments, string path, File output, File errors) {
        bool clear, saveEntries, readEntries, deleteEntry;
        long deletion;
        size_t index;
        while (index < arguments.length && arguments[index].length > 1 && arguments[index][0] == '-') {
            auto flags = arguments[index++];
            if (flags == "--") break;
            foreach (position, flag; flags[1 .. $]) {
                switch (flag) {
                case 'c': clear = true; break;
                case 'a': saveEntries = true; break;
                case 'r': readEntries = true; break;
                case 'd':
                    auto operand = flags[position + 2 .. $];
                    if (!operand.length) {
                        if (index == arguments.length) throw new UsageError("history: -d needs an item number");
                        operand = arguments[index++];
                    }
                    deletion = historyNumber(operand);
                    deleteEntry = true;
                    break;
                default: throw new UsageError("history: invalid flag -" ~ flag);
                }
                if (flag == 'd') break;
            }
        }
        if (clear) { entries = null; return 0; }
        if (saveEntries || readEntries) return transfer(path, saveEntries, errors);
        if (deleteEntry) {
            if (deletion <= 0 || cast(ulong)deletion > entries.length)
                throw new UsageError("history: couldn't find item " ~ to!string(deletion));
            auto item = cast(size_t)deletion - 1;
            entries = entries[0 .. item] ~ entries[item + 1 .. $];
            return 0;
        }

        const remaining = arguments.length - index;
        if (remaining > 1) throw new UsageError("history: expected at most one count");
        size_t start;
        if (remaining) {
            auto count = historyNumber(arguments[index]);
            if (count <= 0) return 0;
            if (cast(ulong)count < entries.length) start = entries.length - cast(size_t)count;
        }
        foreach (number, entry; entries[start .. $]) output.writefln("%5s  %s", start + number + 1, entry);
        return 0;
    }
}

private long historyNumber(string argument) {
    try { return to!long(argument); }
    catch (ConvException) { throw new UsageError("history: expected an integer, got " ~ argument); }
}

// frontend/lexer_def.py:HISTORY_DEF protects single quotes and escapes.
// The pre-lexer still expands history operators inside double quotes.
unittest {
    auto history = new CommandHistory();
    history.record("echo 33\n");
    foreach (ysh; [false, true]) {
        auto options = new ShellOptions(ysh);
        auto expanded = history.expand(`echo "!!" '!!' \!\! # !!`, options);
        assert(expanded.changed && !expanded.error.length);
        assert(expanded.line == `echo "echo 33" '!!' \!\! # !!`);
    }
}

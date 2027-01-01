module yshd.assignment_builtins;

import yshd.state : Cell, Memory, SourcePosition;
import yshd.value : Value, ValueKind, FatalRuntimeError, UsageError, YshError;
import std.string : indexOf;

private bool identifier(string name) {
    if (!name.length || name[0] >= '0' && name[0] <= '9') return false;
    foreach (ch; name) if (!(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' ||
            ch >= '0' && ch <= '9' || ch == '_')) return false;
    return true;
}

package Value declarationString(Cell cell, string text, bool append) {
    if (append && cell !is null && !cell.shellUndefined) {
        if (cell.value.kind != ValueKind.stringValue)
            throw new FatalRuntimeError("Can't append a string to a shell array");
        text = cell.value.stringValue ~ text;
    }
    return Value.str(text);
}

package ValueKind readonlyArrayKind(string[] words) {
    ValueKind kind;
    foreach (word; words) {
        if (word.length < 2 || word[0] != '-' || word == "--") break;
        foreach (flag; word[1 .. $]) {
            if (flag == 'A') kind = ValueKind.bashAssocValue;
            else if (flag == 'a') return ValueKind.bashArrayValue;
        }
    }
    return kind;
}

int runAssignmentBuiltin(string command, string[] words, Memory mem,
        Value[size_t] arrayValues = null, size_t firstWord = 0, SourcePosition[size_t] unsetPositions = null) {
    if (command == "export" && mem.options.get("no_exported")) {
        mem.errorFile.writeln("YSH doesn't have export; use setglobal ENV"); return 1;
    }
    if (command == "readonly" && mem.options.get("no_osh_builtins"))
        throw new FatalRuntimeError("The readonly builtin isn't part of YSH (no_osh_builtins)");
    bool unexport, listing, functions, variables;
    auto arrayKind = command == "readonly" ? readonlyArrayKind(words) : ValueKind.nullValue;
    size_t index;
    for (; index < words.length; ++index) {
        auto word = words[index];
        if (word == "--") { ++index; break; }
        if (word == "+" && command != "unset") continue;
        if (word.length < 2 || word[0] != '-') break;
        foreach (flag; word[1 .. $]) {
            if (flag == 'n' && command == "export") unexport = true;
            else if (flag == 'p' && command != "unset") listing = true;
            else if ((flag == 'a' || flag == 'A') && command == "readonly") continue;
            else if (flag == 'f' && command == "unset") functions = true;
            else if (flag == 'v' && command == "unset") variables = true;
            else throw new UsageError(command ~ ": invalid flag " ~ word);
        }
    }
    int status;
    if (command != "unset" && (listing || index == words.length)) {
        import yshd.program : ProgramParser;
        return ProgramParser.printAssignmentVariables(command, words[index .. $], mem, arrayKind);
    }
    foreach (offset, word; words[index .. $]) {
        if (command == "unset") {
            if (functions) { mem.builtins.shellFunctions.undefine(word); continue; }
            import yshd.arith : shellBuiltinDestination;
            auto target = shellBuiltinDestination(word, mem);
            try {
                bool found;
                if (target.indexed) {
                    auto name = target.name;
                    auto cell = mem.getShellAssignmentCell(name);
                    if (cell !is null) {
                        if (cell.readOnly) throw new YshError("Can't unset readonly variable " ~ name);
                        if (cell.value.kind != ValueKind.bashArrayValue && cell.value.kind != ValueKind.bashAssocValue)
                            throw new YshError("expected shell array");
                        auto key = target.key;
                        if (cell.value.kind == ValueKind.bashArrayValue && key.length && key[0] == '-') {
                            import std.bigint : toDecimalString;
                            import yshd.arith : shellArrayLength;
                            import yshd.source_report : formatSourceDiagnostic;
                            auto message = word ~ ": Index is out of bounds for array of length " ~
                                toDecimalString(shellArrayLength(cell.value.shellContainer));
                            auto site = (firstWord + index + offset) in unsetPositions;
                            mem.diagnostic(site is null ? message : formatSourceDiagnostic(*site, message));
                            return 1;
                        }
                        cell.value.shellContainer.erase(key); found = true;
                    }
                } else {
                    found = mem.unsetShellVariable(target.name);
                }
                if (!found && !variables) mem.builtins.shellFunctions.undefine(word);
            } catch (YshError error) { mem.errorFile.writeln("unset: ", error.msg); return 1; }
            continue;
        }
        auto equal = word.indexOf('=');
        const append = equal > 0 && word[equal - 1] == '+';
        auto name = equal < 0 ? word : word[0 .. equal - (append ? 1 : 0)];
        if (!identifier(name)) {
            if (command == "export" && name.indexOf('[') > 0)
                throw new UsageError("export: invalid variable name");
            throw new FatalRuntimeError(command ~ ": invalid variable name");
        }
        if (unexport && equal >= 0) throw new UsageError("export -n does not accept a value");
        auto cell = mem.getShellAssignmentCell(name);
        if (auto array = (firstWord + index + offset) in arrayValues) {
            mem.setShellVar(name, *array);
            cell = mem.getShellAssignmentCell(name);
        } else if (arrayKind != ValueKind.nullValue) {
            if (equal >= 0) throw new UsageError("readonly expects an array initializer");
            if (cell is null || cell.value.kind != arrayKind) {
                import yshd.value : YshDict;
                mem.setShellVar(name, Value.shellArray(new YshDict(), arrayKind == ValueKind.bashAssocValue));
                cell = mem.getShellAssignmentCell(name);
            }
        } else if (equal >= 0) {
            mem.setShellVar(name, declarationString(cell, word[equal + 1 .. $], append));
            cell = mem.getShellAssignmentCell(name);
        } else if (cell is null && !unexport) {
            // An attribute without an assignment must survive until the
            // first write without manufacturing an empty environment value.
            mem.setShellVar(name, Value.init);
            cell = mem.getShellAssignmentCell(name);
            cell.shellUndefined = true;
        }
        if (cell !is null) {
            if (command == "readonly") cell.readOnly = true;
            else mem.setShellExport(cell, !unexport);
        }
    }
    return status;
}

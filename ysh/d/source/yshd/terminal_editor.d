module yshd.terminal_editor;

import core.stdc.errno : EINTR, errno;
import core.stdc.stdio : FILE;
import core.stdc.stdlib : free;
import core.sys.posix.dlfcn : RTLD_LOCAL, RTLD_NOW, dlclose, dlopen, dlsym;
import core.sys.posix.signal : SIG_BLOCK, SIG_SETMASK, sigfillset, sigprocmask, sigset_t;
import core.sys.posix.sys.select : FD_SET, FD_SETSIZE, FD_ZERO, fd_set, pselect;
import core.sys.posix.unistd : isatty;
import std.stdio : File;
import std.string : fromStringz, indexOf, toStringz;

import yshd.io_stream : StreamReadError;
import yshd.traps : TrapState;

struct TerminalLine {
    string text;
    bool interrupted;
}

private alias LineHandler = extern (C) void function(char*) nothrow @nogc;
private alias InstallHandler = extern (C) void function(const(char)*, LineHandler);
private alias ReadlineAction = extern (C) void function() nothrow @nogc;
private alias PendingSignal = extern (C) int function();
private alias AddHistory = extern (C) void function(const(char)*);

private TerminalEditor activeEditor;

/// GNU Readline owns terminal editing. CommandHistory owns the shell's entries,
/// including persistence, expansion and changes made by the history builtin.
final class TerminalEditor {
    private void* library;
    private InstallHandler installHandler;
    private ReadlineAction removeHandler, readCharacter, freeLineState, cleanupCallback;
    private ReadlineAction checkSignals;
    private PendingSignal pendingSignal;
    private ReadlineAction clearHistory;
    private AddHistory addHistory;
    private FILE** inputStream, outputStream;
    private const(string)[] mirroredEntries;
    private bool complete;
    private char* completedLine;

    static bool supports(File input, File output) {
        auto descriptor = input.fileno();
        return descriptor < FD_SETSIZE && isatty(descriptor) && isatty(output.fileno());
    }

    static TerminalEditor open() {
        // Keep the D executable usable in batch mode and on hosts that lack
        // GNU Readline. An absent library leaves the plain interactive reader.
        foreach (name; ["libreadline.so.8", "libreadline.so.7", "libreadline.so"]) {
            auto library = dlopen(name.ptr, RTLD_NOW | RTLD_LOCAL);
            if (library is null) continue;
            auto editor = new TerminalEditor;
            editor.library = library;
            if (editor.bind()) return editor;
            dlclose(library);
        }
        return null;
    }

    private bool bind() {
        installHandler = cast(InstallHandler)dlsym(library, "rl_callback_handler_install");
        removeHandler = cast(ReadlineAction)dlsym(library, "rl_callback_handler_remove");
        readCharacter = cast(ReadlineAction)dlsym(library, "rl_callback_read_char");
        freeLineState = cast(ReadlineAction)dlsym(library, "rl_free_line_state");
        cleanupCallback = cast(ReadlineAction)dlsym(library, "rl_callback_sigcleanup");
        checkSignals = cast(ReadlineAction)dlsym(library, "rl_check_signals");
        pendingSignal = cast(PendingSignal)dlsym(library, "rl_pending_signal");
        clearHistory = cast(ReadlineAction)dlsym(library, "clear_history");
        addHistory = cast(AddHistory)dlsym(library, "add_history");
        inputStream = cast(FILE**)dlsym(library, "rl_instream");
        outputStream = cast(FILE**)dlsym(library, "rl_outstream");
        auto name = cast(const(char)**)dlsym(library, "rl_readline_name");
        auto catchSignals = cast(int*)dlsym(library, "rl_catch_signals");
        auto persistentSignals = cast(int*)dlsym(library, "rl_persistent_signal_handlers");
        auto inhibitCompletion = cast(int*)dlsym(library, "rl_inhibit_completion");
        if (!installHandler || !removeHandler || !readCharacter || !freeLineState || !cleanupCallback ||
            !checkSignals || !pendingSignal || !clearHistory || !addHistory || !inputStream ||
            !outputStream || !name || !catchSignals || !persistentSignals || !inhibitCompletion) return false;
        *name = "oils";
        // Readline restores the tty and forwards signals to the shell's
        // existing actions. Dispatch them even between keyboard reads.
        *catchSignals = 1;
        *persistentSignals = 1;
        *inhibitCompletion = 1;
        clearHistory();
        return true;
    }

    void close() {
        clearHistory();
        dlclose(library);
    }

    private void synchronizeHistory(const(string)[] entries) {
        size_t start;
        if (mirroredEntries.ptr == entries.ptr && mirroredEntries.length <= entries.length)
            start = mirroredEntries.length;
        else clearHistory();
        foreach (entry; entries[start .. $])
            if (entry.indexOf('\0') < 0) addHistory(entry.toStringz());
        mirroredEntries = entries;
    }

    private static extern (C) void finishLine(char* line) nothrow @nogc {
        activeEditor.completedLine = line;
        activeEditor.complete = true;
        // Otherwise the callback API prepares and displays a new prompt
        // before the shell has run the submitted command.
        activeEditor.removeHandler();
    }

    private bool waitForInput(int descriptor) {
        // Atomically unblock signals while waiting. Ctrl-C can arrive after
        // the pending check and the kernel can also discard the typed bytes.
        sigset_t blocked, previous;
        sigfillset(&blocked);
        if (sigprocmask(SIG_BLOCK, &blocked, &previous) < 0) throw new StreamReadError(errno);
        scope (exit) sigprocmask(SIG_SETMASK, &previous, null);
        if (TrapState.interruptSignal() || pendingSignal()) return false;
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(descriptor, &readable);
        auto count = pselect(descriptor + 1, &readable, null, null, null, &previous);
        if (count < 0 && errno != EINTR) throw new StreamReadError(errno);
        return count > 0;
    }

    TerminalLine readLine(File input, File output, string prompt, const(string)[] entries) {
        assert(activeEditor is null);
        synchronizeHistory(entries);
        *inputStream = input.getFP();
        *outputStream = output.getFP();
        auto descriptor = input.fileno();
        activeEditor = this;
        complete = false;
        completedLine = null;
        auto display = prompt.toStringz();
        installHandler(display, &finishLine);
        scope (exit) {
            if (!complete) {
                freeLineState();
                cleanupCallback();
                removeHandler();
                // Navigating away from an edited entry can leave a temporary
                // replacement in Readline's copy when the input is cancelled.
                mirroredEntries = null;
            }
            activeEditor = null;
            free(completedLine);
            completedLine = null;
        }

        while (!complete) {
            auto ready = waitForInput(descriptor);
            checkSignals();
            if (TrapState.interruptSignal()) return TerminalLine(null, true);
            if (ready) readCharacter();
        }
        if (completedLine is null) return TerminalLine();
        return TerminalLine(completedLine.fromStringz().idup ~ '\n');
    }
}

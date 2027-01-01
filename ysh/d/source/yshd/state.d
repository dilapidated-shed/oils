module yshd.state;

import std.format : format;
import std.stdio : File, stderr, stdin, stdout;

import yshd.value : Value, ValueKind, YshDict, YshObject, YshError, FatalRuntimeError, UnsetVariableError, YshPlace, StructuredError;
import std.bigint : BigInt;
import yshd.options : ShellOptions;
import yshd.dirs : DirectoryStack;
import yshd.traps : TrapState;
import yshd.jobs : JobTable;
import yshd.process : ProcessSubstitutionScope;
import yshd.history : CommandHistory;
import yshd.bind : ShellBindings;
import yshd.trace : TraceState;
import yshd.crash_dump : CrashDump;
import yshd.command_lookup : SearchPath;
import yshd.help : HelpBuiltin;
import yshd.help_resources : EmbeddedResourceLoader;
import yshd.help_data : canonicalTopicMetadata;
import yshd.completion : CompletionSpec, CompletionOptions;
import yshd.hay : HayState;

enum ReturnMode { shell, functionValue, procValue }
enum NameRefFlag { unchanged, set, clear }
enum DeclarationScope { reading, local, global }

public import yshd.value : RegexMatch;

struct SourcePosition {
    string label = "[ stdin ]";
    size_t line = 1;
    string lineText;
    size_t column;
    size_t length = 1;
    bool pathLabel;
    bool lineHasNewline;
}

/// A compressed span in a derived source. Positions after the replacement
/// advance by the number of omitted bytes in the original source.
struct SourceGap {
    size_t offset;
    size_t removed;
}

bool isDebugShellArray(string name) {
    return name == "FUNCNAME" || name == "BASH_SOURCE" || name == "BASH_LINENO";
}

/// A YSH variable cell. The shape follows core/runtime.asdl's Cell closely
/// enough for the D translation to preserve identity when a frame is enclosed.
class Cell {
    bool readOnly;
    bool exported;
    bool nameRef;
    // A flag-only shell declaration has no value, distinct from YSH null.
    bool shellUndefined;
    Value value;

    this(Value value, bool readOnly = false) {
        this.value = value;
        this.readOnly = readOnly;
    }

    private void store(Value newValue) {
        value = newValue;
        shellUndefined = false;
    }
}

/// Reference frames are insertion-ordered dictionaries of cells. Rebinding
/// preserves order; removing and reinserting a name puts it at the end.
class FrameCells {
    private Cell[string] values;
    private string[] names;
    Cell* find(string name) { return name in values; }
    Cell get(string name, Cell fallback = null) {
        auto cell = find(name);
        return cell is null ? fallback : *cell;
    }
    void set(string name, Cell cell) {
        if (name !in values) names ~= name;
        values[name] = cell;
    }
    void remove(string name) {
        if (!values.remove(name)) return;
        foreach (index, item; names) if (item == name) {
            names = names[0 .. index] ~ names[index + 1 .. $];
            break;
        }
    }
    int opApply(scope int delegate(string, Cell) visit) {
        foreach (name; names) {
            auto status = visit(name, values[name]);
            if (status) return status;
        }
        return 0;
    }
}

/// __sh_function__ is a live view. Protect the dictionary itself, since
/// aliases and Dict methods can bypass the name lookup in setvar. Dispatch
/// and reflection both rely on every entry being a shell function.
final class ShellFunctionTable : YshDict {
    import yshd.func_proc : YshProc;
    import yshd.value : YshTypeError;

    void define(YshProc proc) {
        assert(proc.shellCompatible);
        super.set(proc.name, Value.proc(proc));
    }

    void undefine(string name) { super.erase(name); }

    private enum readOnly = "__sh_function__ is read-only";
    override void set(string key, Value value) { throw new YshTypeError(readOnly); }
    override void erase(string key) { throw new YshTypeError(readOnly); }
    override void clear() { throw new YshTypeError(readOnly); }
}

class BuiltinRegistry {
    Cell[string] cells;
    ShellFunctionTable shellFunctions;
    this() { shellFunctions = new ShellFunctionTable(); }
}

/// The enclosed field is core/state.py's lexical __E__ link. Dynamic callers
/// remain in Memory's active frame stack and are never captured by this link.
class Frame {
    FrameCells cells;

    @property Frame enclosed() {
        auto cell = cells.find("__E__");
        if (cell is null) return null;
        if ((*cell).value.kind != ValueKind.frameValue)
            throw new FatalRuntimeError("Lexical enclosure should be a Frame");
        return (*cell).value.frameValue;
    }

    this(Frame enclosed = null) {
        cells = new FrameCells();
        if (enclosed !is null) cells.set("__E__", new Cell(Value.frame(enclosed)));
    }
}

/// A Place captures the precise current frame, independent of later calls.
/// SetPlace in core/state.py writes that frame, including a new local name.
class FramePlace : YshPlace {
    Frame frame;
    string name;
    this(Frame frame, string name) { this.frame = frame; this.name = name; }
    override void assign(Value value) {
        auto cell = frame.cells.find(name);
        if (cell is null) frame.cells.set(name, new Cell(value));
        else (*cell).store(value);
    }
}

private Cell lookupFrame(Frame frame, string name, bool declaration, ref Frame foundFrame) {
    if (frame is null) {
        return null;
    }

    auto found = frame.cells.find(name);
    if (found !is null) {
        foundFrame = frame;
        return *found;
    }

    // var/const declarations deliberately do not walk through the enclosure:
    // they may shadow an enclosed name.
    if (!declaration && frame.enclosed !is null) {
        return lookupFrame(frame.enclosed, name, false, foundFrame);
    }

    return null;
}

/// core/process.py:FdState restores only a command's changed descriptors.
/// Bare exec forgets that command's restoration frame, not an enclosing one.
class DescriptorScope {
    private enum Restore { binding, moved, namedMove }

    private struct Saved {
        int descriptor;
        bool present;
        File file;
        Restore kind = Restore.binding;
        bool closeMoved;
    }
    private Memory memory;
    private Saved[] saved;
    private bool permanent;
    private bool orderedRestores;

    this(Memory memory) { this.memory = memory; }

    void useOrderedRestores() { orderedRestores = true; }

    private bool isOpen(int descriptor) {
        import core.sys.posix.fcntl : fcntl, F_GETFD;
        auto physical = memory.physicalDescriptor(descriptor);
        return physical >= 0 && fcntl(physical, F_GETFD) >= 0;
    }

    void save(int descriptor, bool moveDestination = false) {
        if (!orderedRestores)
            foreach (ref item; saved) if (item.descriptor == descriptor) return;
        saved ~= Saved(descriptor, descriptor < 3 || memory.hasExtraDescriptor(descriptor),
            memory.descriptorFile(descriptor), Restore.binding, moveDestination && !isOpen(descriptor));
    }

    void moveFrom(int source, int destination, bool named) {
        memory.bindDescriptor(source, File.init);
        saved ~= Saved(destination, false, File.init, named ? Restore.namedMove : Restore.moved);
    }

    void makePermanent() { permanent = true; }

    string finish() {
        string issue;
        foreach_reverse (ref item; saved) {
            if (!permanent) {
                // Grease unwinds the destination move record before the
                // preceding descriptor save. An unopened destination then
                // has a second close, and a named destination has no fd to
                // restore. Keep those errors while releasing D's bindings.
                if (item.kind != Restore.binding) {
                    if (!issue.length && (item.kind == Restore.namedMove || !isOpen(item.descriptor)))
                        issue = format("dup2(%s, %s) error: Bad file descriptor", item.descriptor,
                            item.kind == Restore.namedMove ? -1 : item.descriptor);
                    if (item.kind == Restore.moved) memory.bindDescriptor(item.descriptor, File.init);
                } else {
                    if (!issue.length && item.closeMoved && !isOpen(item.descriptor))
                        issue = format("Error closing descriptor %s: Bad file descriptor", item.descriptor);
                    if (item.present) memory.bindDescriptor(item.descriptor, item.file);
                    else memory.forgetExtraDescriptor(item.descriptor);
                }
            }
            // Detach this reference rather than closing all aliases of a File.
            item.file = File.init;
        }
        saved = null;
        return issue;
    }
}

/// core/state.py:_ArgFrame retains its original words and a signed cursor.
/// In particular, a negative shift can expose words consumed earlier.
class ShellArgumentFrame {
    private string[] words;
    private BigInt shifted;

    this(string[] arguments) { reset(arguments); }

    void reset(string[] arguments) {
        words = arguments.dup;
        shifted = BigInt(0);
    }

    string[] visible() {
        import std.conv : to;
        auto start = shifted;
        if (start < 0) start += words.length;
        if (start < 0) start = BigInt(0);
        if (start > words.length) start = BigInt(words.length);
        return words[to!size_t(start) .. $].dup;
    }

    BigInt count() { return BigInt(words.length) - shifted; }

    Value crashSnapshot() const {
        Value[] original;
        foreach (word; words) original ~= Value.str(word);
        auto result = new YshDict();
        result.set("argv", Value.list(original));
        result.set("num_shifted", Value.integer(cast(BigInt)shifted));
        return Value.dictRef(result);
    }

    int shift(BigInt amount) {
        auto next = shifted + amount;
        if (next > words.length) return 1;
        shifted = next;
        return 0;
    }

    private bool position(BigInt argument, out size_t index) {
        import std.conv : to;
        auto selected = shifted + argument - 1;
        if (selected >= words.length) return false;
        if (selected < 0) selected += words.length;
        // Python's retained list indexing fails below -len(argv). Preserve
        // the fatal boundary without manufacturing an interpreter traceback.
        if (selected < 0) throw new FatalRuntimeError("Positional argument index out of range");
        index = to!size_t(selected);
        return true;
    }

    bool defined(BigInt argument) {
        size_t index;
        return position(argument, index);
    }
    bool defined(size_t argument) { return defined(BigInt(argument)); }

    string argument(BigInt argument) {
        size_t index;
        if (!position(argument, index)) throw new FatalRuntimeError("Undefined positional argument");
        return words[index];
    }
    string argument(size_t argument) { return this.argument(BigInt(argument)); }
}

/// The translated lexical frames and shell registers of core/state.py:Mem.
class Memory {
    CompletionSpec[string] completionSpecs;
    CompletionOptions completionOptions;
    private HelpBuiltin helpBuiltin_;

    @property HelpBuiltin helpBuiltin() { return helpBuiltin_; }
    @property void helpBuiltin(HelpBuiltin value) {
        helpBuiltin_ = value;
        if (builtins !is null) installVersionVariables();
    }

    private void installVersionVariables() {
        auto versionValue = Value.str(helpBuiltin_.originalVersion);
        auto reflected = "__builtins__" in builtins.cells;
        foreach (name; ["OIL_VERSION", "OILS_VERSION"]) {
            builtins.cells[name] = new Cell(versionValue);
            if (reflected !is null) (*reflected).value.objectValue.properties.set(name, versionValue);
        }
    }
    SearchPath searchPath;
    private YshDict environmentDefaults;
    private YshDict initialEnvironment;
    private YshObject activeEnvironment;
    private Cell environmentCell;
    private CommandHistory commandHistory_;
    ShellBindings bindings;
    TrapState traps;
    JobTable jobs;
    // A terminal-owning pipeline can run its last stage in this interpreter.
    int foregroundPipelineGroup;
    bool canReplaceProcess;
    // CLI -n applies to the main input after startup files have executed.
    bool evaluatingStartup;
    // Inherited by called procs, functions, and even aliases of io->eval.
    bool pureEvaluation;
    private HayState hay_;

    HayState hayState() {
        if (hay_ is null) hay_ = new HayState();
        return hay_;
    }

    bool resolvesHayNode(string name) {
        return hay_ !is null && hay_.resolves(name);
    }

    @property bool collectingHayAttributes() const {
        return hay_ !is null && hay_.collectingAttributes;
    }

    @property bool runningHay() {
        enum option = ShellOptions.number("_running_hay");
        return options.get(option);
    }

    void requireImpure(string operation) {
        if (pureEvaluation)
            throw new StructuredError(5, operation ~ " aren't allowed in pure mode (OILS-ERR-204)",
                new YshDict());
    }

    int rejectPureCommand(string command) {
        writeDiagnostic("ysh-d: Command '" ~ command ~ "' not found in pure mode (OILS-ERR-102)");
        return 127;
    }

    Frame globalFrame;
    Frame currentFrame;
    private Frame[] frameStack;
    import yshd.debug_frame : DebugSite;
    DebugSite[] debugStack;
    size_t visibleDebugDepth = size_t.max;
    string mainDebugSource;
    BuiltinRegistry builtins;
    private size_t loopDepth;
    int lastStatus;
    size_t commandSubEpoch;
    int commandSubLastStatus;
    bool completingWord;
    int[] pipelineStatus;
    int[] processSubStatus;
    ProcessSubstitutionScope processSubstitutions;
    size_t errTrapSuppression;
    size_t currentLine = 1;
    SourcePosition currentCommandLocation;
    SourcePosition firstCommandOperandLocation;
    bool preserveLine;
    // Bound the prefix scan for line and column information. On a 64-bit
    // build each complete 512-byte block costs two words, even in a file
    // consisting entirely of newlines. Short commands need no extra array.
    private enum sourceStride = 512;
    private struct LineMarker {
        size_t lines;
        size_t start;
    }
    private struct SourceRoot {
        string source;
        size_t firstLine = 1;
        string label = "[ stdin ]";
        string firstLinePrefix;
        bool pathLabel;
        string original;
        size_t originalOffset;
        SourceGap[] gaps;
        LineMarker[] markers;

        void indexLines() {
            if (gaps.length || source.length < sourceStride) return;
            markers = new LineMarker[source.length / sourceStride];
            LineMarker current;
            foreach (i, ref marker; markers) {
                auto lower = i * sourceStride;
                foreach (j, char ch; source[lower .. lower + sourceStride]) {
                    if (ch == '\n') {
                        ++current.lines;
                        current.start = lower + j + 1;
                    }
                }
                marker = current;
            }
        }
    }
    private SourceRoot[] sourceRoots;

    // A source location in eval includes the origin of the call. Reuse
    // immutable text at the same origin, never a parsed or evaluated result.
    private struct EvalOrigin {
        string label;
        string code;
    }
    private string[EvalOrigin] evalText;

    string evalSource(string code, string label) {
        // Empty input has no positions to share. Keep it off the table.
        if (!code.length) return code.idup;
        if (auto stored = EvalOrigin(label, code) in evalText)
            return *stored;
        auto copy = code.idup;
        registerSource(copy, 1, label);
        evalText[EvalOrigin(label, copy)] = copy;
        return copy;
    }

    void registerSource(string source, size_t firstLine = 1, string label = "[ stdin ]", bool pathLabel = false) {
        if (findSourceRoot(source) !is null) return;
        auto root = SourceRoot(source, firstLine, label, "", pathLabel);
        root.indexLines();
        sourceRoots ~= root;
    }

    void registerDerivedSource(string source, string original, size_t offset, SourceGap[] gaps = null) {
        if (findSourceRoot(source) !is null) return;
        auto origin = sourcePosition(original, offset);
        auto root = SourceRoot(source, origin.line, origin.label, origin.lineText[0 .. origin.column],
            origin.pathLabel, original, offset, gaps);
        root.indexLines();
        sourceRoots ~= root;
    }

    private const(SourceRoot)* findSourceRoot(string source) const {
        auto address = cast(size_t)source.ptr;
        foreach (ref const root; sourceRoots) {
            auto base = cast(size_t)root.source.ptr;
            if (address >= base && address + source.length <= base + root.source.length) return &root;
        }
        return null;
    }

    SourcePosition sourcePosition(string source, size_t offset, size_t length = 1) const {
        SourcePosition result;
        result.length = length;
        string firstLinePrefix;
        size_t start, scan;
        if (auto root = findSourceRoot(source)) {
            offset += cast(size_t)source.ptr - cast(size_t)root.source.ptr;
            if (root.gaps.length) {
                auto originalOffset = root.originalOffset + offset;
                foreach (gap; root.gaps) {
                    if (gap.offset >= offset) break;
                    originalOffset += gap.removed;
                }
                return sourcePosition(root.original, originalOffset, length);
            }
            source = root.source;
            result.label = root.label;
            result.line = root.firstLine;
            result.pathLabel = root.pathLabel;
            firstLinePrefix = root.firstLinePrefix;
            const block = offset / sourceStride;
            if (block) {
                const marker = root.markers[block - 1];
                scan = block * sourceStride;
                result.line += marker.lines;
                start = marker.start;
            }
        }
        foreach (i, char ch; source[scan .. offset]) {
            if (ch == '\n') { ++result.line; start = scan + i + 1; }
        }
        if (start) firstLinePrefix = "";
        import std.string : indexOf;
        const lf = source[offset .. $].indexOf('\n');
        const end = lf < 0 ? source.length : offset + lf;
        result.lineHasNewline = end < source.length;
        result.lineText = source[start .. end];
        if (firstLinePrefix.length) result.lineText = firstLinePrefix ~ result.lineText;
        result.column = firstLinePrefix.length + offset - start;
        return result;
    }

    void setSourcePosition(string source, size_t offset, size_t length = 1) {
        if (preserveLine) return;
        currentCommandLocation = sourcePosition(source, offset, length);
        currentLine = currentCommandLocation.line;
    }
    ReturnMode returnMode;
    RegexMatch regexMatch;
    YshDict[] contextStack;
    ShellOptions options;
    TraceState trace;
    CrashDump crashDump;
    @property bool errexit() const { return options.get("errexit"); }
    @property void errexit(bool enabled) { options.set("errexit", enabled); }
    @property bool nounset() const { return options.get("nounset"); }
    @property void nounset(bool enabled) { options.set("nounset", enabled); }
    @property bool pipefail() const { return options.get("pipefail"); }
    @property void pipefail(bool enabled) { options.set("pipefail", enabled); }
    // Conditions and individual pipeline stages defer errexit to their owner.
    // A counter preserves nested suppression.
    size_t errexitSuppression;
    // core/state.py:Mem keeps $0 separate from mutable/global/local ARGV.
    string argumentZero = "ysh-d";
    string workingDirectory;
    DirectoryStack directoryStack;
    private ShellArgumentFrame currentShellArguments;
    private ShellArgumentFrame[] argumentStack;

    ShellArgumentFrame pushShellArguments(string[] arguments) {
        auto previous = shellArgumentFrame;
        if (crashDump !is null) argumentStack ~= previous;
        currentShellArguments = new ShellArgumentFrame(arguments);
        return previous;
    }

    void popShellArguments(ShellArgumentFrame previous) {
        if (crashDump !is null) {
            assert(argumentStack.length && argumentStack[$ - 1] is previous);
            --argumentStack.length;
        }
        currentShellArguments = previous;
    }

    Value crashArguments() {
        Value[] result;
        foreach (frame; argumentStack) result ~= frame.crashSnapshot();
        result ~= shellArgumentFrame.crashSnapshot();
        return Value.list(result);
    }

    Value crashVariables() {
        Value[] result;
        foreach (index, frame; frameStack) {
            if (index == 0) frame = globalFrame;
            auto location = new YshDict();
            foreach (name, cell; frame.cells) {
                auto record = new YshDict();
                string flags;
                if (cell.exported) flags ~= 'x';
                if (cell.readOnly) flags ~= 'r';
                if (flags.length) record.set("flags", Value.str(flags));
                if (cell.shellUndefined) record.set("val", Value.nullValue());
                else if (cell.value.kind == ValueKind.stringValue || cell.value.kind == ValueKind.bashArrayValue ||
                         cell.value.kind == ValueKind.bashAssocValue)
                    record.set("val", cell.value);
                location.set(name, Value.dictRef(record));
            }
            result ~= Value.dictRef(location);
        }
        return Value.list(result);
    }

    @property ShellArgumentFrame shellArgumentFrame() {
        if (currentShellArguments is null) currentShellArguments = new ShellArgumentFrame([]);
        return currentShellArguments;
    }
    @property void shellArgumentFrame(ShellArgumentFrame frame) {
        assert(frame !is null);
        currentShellArguments = frame;
    }
    @property string[] shellArguments() { return shellArgumentFrame.visible(); }
    @property void shellArguments(string[] arguments) { shellArgumentFrame.reset(arguments); }
    BigInt shellArgumentCount() { return shellArgumentFrame.count(); }
    int shiftShellArguments(BigInt amount) { return shellArgumentFrame.shift(amount); }
    bool shellArgumentDefined(BigInt index) {
        return index == 0 || shellArgumentFrame.defined(index);
    }
    bool shellArgumentDefined(size_t index) { return shellArgumentDefined(BigInt(index)); }
    long rootPid;
    string lastArgument;
    private long startMicroseconds;
    @property long shellStartTime() const { return startMicroseconds / 1_000_000; }
    private static long wallMicroseconds() {
        import core.sys.posix.sys.time : timeval, gettimeofday;
        timeval wall;
        if (gettimeofday(&wall, null) != 0) throw new YshError("gettimeofday failed");
        return cast(long)wall.tv_sec * 1_000_000 + wall.tv_usec;
    }
    bool shellEnvironmentInitialized;
    long lastBackgroundPid = -1;
    bool isMain = true;
    bool[string] sourceGuards;
    Value[string] diskModules;
    Value[string] embeddedModules;
    string[] sourceDirectories;

    bool atTopLevel() const { return frameStack.length == 1; }

    Frame indexedFrame(BigInt index) {
        auto normalized = index < 0 ? index + frameStack.length : index;
        if (normalized < 0 || normalized >= frameStack.length)
            throw new StructuredError(3, format("Invalid frame %s", index), new YshDict());
        import std.conv : to;
        return frameStack[to!size_t(normalized)];
    }

    void pushSourceDirectory(string path) {
        import std.path : absolutePath, dirName;
        sourceDirectories ~= dirName(absolutePath(path));
    }

    string simpleShellVariable(char name, bool quoted = false) {
        import std.conv : to;
        import std.array : join;
        switch (name) {
        case '?': return to!string(lastStatus);
        case '#': return to!string(shellArgumentCount());
        case '$': return to!string(rootPid);
        case '!':
            if (lastBackgroundPid >= 0) return to!string(lastBackgroundPid);
            if (nounset) throw new UnsetVariableError("Undefined special parameter $!");
            return "";
        case '@': case '*':
            if (name != '*' || !quoted) {
                if (options.get("strict_array"))
                    throw new FatalRuntimeError("Illegal array word part (strict_array)");
                return shellArguments.join(" ");
            }
            auto ifs = findDynamicCell("IFS");
            string separator = " ";
            if (ifs !is null) {
                if (ifs.value.kind != ValueKind.stringValue)
                    throw new FatalRuntimeError("IFS should be a string");
                import yshd.split : firstShellCharacter;
                separator = firstShellCharacter(ifs.value.stringValue);
            }
            return shellArguments.join(separator);
        case '-':
            string flags;
            foreach (index, option; ["interactive", "errexit", "noglob", "noexec", "nounset", "verbose", "xtrace", "noclobber"])
                if (options.get(option)) flags ~= "iefnuvxC"[index];
            return flags;
        default:
            assert(name >= '0' && name <= '9');
            return name == '0' ? argumentZero : shellArgument(name - '0');
        }
    }

    string shellArgument(BigInt index) {
        if (index == 0) return argumentZero;
        if (shellArgumentDefined(index)) return shellArgumentFrame.argument(index);
        if (nounset) throw new UnsetVariableError("Undefined positional argument");
        return "";
    }
    string shellArgument(size_t index) { return shellArgument(BigInt(index)); }

    // Command aliases are shell parser state, not lexical-frame variables.
    // Keep them across source/eval and calls that share this Memory.
    string[string] aliases;

    // Suppress recursive re-expansion while reparsing an alias's source.
    // This permits the ordinary `alias echo='echo prefix'` pattern.
    struct ActiveAlias {
        string name;
        size_t position;
    }
    ActiveAlias[] aliasExpansionStack;
    // builtin/pure_osh.py:GetOptsState belongs to the interpreter, not a
    // variable or positional frame. Assigning OPTIND does not reset it.
    size_t getoptsFlagPosition = 1;
    private File inputStream, outputStream, errorStream;

    @property File inputFile() {
        import yshd.value : ClosedDescriptorError;
        if (!inputStream.isOpen) throw new ClosedDescriptorError(0);
        return inputStream;
    }
    @property void inputFile(File file) { inputStream = file; }
    @property File outputFile() {
        import yshd.value : ClosedDescriptorError;
        if (!outputStream.isOpen) throw new ClosedDescriptorError(1);
        return outputStream;
    }
    @property void outputFile(File file) { outputStream = file; }
    @property File errorFile() {
        import yshd.value : ClosedDescriptorError;
        if (!errorStream.isOpen) throw new ClosedDescriptorError(2);
        return errorStream;
    }
    @property void errorFile(File file) { errorStream = file; }

    void diagnostic(string message) {
        import std.exception : ErrnoException;
        if (!errorStream.isOpen) return;
        try { errorStream.writeln(message); }
        catch (ErrnoException error) {} // The command's failure status is retained.
    }

    // core/vm.py:_RunBuiltinProc lets a failed error report escape the
    // builtin. The enclosing descriptor scope must unwind before an outer
    // builtin (for example try) can report that I/O failure.
    void writeDiagnostic(string message) {
        import core.stdc.errno : EBADF;
        import std.exception : ErrnoException;
        if (!errorStream.isOpen) throw new ErrnoException("writing diagnostic", EBADF);
        errorStream.writeln(message);
        errorStream.flush();
    }
    // File values own references to the open-file description.  A permanent
    // exec redirection must retain that reference beyond its redirect scope.
    // File.init represents an explicitly closed extra descriptor.
    private File[int] extraDescriptorFiles;

    @property int[int] extraDescriptors() {
        int[int] result;
        foreach (descriptor, ref file; extraDescriptorFiles)
            result[descriptor] = file.isOpen ? file.fileno() : -1;
        return result;
    }

    bool hasExtraDescriptor(int descriptor) {
        return (descriptor in extraDescriptorFiles) !is null;
    }

    File descriptorFile(int descriptor) {
        switch (descriptor) {
        case 0: return inputStream;
        case 1: return outputStream;
        case 2: return errorStream;
        default:
            auto file = descriptor in extraDescriptorFiles;
            return file is null ? File.init : *file;
        }
    }

    void bindDescriptor(int descriptor, File file) {
        switch (descriptor) {
        case 0: inputFile = file; break;
        case 1: outputFile = file; break;
        case 2: errorFile = file; break;
        default: extraDescriptorFiles[descriptor] = file; break;
        }
    }

    void forgetExtraDescriptor(int descriptor) {
        if (auto file = descriptor in extraDescriptorFiles) {
            // AA removal alone does not deterministically destroy its value.
            *file = File.init;
            extraDescriptorFiles.remove(descriptor);
        }
    }

    int physicalDescriptor(int descriptor) {
        switch (descriptor) {
        case 0: return inputStream.isOpen ? inputStream.fileno() : -1;
        case 1: return outputStream.isOpen ? outputStream.fileno() : -1;
        case 2: return errorStream.isOpen ? errorStream.fileno() : -1;
        default:
            auto binding = descriptor in extraDescriptorFiles;
            return binding is null ? descriptor : binding.isOpen ? binding.fileno() : -1;
        }
    }

    this() {
        this(stdin, stdout, stderr);
    }

    this(File outputFile, File errorFile) {
        this(stdin, outputFile, errorFile);
    }

    this(File inputFile, File outputFile, File errorFile) {
        // Library users receive the native embedded defaults. The executable
        // replaces this context with its fixed applet/loader before running
        // any shell source.
        helpBuiltin = new HelpBuiltin("ysh", new EmbeddedResourceLoader(), canonicalTopicMetadata());
        this.inputFile = inputFile;
        this.outputFile = outputFile;
        this.errorFile = errorFile;
        options = new ShellOptions();
        // The embedded evaluator accepts typed definitions by default. The
        // CLI supplies its own OSH or YSH options before parsing user input.
        options.set("parse_proc", true);
        options.set("parse_func", true);
        searchPath = new SearchPath(this);
        environmentDefaults = new YshDict();
        trace = new TraceState();
        traps = new TrapState();
        jobs = new JobTable();
        import std.file : getcwd;
        workingDirectory = getcwd();
        import core.sys.posix.unistd : getpid;
        rootPid = getpid();
        startMicroseconds = wallMicroseconds();
        directoryStack = new DirectoryStack();
        globalFrame = new Frame();
        currentFrame = globalFrame;
        frameStack = [globalFrame];

        // The base properties supply shell configuration. Prefix bindings
        // create a new Obj whose prototype is the previous ENV.
        initialEnvironment = new YshDict();
        version (Posix) {
            import core.sys.posix.unistd : environ;
            import std.string : fromStringz, indexOf;
            // Preserve the order of the parent's environment vector, as
            // the native reference does when it builds its initial dict.
            const entries = environ;
            for (size_t i; entries !is null && entries[i] !is null; ++i) {
                auto pair = entries[i].fromStringz();
                const equals = pair.indexOf('=');
                if (equals < 0) continue;
                auto copy = pair.idup;
                initialEnvironment.set(copy[0 .. equals], Value.str(copy[equals + 1 .. $]));
            }
        } else {
            import std.process : environment;
            foreach (name, value; environment.toAA())
                initialEnvironment.set(name, Value.str(value));
        }
        activeEnvironment = new YshObject(null, initialEnvironment);
        environmentCell = new Cell(Value.object(activeEnvironment));
        globalFrame.cells.set("ENV", environmentCell);
        globalFrame.cells.set("ARGV", new Cell(Value.list([])));
        // InitDefaultVars runs before the environment import for both applets.
        import core.sys.posix.unistd : getuid, geteuid, getppid;
        import core.sys.posix.sys.utsname : utsname, uname;
        import std.conv : to;
        import std.string : fromStringz, toLower;
        utsname system;
        if (uname(&system) != 0) throw new YshError("uname failed");
        globalFrame.cells.set("UID", new Cell(Value.str(to!string(getuid()))));
        globalFrame.cells.set("EUID", new Cell(Value.str(to!string(geteuid()))));
        globalFrame.cells.set("PPID", new Cell(Value.str(to!string(getppid()))));
        globalFrame.cells.set("HOSTNAME", new Cell(Value.str(system.nodename.ptr.fromStringz().idup)));
        globalFrame.cells.set("OSTYPE", new Cell(Value.str(system.sysname.ptr.fromStringz().idup.toLower())));
        globalFrame.cells.set("COMP_WORDBREAKS", new Cell(Value.str(" \t\n\"'><=;|&(:")));
        globalFrame.cells.set("IFS", new Cell(Value.str(" \t\n")));
        globalFrame.cells.set("OPTIND", new Cell(Value.str("1")));
        globalFrame.cells.set("PS4", new Cell(Value.str("${SHX_indent}${SHX_punct}${SHX_pid_str} ")));
        globalFrame.cells.set("_error", new Cell(Value.dict()));
        globalFrame.cells.set("NAN", new Cell(Value.floating(double.nan)));
        globalFrame.cells.set("INFINITY", new Cell(Value.floating(double.infinity)));
        import yshd.expr : builtinNamespaces, builtinFunctionNames, builtinFunctionValue;
        builtins = new BuiltinRegistry();
        installVersionVariables();
        builtins.cells["__defaults__"] = new Cell(Value.dictRef(environmentDefaults));
        builtins.cells["LIB_OSH"] = new Cell(Value.str("///osh"));
        builtins.cells["LIB_YSH"] = new Cell(Value.str("///ysh"));
        foreach (name, value; builtinNamespaces()) builtins.cells[name] = new Cell(value);
        foreach (name; builtinFunctionNames) builtins.cells[name] = new Cell(builtinFunctionValue(name));
        import yshd.module_ysh : moduleInvokeValue;
        builtins.cells["module-invoke"] = new Cell(moduleInvokeValue());
        auto builtinProperties = new YshDict();
        auto builtinObject = Value.object(new YshObject(null, builtinProperties));
        foreach (name, cell; builtins.cells) builtinProperties.set(name, cell.value);
        builtinProperties.set("__builtins__", builtinObject);
        builtins.cells["__builtins__"] = new Cell(builtinObject);
    }

    void initializeArguments(string argumentZero, string[] arguments, bool initYshGlobals = true) {
        this.argumentZero = argumentZero;
        shellArguments = arguments;
        if (!initYshGlobals) return;
        Value[] values;
        foreach (argument; arguments) {
            values ~= Value.str(argument);
        }
        globalFrame.cells.set("ARGV", new Cell(Value.list(values)));
    }

    /// OSH imports exported cells; YSH's no_init_globals leaves ENV as the
    /// sole initial environment owner. Later option changes keep both stores.
    void initializeShellEnvironment() {
        shellEnvironmentInitialized = true;
        if (options.get("no_init_globals")) return;
        foreach (name, value; baseEnvironment) {
            // Only configurable defaults accept overrides. In particular,
            // keep the process UID, EUID and PPID sampled at shell startup.
            if (name != "PS4" && name != "HOSTNAME" && name != "OSTYPE" && name != "COMP_WORDBREAKS" &&
                    globalFrame.cells.find(name) !is null) continue;
            auto cell = new Cell(value);
            cell.exported = true;
            globalFrame.cells.set(name, cell);
        }
    }

    private void initializeShellOptions() {
        import std.algorithm : canFind;
        import std.array : split, join;
        auto cell = globalFrame.cells.get("SHELLOPTS");
        if (cell !is null) {
            auto names = cell.value.stringValue.split(":");
            foreach (index; options.visible(true)) {
                auto name = ShellOptions.spec(index).name;
                if (names.canFind(name)) options.setOld(name, true);
            }
        } else {
            string[] names;
            foreach (index; options.visible(true))
                if (options.get(index)) names ~= ShellOptions.spec(index).name;
            cell = new Cell(Value.str(names.join(":")));
            globalFrame.cells.set("SHELLOPTS", cell);
        }
        cell.readOnly = true;
    }

    // core/state.py:MutableOpts.SetOldOption updates the existing cell,
    // preserving its export flag, inherited entries and option order.
    void setOldOption(string name, bool enabled) {
        options.setOld(name, enabled);
        updateShellOpts(name, enabled);
    }

    // shopt also accepts individual set -o flags. Keep temporary option
    // overlays local and leave group changes to their own defaults.
    void setShopt(string name, bool enabled) {
        options.set(name, enabled);
        if (ShellOptions.isGroup(name)) return;
        auto spec = ShellOptions.spec(ShellOptions.number(name, true));
        if (spec.builtin == "set") updateShellOpts(name, enabled);
    }

    private void updateShellOpts(string name, bool enabled) {
        import std.algorithm : canFind, filter;
        import std.array : split, join, array;
        if (options.get("no_init_globals") || options.getBase(name) != enabled) return;
        auto cell = globalFrame.cells.get("SHELLOPTS");
        if (cell is null || cell.value.kind != ValueKind.stringValue) return;
        auto text = cell.value.stringValue;
        auto names = text.split(":");
        if (enabled) {
            if (!names.canFind(name)) cell.store(Value.str(text.length ? text ~ ":" ~ name : name));
        } else if (names.canFind(name)) {
            cell.store(Value.str(names.filter!(n => n != name).array.join(":")));
        }
    }

    /// core/sh_init.py:InitVarsAfterEnv. OSH exports PWD even in an empty
    /// environment. YSH's no_init_globals keeps only the private cwd register.
    void initializeDirectory() {
        // core/sh_init.py:InitVarsAfterEnv initializes the configured PATH
        // once. A later unset does not silently reinstall this default.
        bool pathDefined;
        configuredPath(&pathDefined);
        if (!pathDefined) {
            auto path = Value.str("/sbin:/usr/sbin:/bin:/usr/bin");
            if (options.get("env_obj")) environmentDefaults.set("PATH", path);
            else setGlobal("PATH", path);
        }
        if (options.get("no_init_globals")) return;
        initializeShellOptions();
        import core.sys.posix.sys.stat : stat_t, stat;
        import std.string : toStringz;
        auto env = baseEnvironment;
        if (auto inherited = env.find("PWD")) {
            auto path = inherited.stringValue;
            stat_t here, there;
            if (path.length && path[0] == '/' && stat(".", &here) == 0 &&
                    stat(path.toStringz(), &there) == 0 && here.st_dev == there.st_dev && here.st_ino == there.st_ino)
                workingDirectory = path;
        }
        setGlobal("PWD", Value.str(workingDirectory));
        globalFrame.cells.get("PWD").exported = true;
        env.set("PWD", Value.str(workingDirectory));
        directoryStack.replace(workingDirectory);
    }

    // A prompt can be a composition, and a stage can enter another
    // module indirectly. Shadow the two cells once per module visited
    // during this dynamic scope. Keep writes to ordinary variables.
    private static final class RegisterScope {
        struct SavedCells { Cell error, status; }
        SavedCells[FrameCells] saved;
        Cell error, status;
        bool exposeStatus;
        int lastStatus;
        int[] pipeline, processSubs;
        RegexMatch regex;
        RegisterScope previous;

        void enter(FrameCells cells) {
            if (cells in saved) return;
            auto prior = SavedCells(cells.get("_error"), cells.get("_status"));
            saved[cells] = prior;
            cells.set("_error", error);
            if (exposeStatus || prior.status !is null) cells.set("_status", status);
        }

        void restore() {
            foreach (cells, prior; saved) {
                if (prior.error is null) cells.remove("_error");
                else cells.set("_error", prior.error);
                if (prior.status is null) cells.remove("_status");
                else cells.set("_status", prior.status);
            }
        }
    }
    private RegisterScope registers_;

    package void pushRegisters(bool exposeStatus) {
        auto frame = new RegisterScope();
        frame.previous = registers_;
        frame.lastStatus = lastStatus;
        frame.pipeline = pipelineStatus;
        frame.processSubs = processSubStatus;
        frame.regex = regexMatch;
        frame.status = new Cell(Value.integer(0));
        frame.error = new Cell(Value.dict());
        frame.exposeStatus = exposeStatus;
        registers_ = frame;
        frame.enter(globalFrame.cells);
        pipelineStatus = [];
        processSubStatus = [];
        regexMatch = null;
    }

    package void popRegisters() {
        auto frame = registers_;
        frame.restore();
        registers_ = frame.previous;
        lastStatus = frame.lastStatus;
        pipelineStatus = frame.pipeline;
        processSubStatus = frame.processSubs;
        regexMatch = frame.regex;
    }

    package void recordTry(Value error) {
        // Grease D also supplies _status after the first try. Do not
        // introduce it into a fresh prompt until then.
        if (registers_ !is null && !registers_.exposeStatus) {
            registers_.exposeStatus = true;
            foreach (cells, prior; registers_.saved) {
                if (prior.status is null) cells.set("_status", registers_.status);
            }
        }
        setGlobal("_error", error);
        setGlobal("_status", error.dictValue.get("code"));
    }

    /// Calls have a new local frame but retain their defining global frame.
    /// A fresh Memory's placeholder globals must not intercept setglobal.
    void useGlobalFrame(Frame frame) {
        assert(frameStack.length == 1);
        if (registers_ !is null) registers_.enter(frame.cells);
        globalFrame = frame;
        currentFrame = frame;
        frameStack = [frame];
    }

    Frame setActiveGlobalFrame(Frame frame) {
        auto previous = globalFrame;
        if (registers_ !is null) registers_.enter(frame.cells);
        globalFrame = frame;
        frameStack[0] = frame;
        if (frameStack.length == 1) currentFrame = frame;
        return previous;
    }

    @property YshDict baseEnvironment() { return initialEnvironment; }

    /// Before shell initialization, embedded evaluators can still read their
    /// inherited environment. After startup, OSH has imported exported cells
    /// (which can be unset) and YSH reads inherited values through ENV.
    Value* environmentBinding(string name) {
        return shellEnvironmentInitialized ? null : baseEnvironment.find(name);
    }

    private void bindEnvironment() {
        // Modules share the ENV cell. Keep its identity as the object changes.
        environmentCell.store(Value.object(activeEnvironment));
        globalFrame.cells.set("ENV", environmentCell);
    }

    void pushEnvironment(YshDict properties) {
        activeEnvironment = new YshObject(activeEnvironment, properties);
        bindEnvironment();
    }

    void popEnvironment() {
        assert(activeEnvironment.prototype !is null);
        activeEnvironment = activeEnvironment.prototype;
        bindEnvironment();
    }

    private Value* environmentConfig(string name) {
        auto value = baseEnvironment.find(name);
        return value is null ? environmentDefaults.find(name) : value;
    }

    string getEnv(string name, string fallback = "", bool* defined = null) {
        if (defined !is null) *defined = false;
        if (!options.get("env_obj")) {
            auto cell = getCell(name);
            if (cell !is null) {
                if (cell.value.kind != ValueKind.stringValue) return fallback;
                if (defined !is null) *defined = true;
                return cell.value.stringValue;
            }
            if (shellEnvironmentInitialized) return fallback;
        }
        auto found = options.get("env_obj") ? environmentConfig(name) : baseEnvironment.find(name);
        if (found is null) {
            return fallback;
        }
        if (found.kind != ValueKind.stringValue) {
            throw new YshError(format("ENV.%s must be a Str", name));
        }
        if (defined !is null) *defined = true;
        return found.stringValue;
    }

    private string interactiveConfig(string name, bool* defined = null) {
        Value* value;
        if (options.get("env_obj")) value = environmentConfig(name);
        else if (auto cell = getCell(name)) value = &cell.value;
        const present = value !is null && value.kind == ValueKind.stringValue;
        if (defined !is null) *defined = present;
        return present ? value.stringValue : null;
    }

    string interactivePrompt() { return interactiveConfig("PS1"); }
    string promptHome(bool* defined = null) { return interactiveConfig("HOME", defined); }

    private void setInteractiveDefault(string name, string text) {
        if (options.get("env_obj")) environmentDefaults.set(name, Value.str(text));
        else setGlobal(name, Value.str(text));
    }

    void initializeInteractivePrompt() {
        enum defaultPrompt = r"\s-\v\$ ";
        bool defined;
        auto prompt = interactiveConfig("PS1", &defined);
        if (!defined) {
            setInteractiveDefault("PS1", defaultPrompt);
        } else if (helpBuiltin.shellLanguage == "ysh") {
            baseEnvironment.set("PS1", Value.str("ysh " ~ prompt));
        }
    }

    private string historyVariable() { return helpBuiltin.shellLanguage == "osh" ? "HISTFILE" : "YSH_HISTFILE"; }

    void initializeInteractiveHistory(string defaultPath) {
        auto name = historyVariable();
        bool defined;
        interactiveConfig(name, &defined);
        if (!defined) setInteractiveDefault(name, defaultPath);
    }

    string historyPath() { return interactiveConfig(historyVariable()); }

    @property CommandHistory history() {
        if (commandHistory_ is null) commandHistory_ = new CommandHistory();
        return commandHistory_;
    }

    /// core/sh_init.py:EnvConfig.Get('PATH'). A present non-Str disables
    /// lookup; only an absent ENV property falls back to __defaults__.PATH.
    string configuredPath(bool* defined = null) {
        if (defined !is null) *defined = false;
        Value* value;
        if (!options.get("env_obj")) {
            auto cell = getCell("PATH");
            if (cell !is null) {
                if (cell.value.kind != ValueKind.stringValue) return null;
                if (defined !is null) *defined = true;
                return cell.value.stringValue;
            }
            if (shellEnvironmentInitialized) return null;
            // A bare Memory has not imported its shell cells yet.
            value = baseEnvironment.find("PATH");
        } else value = environmentConfig("PATH");
        if (value is null || value.kind != ValueKind.stringValue) return null;
        if (defined !is null) *defined = true;
        return value.stringValue;
    }

    private static void visitEnvironmentStrings(YshDict env, scope void delegate(string, string) visit) {
        // _FillEnvObj ignores non-Str properties, including an ENV property
        // shadowing an exported Str when both environment modes are enabled.
        foreach (name, value; env) {
            if (value.kind == ValueKind.stringValue) visit(name, value.stringValue);
        }
    }

    private static void visitEnvironmentLayers(YshObject env, scope void delegate(string, string) visit) {
        if (env.prototype !is null) visitEnvironmentLayers(env.prototype, visit);
        visitEnvironmentStrings(env.properties, visit);
    }

    private void visitExportedStrings(scope void delegate(string, string) visit) {
        if (!options.get("no_exported")) foreach (frame; frameStack) foreach (name, cell; frame.cells) {
            if (cell.exported && cell.value.kind == ValueKind.stringValue) visit(name, cell.value.stringValue);
        }
    }

    YshDict childEnvironment() {
        // In GetEnv, later overlays replace values at their first insertion
        // position. Keep that position all the way to the execve vector.
        auto result = new YshDict;
        auto set = (string name, string value) { result.set(name, Value.str(value)); };
        const useEnvObject = options.get("env_obj");
        if (!shellEnvironmentInitialized) visitEnvironmentStrings(baseEnvironment, set);
        visitExportedStrings(set);
        if (useEnvObject) visitEnvironmentLayers(activeEnvironment, set);
        return result;
    }

    /// GetEnv enumerates each name at its first appearance, even after a
    /// later frame or ENV property replaces the exported value.
    string[] completionExportNames() {
        string[] names;
        bool[string] seen;
        auto append = (string name, string value) {
            if (name in seen) return;
            seen[name] = true;
            names ~= name;
        };
        const useEnvObject = options.get("env_obj");
        if (!shellEnvironmentInitialized && !useEnvObject) visitEnvironmentStrings(baseEnvironment, append);
        visitExportedStrings(append);
        if (useEnvObject) visitEnvironmentLayers(activeEnvironment, append);
        return names;
    }

    Value get(string name) {
        return lookupVariableValue(name, false, false);
    }

    Value getVariableOrNull(string name, bool dynamic) {
        return lookupVariableValue(name, dynamic, true);
    }

    private Value lookupVariableValue(string name, bool dynamic, bool allowUndefined) {
        if (name == "_") return Value.str(lastArgument);
        if (name == "SECONDS") return Value.integer((wallMicroseconds() - startMicroseconds) / 1_000_000);
        if (isDebugShellArray(name)) return debugShellArray(name);
        if (name == "PIPESTATUS") {
            auto values = new YshDict();
            import std.conv : to;
            foreach (i, status; pipelineStatus) values.set(to!string(i), Value.str(to!string(status)));
            return Value.shellArray(values);
        }
        if (name == "_this_dir") {
            if (!sourceDirectories.length) {
                if (allowUndefined) return Value.nullValue();
                throw new FatalRuntimeError("$_this_dir is not defined");
            }
            return Value.str(sourceDirectories[$ - 1]);
        }
        if (name == "_pipeline_status" || name == "_process_sub_status") {
            Value[] statuses;
            foreach (status; name == "_pipeline_status" ? pipelineStatus : processSubStatus)
                statuses ~= Value.integer(status);
            return Value.list(statuses);
        }
        Frame frame;
        auto cell = lookupLocalOrGlobal(name, frame, dynamic);
        if (allowUndefined) {
            if (name == "LINENO" || name == "BASHPID") return Value.str(wordVariable(name));
            cell = resolveNameOrRef(name, frame, cell);
            if (cell is null || cell.shellUndefined) return Value.nullValue();
        }
        if (cell is null) {
            throw new FatalRuntimeError(format("Undefined variable '%s'", name));
        }
        return cell.value;
    }

    Cell getCell(string name) {
        Frame ignored;
        return lookupLocalOrGlobal(name, ignored, options.get("dynamic_scope"));
    }

    Cell getShellCell(string name) {
        if (name == "_" || name == "SECONDS") return new Cell(get(name), true);
        if (isDebugShellArray(name)) return new Cell(debugShellArray(name), true);
        Frame frame;
        auto cell = lookupLocalOrGlobal(name, frame, options.get("dynamic_scope"));
        cell = resolveNameOrRef(name, frame, cell);
        return cell !is null && !cell.shellUndefined ? cell : null;
    }

    Cell rawCell(string name) {
        return getCell(name);
    }

    Value getShellValue(string name) {
        auto cell = getShellCell(name);
        if (cell is null) {
            auto message = format("Undefined variable '%s'", name);
            if (nounset) throw new UnsetVariableError(message);
            throw new FatalRuntimeError(message);
        }
        return cell.value;
    }

    Cell findDynamicCell(string name) {
        Frame frame;
        auto cell = lookupDynamicCell(name, frame);
        cell = resolveNameOrRef(name, frame, cell);
        return cell !is null && !cell.shellUndefined ? cell : null;
    }

    Cell findGlobalCell(string name) {
        Frame found;
        return lookupFrame(globalFrame, name, false, found);
    }

    /// Completion reads active frames in insertion order and keeps names
    /// from both frames when a local shadows an outer binding.
    string[] completionVariableNames(string prefix = "") {
        import std.string : startsWith;
        string[] names;
        foreach (frame; frameStack) foreach (name, cell; frame.cells) {
            if (name.startsWith(prefix)) names ~= name;
        }
        return names;
    }

    /// Prefix expansion sorts the active bindings instead.
    string[] shellVariableNamesStartingWith(string prefix) {
        import std.algorithm : sort;
        auto names = completionVariableNames(prefix);
        sort(names);
        return names;
    }

    /// Shell-word lookup differs from a YSH expression's required binding.
    string wordVariable(string name) {
        import yshd.value : stringify;
        if (name == "LINENO") { import std.conv : to; return to!string(currentLine); }
        if (name == "BASHPID") { import std.conv : to; import core.sys.posix.unistd : getpid; return to!string(getpid()); }
        if (isDebugShellArray(name)) {
            auto array = debugShellArray(name);
            if (auto first = array.shellContainer.find("0")) return first.stringValue;
            if (nounset) throw new UnsetVariableError("Undefined variable '" ~ name ~ "'");
            return "";
        }
        if (name == "_this_dir") {
            if (!sourceDirectories.length) {
                if (nounset) throw new UnsetVariableError("$_this_dir is not defined");
                return "";
            }
            return stringify(get(name));
        }
        auto cell = getShellCell(name);
        if (cell !is null) {
            if (cell.value.kind == ValueKind.bashArrayValue || cell.value.kind == ValueKind.bashAssocValue) {
                if (options.get("strict_array"))
                    throw new FatalRuntimeError("Array '" ~ name ~ "' can't be referred to as a scalar (without @ or *)");
                if (auto first = cell.value.shellContainer.find("0")) return first.stringValue;
                if (nounset) throw new UnsetVariableError("Undefined shell array element 0");
                return "";
            }
            return stringify(cell.value);
        }
        auto environmentValue = environmentBinding(name);
        if (environmentValue !is null) return stringify(*environmentValue);
        if (nounset) throw new UnsetVariableError(format("Undefined variable '%s'", name));
        return "";
    }

    Value getLocal(string name) {
        Frame ignored;
        auto cell = lookupFrame(currentFrame, name, false, ignored);
        if (cell is null) {
            throw new FatalRuntimeError(format("Undefined local variable '%s'", name));
        }
        return cell.value;
    }

    Cell findLocal(string name) {
        Frame ignored;
        return lookupFrame(currentFrame, name, false, ignored);
    }

    void unsetLocal(string name) {
        Frame found;
        auto cell = lookupFrame(currentFrame, name, false, found);
        if (cell !is null) { requireWritable(name, cell); found.cells.remove(name); }
    }

    bool unsetShellVariable(string name) {
        Frame found;
        string targetName;
        auto cell = getShellAssignmentCell(name, found, targetName);
        if (cell is null) return false;
        requireWritable(name, cell);
        found.cells.remove(targetName);
        return true;
    }

    Value getGlobal(string name) {
        Frame ignored;
        auto cell = lookupFrame(globalFrame, name, false, ignored);
        if (cell is null) {
            throw new FatalRuntimeError(format("Undefined global variable '%s'", name));
        }
        return cell.value;
    }

    void declareLocal(string name, Value value, bool readOnly = false) {
        Frame foundFrame;
        auto cell = lookupFrame(currentFrame, name, true, foundFrame);
        if (cell !is null) {
            requireWritable(name, cell);
            cell.store(value);
            cell.readOnly = readOnly;
            return;
        }

        currentFrame.cells.set(name, new Cell(value, readOnly));
    }

    /// Runtime semantics of setvar: mutate a local/enclosed binding when one
    /// exists; otherwise create it in the current local frame. Static YSH
    /// checks that reject some undeclared names belong to the command checker,
    /// not this storage primitive.
    void setVar(string name, Value value) {
        Frame foundFrame;
        auto cell = lookupFrame(currentFrame, name, false, foundFrame);
        if (cell !is null) {
            requireWritable(name, cell);
            cell.store(value);
            return;
        }

        currentFrame.cells.set(name, new Cell(value));
    }

    void setShellVar(string name, Value value, bool markExported = false, bool indexed = false) {
        Frame targetFrame;
        string targetName;
        auto cell = getShellAssignmentCell(name, targetFrame, targetName);
        if (cell is null) {
            cell = new Cell(value);
            targetFrame.cells.set(targetName, cell);
        } else assignShellCell(name, cell, value, cell.nameRef);
        if (markExported || (!indexed && cell.exported)) setShellExport(cell, true);
    }

    private static void assignShellCell(string name, Cell cell, Value value, bool nameRef) {
        requireWritable(name, cell);
        if (nameRef && value.kind != ValueKind.stringValue)
            throw new FatalRuntimeError("nameref must be a string");
        cell.store(value);
    }

    package void setShellExport(Cell cell, bool exported) {
        cell.exported = exported;
        if (exported && !cell.shellUndefined && cell.value.kind != ValueKind.stringValue &&
                options.get("strict_array"))
            throw new FatalRuntimeError("Only strings can be exported (strict_array)");
    }

    Cell getShellDeclarationCell(string name, NameRefFlag flag, bool globalScope = false) {
        auto frame = globalScope ? globalFrame : currentFrame;
        return resolveShellDeclaration(name, frame, flag);
    }

    private Cell resolveShellDeclaration(ref string name, ref Frame frame, NameRefFlag flag) {
        auto cell = frame.cells.get(name);
        if (flag != NameRefFlag.unchanged) return cell;
        return resolveNameOrRef(name, frame, cell);
    }

    void declareShellLocal(string name, scope Value* value, NameRefFlag flag,
            char readOnly, char exported, bool globalScope = false) {
        auto frame = globalScope ? globalFrame : currentFrame;
        auto target = name;
        auto cell = resolveShellDeclaration(target, frame, flag);
        bool newCell = cell is null;
        if (newCell) {
            cell = new Cell(Value.init);
            cell.shellUndefined = true;
        }
        bool nameRef = flag == NameRefFlag.set ||
            (flag == NameRefFlag.unchanged && cell.nameRef);
        // typeset +r clears the attribute before the accompanying assignment.
        if (readOnly == '+') cell.readOnly = false;
        if (value !is null) assignShellCell(name, cell, *value, nameRef);
        else if (nameRef && !cell.shellUndefined && cell.value.kind != ValueKind.stringValue)
            throw new FatalRuntimeError("nameref must be a string");
        cell.nameRef = nameRef;
        if (readOnly) cell.readOnly = readOnly == '-';
        if (newCell) frame.cells.set(target, cell);
        if (exported || cell.exported) setShellExport(cell, !exported || exported == '-');
    }

    private Frame[] declarationFrames(DeclarationScope scope_) {
        final switch (scope_) {
        case DeclarationScope.reading:
            if (options.get("dynamic_scope")) return frameStack;
            return atTopLevel() ? frameStack : [globalFrame, currentFrame];
        case DeclarationScope.local:
            return frameStack[$ - 1 .. $];
        case DeclarationScope.global:
            return frameStack[0 .. 1];
        }
    }

    Cell printableDeclaration(string name, DeclarationScope scope_) {
        foreach_reverse (frame; declarationFrames(scope_)) {
            Frame found;
            if (auto cell = lookupFrame(frame, name, false, found)) return cell;
        }
        return null;
    }

    Cell[string] printableDeclarations(DeclarationScope scope_) {
        Cell[string] cells;
        foreach (frame; declarationFrames(scope_))
            foreach (name, cell; frame.cells) cells[name] = cell;
        return cells;
    }

    Cell getShellAssignmentCell(string name) {
        Frame targetFrame;
        string targetName;
        return getShellAssignmentCell(name, targetFrame, targetName);
    }

    private Cell getShellAssignmentCell(string name, out Frame targetFrame,
            out string targetName) {
        auto dynamic = options.get("dynamic_scope");
        auto cell = dynamic ? lookupDynamicCell(name, targetFrame)
            : lookupFrame(currentFrame, name, false, targetFrame);
        targetName = name;
        if (cell is null) {
            targetFrame = dynamic ? globalFrame : currentFrame;
            return null;
        }
        return resolveNameOrRef(targetName, targetFrame, cell);
    }

    private Value debugShellArray(string name) {
        auto values = new YshDict();
        import std.conv : to;
        size_t index;
        foreach_reverse (site; debugStack) {
            if (!site.shellName.length) continue;
            auto element = name == "FUNCNAME" ? site.shellName :
                name == "BASH_SOURCE" ? site.definitionLabel : to!string(site.position.line);
            values.set(to!string(index++), Value.str(element));
        }
        if (mainDebugSource.length) {
            auto element = name == "FUNCNAME" ? "main" : name == "BASH_SOURCE" ? mainDebugSource : "0";
            values.set(to!string(index), Value.str(element));
        }
        return Value.shellArray(values);
    }

    void setGlobal(string name, Value value) {
        Frame foundFrame;
        auto cell = lookupFrame(globalFrame, name, false, foundFrame);
        if (cell !is null) {
            requireWritable(name, cell);
            cell.store(value);
            return;
        }

        globalFrame.cells.set(name, new Cell(value));
    }

    /// Enter a frame that can see an enclosing frame, matching
    /// ctx_EnclosedFrame's lexical link. Function/proc argument and module
    /// policy will be layered on this primitive instead of inventing a second
    /// scope model.
    Frame pushEnclosed(Frame enclosed) {
        auto frame = new Frame(enclosed);
        pushFrame(frame);
        return frame;
    }

    void pushFrame(Frame frame) {
        frameStack ~= frame;
        currentFrame = frame;
    }

    void popFrame() {
        if (frameStack.length == 1) {
            throw new YshError("can't pop the global frame");
        }
        frameStack.length = frameStack.length - 1;
        currentFrame = frameStack[$ - 1];
    }

    void enterLoop() {
        ++loopDepth;
    }

    void leaveLoop() {
        if (loopDepth == 0) {
            throw new YshError("can't leave a loop that is not active");
        }
        --loopDepth;
    }

    bool insideLoop() const {
        return loopDepth != 0;
    }

    private Cell lookupLocalOrGlobal(string name, ref Frame foundFrame, bool allowDynamic = false) {
        Cell cell;
        if (allowDynamic) {
            foreach_reverse (frame; frameStack)
                if (auto found = lookupFrame(frame, name, false, foundFrame)) return found;
        }
        cell = lookupFrame(currentFrame, name, false, foundFrame);
        if (cell !is null) {
            return cell;
        }

        if (currentFrame !is globalFrame) {
            cell = lookupFrame(globalFrame, name, false, foundFrame);
            if (cell !is null) return cell;
        }
        auto builtin = name in builtins.cells;
        if (builtin is null && name == "module-invoke") {
            import yshd.module_ysh : moduleInvokeValue;
            builtins.cells[name] = new Cell(moduleInvokeValue());
            builtin = name in builtins.cells;
        }
        if (builtin is null && name == "__sh_function__") {
            builtins.cells[name] = new Cell(Value.dictRef(builtins.shellFunctions));
            builtin = name in builtins.cells;
        }
        if (builtin is null) {
            import yshd.expr : builtinFunctionValue;
            auto value = builtinFunctionValue(name);
            if (value.kind == ValueKind.builtinFunctionValue) {
                builtins.cells[name] = new Cell(value);
                builtin = name in builtins.cells;
            }
        }
        return builtin is null ? null : *builtin;
    }

    private static bool validShellName(string name) {
        if (!name.length || !((name[0] >= 'a' && name[0] <= 'z') ||
                (name[0] >= 'A' && name[0] <= 'Z') || name[0] == '_')) return false;
        foreach (ch; name[1 .. $]) if (!((ch >= 'a' && ch <= 'z') ||
                (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_')) return false;
        return true;
    }

    private Cell lookupDynamicCell(string name, ref Frame foundFrame) {
        foreach_reverse (frame; frameStack)
            if (auto cell = lookupFrame(frame, name, false, foundFrame)) return cell;
        foundFrame = globalFrame;
        return null;
    }

    private Cell resolveNameOrRef(ref string name, ref Frame foundFrame, Cell cell) {
        string[] trail;
        bool[Cell] visited;
        while (cell !is null && cell.nameRef) {
            if (cell.shellUndefined) {
                if (options.get("strict_nameref"))
                    throw new FatalRuntimeError(format("nameref '%s' is undefined", name));
                return cell;
            }
            if (cell.value.kind != ValueKind.stringValue)
                throw new FatalRuntimeError("nameref must be a string");
            auto target = cell.value.stringValue;
            if (!validShellName(target)) {
                if (options.get("strict_nameref"))
                    throw new FatalRuntimeError(format("nameref '%s' contains invalid variable name '%s'", name, target));
                cell.nameRef = false;
                return cell;
            }
            if (cell in visited) {
                import std.array : join;
                throw new FatalRuntimeError("Circular nameref " ~ trail.join(" -> ") ~ " -> " ~ name);
            }
            visited[cell] = true;
            trail ~= name;
            name = target;
            // Each target uses dynamic scope, including a target created by a write.
            cell = lookupDynamicCell(name, foundFrame);
        }
        return cell;
    }

    private static void requireWritable(string name, Cell cell) {
        if (cell.readOnly) {
            throw new FatalRuntimeError(format("Can't assign to readonly value '%s'", name));
        }
    }
}

unittest {
    import std.array : replicate;
    auto mem = new Memory();
    auto line = "echo here\n";
    auto input = line ~ "# " ~ "x".replicate(1200) ~ "\ntrue";
    mem.registerSource(input, 19, "outer", true);
    auto first = mem.evalSource(input, "a");
    assert(first.ptr != input.ptr);
    foreach (i; 0 .. 12) {
        auto text = format("echo %s", i);
        mem.evalSource(text, "a");
    }
    assert(mem.sourceRoots.length == 14);
    auto again = mem.evalSource(input.dup.idup, "a".dup.idup);
    assert(again is first && mem.sourceRoots.length == 14);
    auto other = mem.evalSource(input, "b");
    assert(other.ptr != first.ptr && mem.sourceRoots.length == 15);
    auto later = input.length - 4;
    assert(mem.sourcePosition(input, later).line == 21);
    assert(mem.sourcePosition(first, later).label == "a");
    auto pos = mem.sourcePosition(other, later);
    assert(pos.label == "b" && pos.line == 3 && !pos.pathLabel);
    assert(!mem.evalSource("", "blank").length && mem.evalText.length == 14);
}

unittest {
    import std.array : replicate;
    foreach (kind; 0 .. 4) {
        auto mem = new Memory();
        auto data = "x".replicate(1536).dup;
        if (kind == 1) data[] = '\n';
        if (kind == 2) foreach (i; [0, 511, 512, 513, 1023, 1025, 1535]) data[i] = '\n';
        if (kind == 3) foreach (i; 0 .. data.length) data[i] = "aé中\n"[i % "aé中\n".length];
        const text = data.idup;
        mem.registerSource(text, 37, "trial", true);
        size_t line = 37, start;
        foreach (offset; 0 .. text.length + 1) {
            auto end = offset;
            while (end < text.length && text[end] != '\n') ++end;
            auto expect = SourcePosition("trial", line, text[start .. end],
                offset - start, 2, true, end < text.length);
            assert(mem.sourcePosition(text, offset, 2) == expect);
            auto lo = offset / 2;
            assert(mem.sourcePosition(text[lo .. $], offset - lo, 2) == expect);
            if (offset < text.length && text[offset] == '\n') { ++line; start = offset + 1; }
        }
    }
    auto mem = new Memory();
    auto source = "pre" ~ "x".replicate(520) ~ "\n" ~ "b".replicate(517);
    mem.registerSource(source, 5, "source", true);
    auto copy = source[3 .. $].dup.idup;
    mem.registerDerivedSource(copy, source, 3);
    foreach (i; 0 .. copy.length + 1)
        assert(mem.sourcePosition(copy, i) == mem.sourcePosition(source, i + 3));
    auto compressed = source[0 .. 10] ~ source[35 .. $];
    mem.registerDerivedSource(compressed, source, 0, [SourceGap(9, 25)]);
    foreach (i; 0 .. compressed.length + 1)
        assert(mem.sourcePosition(compressed, i) == mem.sourcePosition(source, i > 9 ? i + 25 : i));
    // Removing 12 bytes at 506 crosses the first marker. Removing a
    // second span takes out the LF and leaves the compressed EOF at 1024.
    auto twice = source[0 .. 506] ~ source[518 .. 522] ~ source[527 .. $];
    assert(twice.length == 1024);
    mem.registerDerivedSource(twice, source, 0, [SourceGap(505, 12), SourceGap(509, 5)]);
    foreach (i; 0 .. twice.length + 1) {
        auto original = i + (i >= 506 ? 12 : 0) + (i >= 510 ? 5 : 0);
        assert(mem.sourcePosition(twice, i) == mem.sourcePosition(source, original));
    }
}

unittest {
    auto mem = new Memory();
    mem.declareShellLocal("alias_name", null, NameRefFlag.set, '\0', '\0');
    auto holder = mem.rawCell("alias_name");
    bool rejected;
    try {
        mem.setShellVar("alias_name", Value.shellArray(new YshDict()));
    } catch (FatalRuntimeError error) {
        rejected = true;
    }
    assert(rejected && holder.nameRef && holder.shellUndefined);
    mem.setShellVar("alias_name", Value.str("target"));
    mem.setShellVar("alias_name", Value.str("created"));
    assert(mem.getGlobal("target").stringValue == "created");

    mem.declareShellLocal("bare", null, NameRefFlag.set, '\0', '\0');
    mem.declareShellLocal("bare", null, NameRefFlag.clear, '\0', '\0');
    mem.setGlobal("bare", Value.str("initialized by setglobal"));
    assert(mem.wordVariable("bare") == "initialized by setglobal");
}

unittest {
    auto mem = new Memory();

    mem.declareLocal("x", Value.integer(1));
    assert(mem.get("x").integerValue == 1);

    mem.setVar("x", Value.integer(2));
    assert(mem.get("x").integerValue == 2);

    mem.declareLocal("c", Value.integer(3), true);
    bool rejected;
    try {
        mem.setVar("c", Value.integer(4));
    } catch (YshError error) {
        rejected = true;
    }
    assert(rejected);

    auto captured = mem.currentFrame;
    mem.pushEnclosed(captured);
    assert(mem.get("x").integerValue == 2);

    // A declaration shadows an enclosed binding.
    mem.declareLocal("x", Value.integer(10));
    assert(mem.get("x").integerValue == 10);
    mem.popFrame();
    assert(mem.get("x").integerValue == 2);
}

unittest {
    auto mem = new Memory();
    mem.baseEnvironment.set("testPrefix_ENV", Value.str("inherited"));
    mem.setGlobal("testPrefix_Z", Value.str("global"));
    mem.setGlobal("testPrefix_A", Value.str("global"));
    assert(mem.shellVariableNamesStartingWith("testPrefix_") == ["testPrefix_A", "testPrefix_Z"]);

    mem.initializeShellEnvironment();
    mem.pushEnclosed(mem.globalFrame);
    mem.declareLocal("testPrefix_Z", Value.str("local"));
    assert(mem.shellVariableNamesStartingWith("testPrefix_") ==
        ["testPrefix_A", "testPrefix_ENV", "testPrefix_Z", "testPrefix_Z"]);
    mem.popFrame();
    assert(mem.unsetShellVariable("testPrefix_ENV"));
    assert(mem.shellVariableNamesStartingWith("testPrefix_") == ["testPrefix_A", "testPrefix_Z"]);
}

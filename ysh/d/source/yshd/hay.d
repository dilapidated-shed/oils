module yshd.hay;

import std.file : FileException, read;
import std.string : join, split, startsWith;

import yshd.eval_scope : EvalOptions;
import yshd.expr : EvaluatedArguments, ParseError;
import yshd.options : ShellOptions;
import yshd.program : YshCommand, parseProgram;
import yshd.state : Frame, Memory;
import yshd.value : FatalRuntimeError, UsageError, Value, ValueKind, YshDict, YshError, YshTypeError;

private final class HayDefinition {
    HayDefinition[string] children;
    string[] names;

    HayDefinition define(string name) {
        if (auto known = name in children) return *known;
        auto child = new HayDefinition();
        children[name] = child;
        names ~= name;
        return child;
    }

    string describe() {
        string[] entries;
        foreach (name; names) entries ~= name ~ " " ~ children[name].describe();
        return "(HayNode children:{" ~ entries.join(" ") ~ "})";
    }
}

/// Definitions and results belong to the interpreter, with distinct dynamic
/// stacks for resolving names and attaching evaluated child nodes.
final class HayState {
    private HayDefinition rootDefinition;
    private HayDefinition activeDefinition;
    private YshDict[] results;

    this() { reset(); }

    private static YshDict rootResult() {
        auto root = new YshDict();
        root.set("source", Value.nullValue());
        root.set("children", Value.list([]));
        return root;
    }

    private void reset() {
        rootDefinition = activeDefinition = new HayDefinition();
        results = [rootResult()];
    }

    bool resolves(string name) {
        return (name in activeDefinition.children) !is null;
    }

    @property bool collectingAttributes() const { return results.length > 1; }

    Value currentResult() { return Value.dictRef(results[0]); }

    private static YshCommand commandBlock(EvaluatedArguments arguments, bool literalRequired = false) {
        if (arguments.positional.length || (arguments.named !is null && arguments.named.length))
            throw new YshTypeError("Expected only a Hay block argument");
        if (!arguments.hasBlock || arguments.block.kind == ValueKind.nullValue) return null;
        if (arguments.block.kind != ValueKind.commandValue)
            throw new YshTypeError("Hay expected a Command block");
        auto block = cast(YshCommand)arguments.block.callableValue;
        if (block is null || (literalRequired && !block.isLiteralBlock))
            throw new FatalRuntimeError("Hay expected block literal, like { echo x }");
        return block;
    }

    private static bool isCodeNode(string name) {
        bool upper;
        foreach (ch; name) {
            if (ch >= 'a' && ch <= 'z') return false;
            if (ch >= 'A' && ch <= 'Z') upper = true;
        }
        return upper;
    }

    int runNode(Memory mem, string[] words, EvaluatedArguments arguments, bool explicitName = false) {
        if (!words.length) throw new UsageError("haynode expects a node name");
        auto block = commandBlock(arguments, true);
        if (words.length == 1 && block is null)
            throw new UsageError("expected at least 1 arg, or a literal block { }");
        auto typeName = words[0];
        auto node = new YshDict();
        node.set("type", Value.str(typeName));
        Value[] wordValues;
        foreach (word; words[1 .. $]) wordValues ~= Value.str(word);
        node.set("args", Value.list(wordValues));

        bool code = isCodeNode(typeName);
        if (code) {
            if (block is null) throw new UsageError("command node requires a literal block argument");
            foreach (key, value; block.sourceCode().dictValue) node.set(key, value);
        }

        results[$ - 1].get("children").listValue.items ~= Value.dictRef(node);
        if (!code && block !is null) {
            node.set("children", Value.list([]));
            auto previous = activeDefinition;
            if (!explicitName) activeDefinition = activeDefinition.children[typeName];
            results ~= node;
            scope (exit) {
                if (results[$ - 1] is node) {
                    --results.length;
                    activeDefinition = previous;
                }
            }
            EvalOptions options;
            options.toDict = true;
            node.set("attrs", block.evalValue(mem, options));
        }
        return 0;
    }

    Value evaluate(Memory mem, YshCommand block) {
        if (mem.runningHay)
            throw new FatalRuntimeError("Recursive 'hay eval' not allowed");

        auto options = mem.options.expand("_running_hay");
        foreach (number; mem.options.expand("ysh:all")) {
            auto name = ShellOptions.spec(number).name;
            // Literal blocks were accepted by the surrounding shell parser.
            // Hay changes execution options without reinterpreting their syntax.
            if (!block.isLiteralBlock || (!name.startsWith("parse_") && !name.startsWith("no_parse_")))
                options ~= number;
        }
        mem.options.push(options, true);
        mem.pushFrame(new Frame());
        auto savedResults = results;
        auto result = rootResult();
        results = [result];
        scope (exit) {
            // A top-level evaluation starts a fresh public result register.
            // An experiment inside a node must preserve the outer node stack.
            results = savedResults.length == 1 ? [rootResult()] : savedResults;
            mem.popFrame();
            mem.options.pop(options);
        }
        block.evalInCurrentFrame(mem);
        return Value.dictRef(result);
    }

    int run(Memory mem, string[] words, EvaluatedArguments arguments) {
        if (!words.length) throw new UsageError("hay expects define, eval, reset, or pp");
        auto action = words[0];
        if (action == "eval") {
            if (words.length != 2) throw new UsageError("hay eval expects a variable name");
            auto block = commandBlock(arguments);
            if (block is null) throw new UsageError("hay eval expects a block");
            auto name = words[1].startsWith(":") ? words[1][1 .. $] : words[1];
            if (!name.length) throw new UsageError("hay eval expects a variable name");
            mem.declareLocal(name, evaluate(mem, block));
        } else {
            if (arguments.hasBlock || arguments.positional.length ||
                    (arguments.named !is null && arguments.named.length))
                throw new UsageError("hay " ~ action ~ " does not take typed or block arguments");
            switch (action) {
            case "define":
                if (words.length == 1) throw new UsageError("define expected a name");
                foreach (word; words[1 .. $]) {
                    auto path = word.split("/");
                    foreach (part; path)
                        if (!part.length) throw new UsageError("Hay path parts can't be empty: " ~ word);
                    auto parent = rootDefinition;
                    foreach (part; path) parent = parent.define(part);
                }
                break;
            case "reset":
                reset();
                break;
            case "pp":
                mem.outputFile.writeln(rootDefinition.describe());
                break;
            default:
                throw new UsageError("hay expects define, eval, reset, or pp");
            }
        }
        return 0;
    }
}

Value parseHay(Memory mem, string path) {
    mem.requireImpure("Hay file reads");
    string source;
    try { source = cast(string)read(path); }
    catch (FileException error) { throw new YshTypeError(error.msg); }
    auto options = new ShellOptions(true);
    try { parseProgram(source, mem.returnMode, options); }
    catch (YshError error) { throw new YshTypeError("Failed to parse '" ~ path ~ "': " ~ error.msg); }
    mem.registerSource(source, 1, path, true);
    auto syntax = options.spliceSyntax();
    return Value.closure(ValueKind.commandValue, new YshCommand(source, mem, false, false, &syntax));
}

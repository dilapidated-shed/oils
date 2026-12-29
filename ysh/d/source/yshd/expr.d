module yshd.expr;

import std.bigint : BigInt, toDecimalString;
import std.conv : to;
import std.algorithm.mutation : reverse;
import std.algorithm.sorting : sort;
import std.array : array, join;
import std.format : format;
import std.string : endsWith, indexOf, lastIndexOf, replace, split,
    startsWith, strip, stripLeft, stripRight;
import std.uni : toLower, toUpper;

import yshd.lexer : HereDocumentPolicy, Lexer, Token, TokenKind, asciiDigit, characterId;
import yshd.func_proc : YshFunction;
import yshd.type_objects : YshTypeIndexFunction;
import yshd.state : Memory, ReturnMode, Frame, SourcePosition;
import yshd.debug_frame : DebugFrame, DebugScope;
import yshd.options : ShellOptions, SpliceSyntax;
import yshd.eval_scope : EvalOptions, parseEvalOptions, withEvalBindings;
import yshd.braces : BraceWordPart;
import yshd.program : CaptureBoundaries;
import yshd.syntax_tree : CaptureSyntaxParser, SyntaxNode, SyntaxField, completeSyntax, syntaxCommandList,
    syntaxFullDoubleQuote, syntaxPrefixedSingleQuote, syntaxWord;
import yshd.io_ysh : encodeDataValue, WriteEncoding, DataEncodeError, dataOptions;
import yshd.value : Value, ValueKind, YshDict, YshObject, YshError, YshTypeError, StructuredError, FatalRuntimeError,
    exactlyEqual, kindName, stringify, toBool;

class ParseError : YshError {
    this(string message) {
        super(message, 2);
    }
}

private enum CompareOp {
    less,
    greater,
    lessEqual,
    greaterEqual,
    exactEqual,
    notExactEqual,
    approximateEqual,
    contains,
    notContains,
    regexMatch,
    notRegexMatch,
    globMatch,
    notGlobMatch,
    identical,
    notIdentical,
}

private enum NumericKind {
    integer,
    floating,
}

private struct Numeric {
    NumericKind kind;
    BigInt integerValue;
    double floatValue;
}

private bool consumeDecimalIntPart(string s, ref size_t position) {
    if (position >= s.length || !asciiDigit(s[position])) {
        return false;
    }
    ++position;
    while (position < s.length) {
        if (asciiDigit(s[position])) {
            ++position;
            continue;
        }
        if (s[position] == '_' && position + 1 < s.length && asciiDigit(s[position + 1])) {
            position += 2;
            continue;
        }
        break;
    }
    return true;
}

private bool looksLikeYshInt(string input) {
    auto s = strip(input);
    if (s.length == 0) {
        return false;
    }
    size_t position;
    if (s[position] == '-') {
        ++position;
    }
    if (!consumeDecimalIntPart(s, position)) {
        return false;
    }
    return position == s.length;
}

private bool looksLikeYshFloat(string input) {
    auto s = strip(input);
    if (s.length == 0) {
        return false;
    }
    size_t position;
    if (s[position] == '-') {
        ++position;
    }
    if (!consumeDecimalIntPart(s, position)) {
        return false;
    }

    if (position < s.length && s[position] == '.') {
        ++position;
        if (!consumeDecimalIntPart(s, position)) {
            return false;
        }
    }

    if (position < s.length && (s[position] == 'e' || s[position] == 'E')) {
        ++position;
        if (position < s.length && (s[position] == '+' || s[position] == '-')) {
            ++position;
        }
        auto exponentStart = position;
        while (position < s.length && asciiDigit(s[position])) {
            ++position;
        }
        if (position == exponentStart) {
            return false;
        }
    }

    return position == s.length;
}

private Numeric convertToNumber(Value value) {
    final switch (value.kind) {
    case ValueKind.integer:
        return Numeric(NumericKind.integer, value.integerValue, 0.0);
    case ValueKind.floating:
        return Numeric(NumericKind.floating, BigInt(0), value.floatValue);
    case ValueKind.stringValue:
        if (looksLikeYshInt(value.stringValue)) {
            auto cleaned = strip(value.stringValue).replace("_", "");
            return Numeric(NumericKind.integer, BigInt(cleaned), 0.0);
        }
        if (looksLikeYshFloat(value.stringValue)) {
            auto cleaned = strip(value.stringValue).replace("_", "");
            return Numeric(NumericKind.floating, BigInt(0), parseFloating(cleaned));
        }
        throw new YshTypeError("expected Int, Float, or numeric Str");
    case ValueKind.nullValue:
    case ValueKind.boolean:
    case ValueKind.list:
    case ValueKind.dict:
    case ValueKind.sliceValue:
    case ValueKind.rangeValue:
    case ValueKind.functionValue:
    case ValueKind.procValue:
    case ValueKind.placeValue:
    case ValueKind.eggexValue:
    case ValueKind.matchValue:
    case ValueKind.expressionValue:
    case ValueKind.commandValue:
    case ValueKind.objectValue:
    case ValueKind.builtinFunctionValue:
    case ValueKind.builtinProcValue:
    case ValueKind.boundFunctionValue:
    case ValueKind.bashArrayValue:
    case ValueKind.bashAssocValue:
    case ValueKind.stdinValue:
    case ValueKind.frameValue:
    case ValueKind.debugFrameValue:
        throw new YshTypeError(format("expected Int, Float, or numeric Str, got %s", value.kind));
    }
}

private double parseFloating(string text) {
    import core.stdc.stdlib : strtod;
    import std.string : toStringz;
    // YSH permits overflow to infinity and underflow to signed zero.
    return strtod(text.toStringz(), null);
}

private BigInt convertToInt(Value value) {
    final switch (value.kind) {
    case ValueKind.integer:
        return value.integerValue;
    case ValueKind.stringValue:
        if (looksLikeYshInt(value.stringValue)) {
            return BigInt(strip(value.stringValue).replace("_", ""));
        }
        throw new YshTypeError("expected Int or integer Str");
    case ValueKind.nullValue:
    case ValueKind.boolean:
    case ValueKind.floating:
    case ValueKind.list:
    case ValueKind.dict:
    case ValueKind.sliceValue:
    case ValueKind.rangeValue:
    case ValueKind.functionValue:
    case ValueKind.procValue:
    case ValueKind.placeValue:
    case ValueKind.eggexValue:
    case ValueKind.matchValue:
    case ValueKind.expressionValue:
    case ValueKind.commandValue:
    case ValueKind.objectValue:
    case ValueKind.builtinFunctionValue:
    case ValueKind.builtinProcValue:
    case ValueKind.boundFunctionValue:
    case ValueKind.bashArrayValue:
    case ValueKind.bashAssocValue:
    case ValueKind.stdinValue:
    case ValueKind.frameValue:
    case ValueKind.debugFrameValue:
        throw new YshTypeError("expected Int or integer Str");
    }
}

private double bigintToDouble(BigInt value) {
    return to!double(toDecimalString(value));
}

private Value numericBinary(string op, Value left, Value right) {
    auto a = convertToNumber(left);
    auto b = convertToNumber(right);

    if (a.kind == NumericKind.integer && b.kind == NumericKind.integer) {
        switch (op) {
        case "+":
            return Value.integer(a.integerValue + b.integerValue);
        case "-":
            return Value.integer(a.integerValue - b.integerValue);
        case "*":
            return Value.integer(a.integerValue * b.integerValue);
        case "/":
            if (b.integerValue == 0) {
                throw new YshError("Divide by zero");
            }
            return Value.floating(bigintToDouble(a.integerValue) / bigintToDouble(b.integerValue));
        default:
            assert(false, "unknown numeric operator");
        }
    }

    auto af = a.kind == NumericKind.integer ? bigintToDouble(a.integerValue) : a.floatValue;
    auto bf = b.kind == NumericKind.integer ? bigintToDouble(b.integerValue) : b.floatValue;
    switch (op) {
    case "+":
        return Value.floating(af + bf);
    case "-":
        return Value.floating(af - bf);
    case "*":
        return Value.floating(af * bf);
    case "/":
        if (bf == 0.0) {
            throw new YshError("Divide by zero");
        }
        return Value.floating(af / bf);
    default:
        assert(false, "unknown numeric operator");
    }
}

private BigInt exponent(BigInt base, BigInt power) {
    if (power < 0) {
        throw new YshError("Exponent can't be a negative number");
    }

    BigInt result = 1;
    BigInt factor = base;
    BigInt remaining = power;
    while (remaining != 0) {
        if ((remaining % 2) != 0) {
            result *= factor;
        }
        remaining /= 2;
        if (remaining != 0) {
            factor *= factor;
        }
    }
    return result;
}

private Value intBinary(string op, Value left, Value right) {
    auto a = convertToInt(left);
    auto b = convertToInt(right);

    switch (op) {
    case "//":
        if (b == 0) {
            throw new YshError("Divide by zero");
        }
        // D BigInt division, like YSH mops.Div, truncates toward zero.
        return Value.integer(a / b);
    case "%":
        if (b == 0) {
            throw new YshError("Divide by zero");
        }
        if (b < 0) {
            throw new YshError("Divisor can't be negative");
        }
        return Value.integer(a % b);
    case "**":
        return Value.integer(exponent(a, b));
    case "&":
        return Value.integer(a & b);
    case "|":
        return Value.integer(a | b);
    case "^":
        return Value.integer(a ^ b);
    case "<<":
    case ">>":
        if (b < 0) {
            throw new YshError(
                op == "<<" ? "Can't left shift by negative number"
                           : "Can't right shift by negative number");
        }
        long count;
        try {
            count = to!long(toDecimalString(b));
        } catch (Exception error) {
            throw new YshError("shift count is too large");
        }
        return Value.integer(
            op == "<<" ? (a << cast(size_t)count)
                       : (a >> cast(size_t)count));
    default:
        assert(false, "unknown integer operator");
    }
}

private Value concat(Value left, Value right) {
    if (left.kind == ValueKind.stringValue && right.kind == ValueKind.stringValue) {
        return Value.str(left.stringValue ~ right.stringValue);
    }
    if (left.kind == ValueKind.list && right.kind == ValueKind.list) {
        Value[] items = left.listValue.items.dup;
        items ~= right.listValue.items;
        return Value.list(items);
    }
    if (left.kind == ValueKind.dict && right.kind == ValueKind.dict) {
        auto result = Value.dict();
        foreach (key, value; left.dictValue) {
            result.dictValue.set(key, value);
        }
        foreach (key, value; right.dictValue) {
            result.dictValue.set(key, value);
        }
        return result;
    }
    throw new YshTypeError("Expected Str ++ Str, List ++ List, or Dict ++ Dict");
}

private bool numericCompare(string op, Value left, Value right) {
    auto a = convertToNumber(left);
    auto b = convertToNumber(right);

    if (a.kind == NumericKind.integer && b.kind == NumericKind.integer) {
        switch (op) {
        case "<":
            return a.integerValue < b.integerValue;
        case ">":
            return a.integerValue > b.integerValue;
        case "<=":
            return a.integerValue <= b.integerValue;
        case ">=":
            return a.integerValue >= b.integerValue;
        default:
            assert(false, "unknown comparison operator");
        }
    }

    auto af = a.kind == NumericKind.integer ? bigintToDouble(a.integerValue) : a.floatValue;
    auto bf = b.kind == NumericKind.integer ? bigintToDouble(b.integerValue) : b.floatValue;
    switch (op) {
    case "<":
        return af < bf;
    case ">":
        return af > bf;
    case "<=":
        return af <= bf;
    case ">=":
        return af >= bf;
    default:
        assert(false, "unknown comparison operator");
    }
}

abstract class Expr {
    abstract Value eval(Memory mem);
}

/// Values retain the defining lexical and module frames, while streams,
/// special arguments, status and options belong to the evaluating shell.
class YshExpression {
    private Expr expression;
    private Frame captured;
    private Frame moduleFrame;
    this(Expr expression, Memory mem) {
        this.expression = expression;
        captured = mem.currentFrame;
        moduleFrame = mem.globalFrame;
    }
    Value eval(Memory mem, EvalOptions options = EvalOptions.init) {
        auto previousGlobal = mem.setActiveGlobalFrame(moduleFrame);
        mem.pushEnclosed(captured);
        scope (exit) { mem.popFrame(); mem.setActiveGlobalFrame(previousGlobal); }
        auto optionNumbers = mem.options.pushExpression();
        scope (exit) mem.options.pop(optionNumbers);
        return withEvalBindings(mem, options, () { return expression.eval(mem); });
    }
}

private class ExpressionClosureExpr : Expr {
    Expr expression;
    bool quoted;
    this(Expr expression, bool quoted = false) {
        this.expression = expression;
        this.quoted = quoted;
    }
    override Value eval(Memory mem) {
        return Value.closure(ValueKind.expressionValue, new YshExpression(expression, mem));
    }
}

private class CommandClosureExpr : Expr {
    private string command_;
    private SpliceSyntax spliceSyntax_;
    private SyntaxNode syntax_;

    this(string command, SpliceSyntax spliceSyntax, SyntaxNode syntax) {
        command_ = command;
        spliceSyntax_ = spliceSyntax;
        syntax_ = syntax;
    }
    override Value eval(Memory mem) {
        import yshd.program : YshCommand;
        return Value.closure(ValueKind.commandValue,
            new YshCommand(command_, mem, false, false, &spliceSyntax_, HereDocumentPolicy.disallow));
    }
}

private class LiteralExpr : Expr {
    private Value value_;

    this(Value value) {
        value_ = value;
    }

    override Value eval(Memory mem) {
        return value_.literalCopy();
    }
}


private class ShellParameterExpr : Expr {
    char name;
    this(char name) { this.name = name; }
    override Value eval(Memory mem) { return Value.str(mem.simpleShellVariable(name)); }
}

private class DoubleQuotedExpr : Expr {
    private string content_;
    private SpliceSyntax spliceSyntax_;
    private bool quotedExpression_;

    this(string content, SpliceSyntax spliceSyntax, bool quotedExpression = false) {
        content_ = content;
        spliceSyntax_ = spliceSyntax;
        quotedExpression_ = quotedExpression;
    }

    override Value eval(Memory mem) {
        import yshd.program : evaluateDoubleQuotedExpression;
        return Value.str(evaluateDoubleQuotedExpression(content_, mem, &spliceSyntax_,
            HereDocumentPolicy.disallow, quotedExpression_));
    }
}

private class CommandSubstitutionExpr : Expr {
    private string command_;
    private SpliceSyntax spliceSyntax_;
    private bool split_;
    private SyntaxNode syntax_;

    this(string command, SpliceSyntax spliceSyntax, bool split, SyntaxNode syntax) {
        command_ = command;
        spliceSyntax_ = spliceSyntax;
        split_ = split;
        syntax_ = syntax;
    }
    override Value eval(Memory mem) {
        import yshd.program : evaluateCommandSubstitution, evaluateSplitCommandSubstitution;
        if (!split_) return Value.str(evaluateCommandSubstitution(command_, mem, &spliceSyntax_, HereDocumentPolicy.disallow));
        Value[] values;
        foreach (word; evaluateSplitCommandSubstitution(command_, mem, &spliceSyntax_, HereDocumentPolicy.disallow))
            values ~= Value.str(word);
        return Value.list(values);
    }
}

private class ShellArrayExpr : Expr {
    private string words_;
    private SpliceSyntax spliceSyntax_;

    this(string words, SpliceSyntax spliceSyntax) {
        words_ = words;
        spliceSyntax_ = spliceSyntax;
    }
    override Value eval(Memory mem) {
        import yshd.program : evaluateShellWords;
        Value[] values;
        foreach (word; evaluateShellWords(words_, mem, &spliceSyntax_)) values ~= Value.str(word);
        return Value.list(values);
    }
}

// Check the stream value, not the spelling of the expression. An ordinary
// object may have a property called stdin, and a saved alias may have any name.
private Value checkedLookup(Value result, Memory mem) {
    if (result.kind == ValueKind.stdinValue) mem.requireImpure("Standard input references");
    return result;
}

private class VariableExpr : Expr {
    private string name_;

    this(string name) {
        name_ = name;
    }

    override Value eval(Memory mem) {
        if (mem.getCell(name_) is null && builtinFunctionName(name_))
            return Value.builtin(new YshNativeFunction(name_));
        return checkedLookup(mem.get(name_), mem);
    }

    Value evalLeft(Memory mem, AssignmentScope assignmentScope) {
        return assignmentScope == AssignmentScope.global
            ? mem.getGlobal(name_)
            : mem.getLocal(name_);
    }
}

private class PlaceExpr : Expr {
    string name;
    this(string name) { this.name = name; }
    override Value eval(Memory mem) {
        import yshd.state : FramePlace;
        return Value.place(new FramePlace(mem.currentFrame, name));
    }
}

private class EggexExpr : Expr {
    import yshd.eggex : Eggex;
    Eggex pattern;
    private SyntaxNode syntax_;
    this(Eggex pattern, SyntaxNode syntax) {
        this.pattern = pattern;
        syntax_ = syntax;
    }
    override Value eval(Memory mem) { return Value.eggex(pattern.bind(mem)); }
}

private class DictExpr : Expr {
    private Expr[] keys_;
    private Expr[] values_;

    this(Expr[] keys, Expr[] values) {
        keys_ = keys;
        values_ = values;
    }

    override Value eval(Memory mem) {
        auto result = Value.dict();
        foreach (index, keyExpr; keys_) {
            auto key = dictKey(keyExpr.eval(mem));
            result.dictValue.set(key, values_[index].eval(mem));
        }
        return result;
    }
}

private long listIndex(Value index) {
    auto integer = convertToInt(index);
    try {
        return to!long(toDecimalString(integer));
    } catch (Exception error) {
        throw new YshTypeError("List index should fit in an Int");
    }
}

private string dictKey(Value index) {
    if (index.kind != ValueKind.stringValue) {
        throw new YshTypeError("Dict index should be Str");
    }
    return index.stringValue;
}


private long bigIntToLong(BigInt integer, string description) {
    try {
        return to!long(toDecimalString(integer));
    } catch (Exception error) {
        throw new YshTypeError(description);
    }
}

private long normalizeIndex(long index, size_t length) {
    auto n = cast(long)length;
    return index < 0 ? index + n : index;
}

private long normalizeSliceBound(long bound, size_t length) {
    auto n = cast(long)length;
    auto result = bound < 0 ? bound + n : bound;
    if (result < 0) {
        return 0;
    }
    if (result > n) {
        return n;
    }
    return result;
}

private Value requireIndexMethod(YshObject object) {
    auto prototype = object.prototype;
    auto method = prototype is null ? null : prototype.properties.find("__index__");
    if (method !is null && (method.kind == ValueKind.functionValue ||
            method.kind == ValueKind.builtinFunctionValue))
        return *method;
    throw new YshTypeError("Obj has no index method");
}

private Value subscriptGet(Value object, Value index, Memory mem) {
    final switch (object.kind) {
    case ValueKind.stringValue:
        if (index.kind == ValueKind.sliceValue) {
            auto lower = index.sliceHasLower
                ? normalizeSliceBound(index.sliceLower, object.stringValue.length)
                : 0;
            auto upper = index.sliceHasUpper
                ? normalizeSliceBound(index.sliceUpper, object.stringValue.length)
                : cast(long)object.stringValue.length;
            if (upper < lower) {
                upper = lower;
            }
            return Value.str(object.stringValue[
                cast(size_t)lower .. cast(size_t)upper]);
        }

        if (index.kind != ValueKind.integer)
            throw new YshTypeError("Str index expected Int or Slice");
        auto i = normalizeIndex(
            bigIntToLong(index.integerValue, "Str index expected Int"), object.stringValue.length);
        if (i < 0 || i >= object.stringValue.length) {
            throw new YshError("index out of range");
        }
        return Value.str(object.stringValue[
            cast(size_t)i .. cast(size_t)i + 1]);

    case ValueKind.list:
        if (index.kind == ValueKind.sliceValue) {
            auto lower = index.sliceHasLower
                ? normalizeSliceBound(index.sliceLower, object.listValue.length)
                : 0;
            auto upper = index.sliceHasUpper
                ? normalizeSliceBound(index.sliceUpper, object.listValue.length)
                : cast(long)object.listValue.length;
            if (upper < lower) {
                upper = lower;
            }
            return Value.list(object.listValue.items[
                cast(size_t)lower .. cast(size_t)upper].dup);
        }

        auto i = normalizeIndex(listIndex(index), object.listValue.length);
        if (i < 0 || i >= object.listValue.length) {
            throw new YshError("List index out of range");
        }
        return object.listValue.items[cast(size_t)i];

    case ValueKind.dict:
        auto key = dictKey(index);
        auto found = object.dictValue.find(key);
        if (found is null) {
            throw new YshError(format("Dict key not found: '%s'", key));
        }
        return *found;

    case ValueKind.objectValue:
        return invokeFunction(requireIndexMethod(object.objectValue), [object, index], null, mem);

    case ValueKind.nullValue:
    case ValueKind.boolean:
    case ValueKind.integer:
    case ValueKind.floating:
    case ValueKind.sliceValue:
    case ValueKind.rangeValue:
    case ValueKind.functionValue:
    case ValueKind.procValue:
    case ValueKind.placeValue:
    case ValueKind.eggexValue:
    case ValueKind.matchValue:
    case ValueKind.expressionValue:
    case ValueKind.commandValue:
    case ValueKind.builtinFunctionValue:
    case ValueKind.builtinProcValue:
    case ValueKind.boundFunctionValue:
    case ValueKind.bashArrayValue:
    case ValueKind.bashAssocValue:
    case ValueKind.stdinValue:
    case ValueKind.frameValue:
    case ValueKind.debugFrameValue:
        throw new YshTypeError("obj[index] expected Str, List, or Dict");
    }
}

private class SliceExpr : Expr {
    private Expr lower_;
    private Expr upper_;

    this(Expr lower, Expr upper) {
        lower_ = lower;
        upper_ = upper;
    }

    override Value eval(Memory mem) {
        bool hasLower = lower_ !is null;
        bool hasUpper = upper_ !is null;
        long lower;
        long upper;

        if (hasLower) {
            lower = bigIntToLong(
                convertToInt(lower_.eval(mem)), "Slice begin should be Int");
        }
        if (hasUpper) {
            upper = bigIntToLong(
                convertToInt(upper_.eval(mem)), "Slice end should be Int");
        }
        return Value.slice(hasLower, lower, hasUpper, upper);
    }
}

private class RangeExpr : Expr {
    private Expr lower_;
    private Expr upper_;
    private bool closed_;

    this(Expr lower, Expr upper, bool closed) {
        lower_ = lower;
        upper_ = upper;
        closed_ = closed;
    }

    override Value eval(Memory mem) {
        auto lower = bigIntToLong(
            convertToInt(lower_.eval(mem)), "Range begin should be Int");
        auto upper = bigIntToLong(
            convertToInt(upper_.eval(mem)), "Range end should be Int");
        if (closed_) {
            ++upper;
        }
        return Value.range(lower, upper);
    }
}

private class SubscriptExpr : Expr {
    private Expr object_;
    private Expr index_;

    this(Expr object, Expr index) {
        object_ = object;
        index_ = index;
    }

    override Value eval(Memory mem) {
        auto object = object_.eval(mem);
        auto index = index_.eval(mem);
        return checkedLookup(subscriptGet(object, index, mem), mem);
    }
}

private class AttributeExpr : Expr {
    private Expr object_;
    private string name_;

    this(Expr object, string name) {
        object_ = object;
        name_ = name;
    }

    override Value eval(Memory mem) {
        auto object = object_.eval(mem);
        if (object.kind == ValueKind.objectValue)
            return checkedLookup(objectAttribute(object, name_, false), mem);
        if (object.kind == ValueKind.dict) {
            auto found = object.dictValue.find(name_);
            if (found !is null) return checkedLookup(*found, mem);
            throw new YshError(format("Dict key not found: '%s'", name_));
        }
        if (valueMethodExists(object.kind, name_, false))
            return Value.bound(new YshBoundMethod(object, name_));
        throw new YshTypeError("value has no attribute '" ~ name_ ~ "'");
    }
}

private struct CallArgument {
    Expr expression;
    bool named;
    bool dedicatedBind;
    string name;
    string spread;
}

struct EvaluatedArguments {
    Value[] positional;
    YshDict named;
    Value block;
    bool hasBlock;
}

/// Function calls and command typed arguments share one grammar and one
/// left-to-right evaluator. Parsing never evaluates an argument or spread.
class ParsedArguments {
    // A named argument can precede a positional one. Keep a single
    // sequence until evaluation so an earlier failure stops later effects.
    private CallArgument[] items_;
    private Expr block_;
    private bool lazy_;
    private size_t syntaxSemicolons_;

    Expr singleExpression() {
        if (items_.length != 1 || items_[0].spread || items_[0].named || block_ !is null)
            throw new ParseError("typed return expects exactly one positional argument");
        return items_[0].expression;
    }

    EvaluatedArguments eval(Memory mem) {
        auto optionNumbers = mem.options.pushExpression();
        scope (exit) mem.options.pop(optionNumbers);
        EvaluatedArguments result;
        result.named = new YshDict();
        foreach (argument; items_) {
            auto value = lazy_ ?
                Value.closure(ValueKind.expressionValue, new YshExpression(argument.expression, mem)) :
                argument.expression.eval(mem);
            if (!argument.spread) {
                if (argument.named) result.named.set(argument.name, value);
                else result.positional ~= value;
            } else if (argument.named) {
                if (value.kind != ValueKind.dict)
                    throw new YshTypeError("named " ~ argument.spread ~ " spread requires Dict");
                foreach (key, item; value.dictValue) result.named.set(key, checkedLookup(item, mem));
            } else {
                if (value.kind != ValueKind.list)
                    throw new YshTypeError("positional " ~ argument.spread ~ " spread requires List");
                if (mem.pureEvaluation)
                    foreach (item; value.listValue.items) checkedLookup(item, mem);
                result.positional ~= value.listValue.items;
            }
        }
        if (block_ !is null) {
            result.hasBlock = true;
            result.block = block_.eval(mem);
        }
        return result;
    }
}

enum builtinFunctionNames = [
    "identity", "len", "abs", "max", "min", "get", "getVar", "shvarGet", "setVar", "type",
    "int", "float", "str", "bool", "glob", "list", "keys", "values",
    "join", "floatsEqual", "strcmp", "_group", "_match", "_start", "_end", "toJson",
    "toJson8", "fromJson", "fromJson8", "parseCommand", "split", "shSplit",
    "maybe", "Object", "prototype", "propView", "dict", "first", "rest", "eval", "evalExpr",
    "bindFrame", "_hay", "parseHay", "evalHay"
];

private bool builtinFunctionName(string name) {
    foreach (candidate; builtinFunctionNames) if (name == candidate) return true;
    return false;
}

private Value callBuiltinFunction(string name, Value[] arguments,
        YshDict namedArguments, Memory mem) {
    if (name == "_hay") return mem.hayState().currentResult();
    if (name == "parseHay" || name == "evalHay") {
        bool parse = name == "parseHay";
        if ((namedArguments !is null && namedArguments.length) || arguments.length != 1 ||
                arguments[0].kind != (parse ? ValueKind.stringValue : ValueKind.commandValue))
            throw new YshTypeError(name ~ "() expects one " ~ (parse ? "Str" : "Command"));
        if (parse) {
            import yshd.hay : parseHay;
            return parseHay(mem, arguments[0].stringValue);
        }
        import yshd.program : YshCommand;
        return mem.hayState().evaluate(mem, cast(YshCommand)arguments[0].callableValue);
    }
    if (name == "eval" || name == "evalExpr") {
        bool command = name == "eval";
        if (arguments.length != 1 || arguments[0].kind !=
                (command ? ValueKind.commandValue : ValueKind.expressionValue))
            throw new YshTypeError(name ~ "() expects one " ~ (command ? "Command" : "Expr"));
        auto options = parseEvalOptions(namedArguments, command);
        auto previous = mem.pureEvaluation;
        mem.pureEvaluation = true;
        scope (exit) mem.pureEvaluation = previous;
        if (command) {
            import yshd.program : YshCommand;
            return (cast(YshCommand)arguments[0].callableValue).evalValue(mem, options);
        }
        return (cast(YshExpression)arguments[0].callableValue).eval(mem, options);
    }

    if (namedArguments !is null && namedArguments.length != 0 &&
            name != "toJson" && name != "toJson8" && name != "setVar") {
        throw new YshTypeError(format("%s() does not accept named arguments yet", name));
    }

    if (name == "Object") {
        if (arguments.length != 2 || arguments[1].kind != ValueKind.dict ||
                (arguments[0].kind != ValueKind.nullValue && arguments[0].kind != ValueKind.objectValue))
            throw new YshTypeError("Object() expects Obj or Null prototype and Dict properties");
        return Value.object(new YshObject(arguments[0].kind == ValueKind.nullValue ? null
            : arguments[0].objectValue, arguments[1].dictValue));
    }
    if (name == "prototype" || name == "propView" || name == "first" || name == "rest") {
        if (arguments.length != 1 || arguments[0].kind != ValueKind.objectValue)
            throw new YshTypeError(name ~ "() expects Obj");
        auto object = arguments[0].objectValue;
        if (name == "propView" || name == "first") return Value.dictRef(object.properties);
        return object.prototype is null ? Value.nullValue() : Value.object(object.prototype);
    }
    if (name == "dict") {
        if (arguments.length != 1) throw new YshTypeError("dict() expects Dict, Obj, or BashAssoc");
        if (arguments[0].kind == ValueKind.dict) return Value.dictRef(arguments[0].dictValue.shallowCopy());
        if (arguments[0].kind == ValueKind.objectValue) return Value.dictRef(arguments[0].objectValue.properties.shallowCopy());
        if (arguments[0].kind == ValueKind.bashAssocValue)
            return Value.dictRef(arguments[0].shellContainer.shallowCopy());
        if (arguments[0].kind == ValueKind.frameValue) {
            auto values = new YshDict();
            foreach (key, cell; arguments[0].frameValue.cells) values.set(key, cell.value);
            return Value.dictRef(values);
        }
        throw new YshTypeError("dict() expects Dict, Obj, or BashAssoc");
    }
    if (name == "bindFrame") {
        if (arguments.length != 2 || arguments[0].kind != ValueKind.commandValue ||
                arguments[1].kind != ValueKind.frameValue)
            throw new YshTypeError("bindFrame() expects Command and Frame");
        import yshd.program : YshCommand;
        auto command = cast(YshCommand)arguments[0].callableValue;
        return Value.closure(ValueKind.commandValue, command.bindFrame(arguments[1].frameValue));
    }

    switch (name) {
    case "split": case "shSplit":
        if (arguments.length < 1 || arguments.length > 2 || arguments[0].kind != ValueKind.stringValue ||
                (arguments.length == 2 && arguments[1].kind != ValueKind.stringValue))
            throw new YshTypeError(name ~ "() expects a Str and optional Str IFS");
        string ifs = " \t\n";
        if (arguments.length == 2) ifs = arguments[1].stringValue;
        else if (auto cell = mem.findDynamicCell("IFS")) {
            if (cell.value.kind != ValueKind.stringValue) throw new YshTypeError("IFS should be Str");
            ifs = cell.value.stringValue;
        }
        import yshd.split : splitWords;
        Value[] words;
        foreach (word; splitWords(arguments[0].stringValue, ifs)) words ~= Value.str(word);
        return Value.list(words);
    case "maybe":
        if (arguments.length != 1 || (arguments[0].kind != ValueKind.stringValue && arguments[0].kind != ValueKind.nullValue))
            throw new YshTypeError("maybe() expects Str or Null");
        return Value.list(arguments[0].kind == ValueKind.nullValue || !arguments[0].stringValue.length ? [] : [arguments[0]]);
    case "parseCommand":
        if (arguments.length != 1 || arguments[0].kind != ValueKind.stringValue)
            throw new YshTypeError("parseCommand() expects one Str");
        import yshd.program : parseProgram, YshCommand;
        try { parseProgram(arguments[0].stringValue, ReturnMode.shell, mem.options); }
        catch (ParseError error) {
            mem.errorFile.writeln("ysh-d: ", error.msg);
            throw new StructuredError(3, "Syntax error in parseCommand()", new YshDict());
        }
        return Value.closure(ValueKind.commandValue, new YshCommand(arguments[0].stringValue, mem));
    case "floatsEqual":
        if (arguments.length != 2 || arguments[0].kind != ValueKind.floating || arguments[1].kind != ValueKind.floating)
            throw new YshTypeError("floatsEqual() expects two Float arguments");
        return Value.boolean(arguments[0].floatValue == arguments[1].floatValue);
    case "join":
        if (arguments.length < 1 || arguments.length > 2 || arguments[0].kind != ValueKind.list)
            throw new YshTypeError("join() expects List and optional Str delimiter");
        auto delimiter = arguments.length == 2 ? requireString(arguments[1], "join delimiter should be Str") : "";
        string[] parts;
        foreach (item; arguments[0].listValue.items) parts ~= stringify(item);
        return Value.str(parts.join(delimiter));
    case "fromJson":
    case "fromJson8":
        import yshd.data_decode : decodeDataValue, DataDecodeError;
        if (arguments.length != 1) throw new YshTypeError(name ~ "() expects one Str argument");
        auto source = requireString(arguments[0], name ~ "() expects a Str");
        try { return decodeDataValue(source, name == "fromJson8"); }
        catch (DataDecodeError error) {
            auto properties = new YshDict();
            properties.set("start_pos", Value.integer(cast(long)error.startPosition));
            properties.set("end_pos", Value.integer(cast(long)error.endPosition));
            throw new StructuredError(4, error.msg, properties);
        }
    case "toJson":
    case "toJson8":
        if (arguments.length != 1) throw new YshTypeError(name ~ "() expects one argument");
        auto options = dataOptions(namedArguments, 0);
        try {
            return Value.str(encodeDataValue(arguments[0],
                name == "toJson" ? WriteEncoding.json : WriteEncoding.j8,
                options.space, options.typeErrors));
        } catch (DataEncodeError error) {
            throw new StructuredError(4, error.msg, new YshDict());
        }
    case "_match":
    case "_group":
    case "_start":
    case "_end":
        if (arguments.length != 1) throw new YshTypeError(name ~ "() expects one argument");
        auto match = mem.regexMatch;
        if (match is null) throw new YshError("No regex capture groups");
        return match.capture(arguments[0], name == "_match" ? "group" : name[1 .. $]);
    case "identity":
        if (arguments.length != 1) {
            throw new YshTypeError("identity() expects one argument");
        }
        return arguments[0];

    case "len":
        if (arguments.length != 1) {
            throw new YshTypeError("len() expects one argument");
        }
        switch (arguments[0].kind) {
        case ValueKind.stringValue:
            return Value.integer(cast(long)arguments[0].stringValue.length);
        case ValueKind.list:
            return Value.integer(cast(long)arguments[0].listValue.length);
        case ValueKind.dict:
            return Value.integer(cast(long)arguments[0].dictValue.length);
        default:
            throw new YshTypeError("len() expects Str, List, or Dict");
        }

    case "abs":
        if (arguments.length != 1) {
            throw new YshTypeError("abs() expects one argument");
        }
        auto number = convertToNumber(arguments[0]);
        if (number.kind == NumericKind.integer) {
            return Value.integer(number.integerValue < 0
                ? -number.integerValue : number.integerValue);
        }
        return Value.floating(number.floatValue < 0.0
            ? -number.floatValue : number.floatValue);

    case "max":
    case "min":
        if (arguments.length == 0) {
            throw new YshTypeError(name ~ "() expects at least one argument");
        }
        auto best = arguments[0];
        foreach (candidate; arguments[1 .. $]) {
            auto replaceBest = name == "max"
                ? numericCompare(">", candidate, best)
                : numericCompare("<", candidate, best);
            if (replaceBest) {
                best = candidate;
            }
        }
        return best;

    case "get":
        if (arguments.length < 2 || arguments.length > 3) {
            throw new YshTypeError("get() expects Dict, key, and optional fallback");
        }
        if ((arguments[0].kind != ValueKind.dict && arguments[0].kind != ValueKind.objectValue) ||
                arguments[1].kind != ValueKind.stringValue) {
            throw new YshTypeError("get() expects Dict or Obj and Str key");
        }
        auto found = arguments[0].kind == ValueKind.dict
            ? arguments[0].dictValue.find(arguments[1].stringValue)
            : arguments[0].objectValue.properties.find(arguments[1].stringValue);
        if (found !is null) {
            return checkedLookup(*found, mem);
        }
        return arguments.length == 3 ? arguments[2] : Value.nullValue();

    case "getVar": case "shvarGet":
        if (arguments.length != 1 ||
                arguments[0].kind != ValueKind.stringValue) {
            throw new YshTypeError(name ~ "() expects one Str argument");
        }
        return checkedLookup(mem.getVariableOrNull(arguments[0].stringValue, name == "shvarGet"), mem);

    case "setVar":
        if (arguments.length != 2 || arguments[0].kind != ValueKind.stringValue)
            throw new YshTypeError("setVar() expects a Str name and a value");
        bool global;
        if (namedArguments !is null) foreach (key, value; namedArguments) {
            if (key != "global" || value.kind != ValueKind.boolean)
                throw new YshTypeError("setVar() expects only named Bool global");
            global = value.booleanValue;
        }
        if (global) mem.setGlobal(arguments[0].stringValue, arguments[1]);
        else mem.setVar(arguments[0].stringValue, arguments[1]);
        return Value.nullValue();

    case "type":
        if (arguments.length != 1) {
            throw new YshTypeError("type() expects one argument");
        }
        return Value.str(kindName(arguments[0]));

    case "int":
        if (arguments.length != 1) {
            throw new YshTypeError("int() expects one argument");
        }
        if (arguments[0].kind == ValueKind.boolean)
            return Value.integer(arguments[0].booleanValue ? 1 : 0);
        if (arguments[0].kind == ValueKind.floating) {
            import yshd.conversion : truncateFiniteFloatToInteger;
            return Value.integer(truncateFiniteFloatToInteger(arguments[0].floatValue));
        }
        return Value.integer(convertToInt(arguments[0]));

    case "float":
        if (arguments.length != 1) {
            throw new YshTypeError("float() expects one argument");
        }
        auto floatNumber = convertToNumber(arguments[0]);
        return Value.floating(floatNumber.kind == NumericKind.integer
            ? bigintToDouble(floatNumber.integerValue)
            : floatNumber.floatValue);

    case "str":
        if (arguments.length != 1) {
            throw new YshTypeError("str() expects one argument");
        }
        return Value.str(stringify(arguments[0]));

    case "bool":
        if (arguments.length != 1) {
            throw new YshTypeError("bool() expects one argument");
        }
        return Value.boolean(toBool(arguments[0]));

    case "glob":
        if (arguments.length != 1 ||
                arguments[0].kind != ValueKind.stringValue) {
            throw new YshTypeError("glob() expects one Str pattern");
        }

        import yshd.glob : globPaths;
        Value[] matches;
        foreach (path; globPaths(arguments[0].stringValue, mem)) matches ~= Value.str(path);
        return Value.list(matches);

    case "list":
        if (arguments.length != 1) {
            throw new YshTypeError("list() expects one argument");
        }
        switch (arguments[0].kind) {
        case ValueKind.list:
            return Value.list(arguments[0].listValue.items.dup);
        case ValueKind.dict:
            Value[] keys;
            foreach (key; arguments[0].dictValue.keys()) {
                keys ~= Value.str(key);
            }
            return Value.list(keys);
        case ValueKind.rangeValue:
            Value[] items;
            for (auto i = arguments[0].rangeLower;
                    i < arguments[0].rangeUpper; ++i) {
                items ~= Value.integer(i);
            }
            return Value.list(items);
        default:
            throw new YshTypeError("list() expects List, Dict, or Range");
        }

    case "keys":
        if (arguments.length != 1 ||
                arguments[0].kind != ValueKind.dict) {
            throw new YshTypeError("keys() expects one Dict");
        }
        Value[] keyValues;
        foreach (key; arguments[0].dictValue.keys()) {
            keyValues ~= Value.str(key);
        }
        return Value.list(keyValues);

    case "values":
        if (arguments.length != 1 ||
                arguments[0].kind != ValueKind.dict) {
            throw new YshTypeError("values() expects one Dict");
        }
        return Value.list(arguments[0].dictValue.values());

    case "strcmp":
        if (arguments.length != 2 ||
                arguments[0].kind != ValueKind.stringValue ||
                arguments[1].kind != ValueKind.stringValue) {
            throw new YshTypeError("strcmp() expects two Str arguments");
        }
        return Value.integer(arguments[0].stringValue <
                arguments[1].stringValue ? -1 :
            (arguments[0].stringValue > arguments[1].stringValue ? 1 : 0));

    default:
        assert(false, "unknown builtin function");
    }
}

private long methodInt(Value value, string description) {
    if (value.kind != ValueKind.integer) throw new YshTypeError(description);
    return bigIntToLong(value.integerValue, description);
}

private string requireString(Value value, string description) {
    if (value.kind != ValueKind.stringValue) {
        throw new YshTypeError(description);
    }
    return value.stringValue;
}

private Value[] splitExact(string source, string separator, long count = -1) {
    if (separator.length == 0) {
        throw new YshTypeError("split separator cannot be empty");
    }
    if (source.length == 0) {
        return [];
    }

    Value[] result;
    size_t start;
    long used;
    while (count < 0 || used < count) {
        auto relative = source[start .. $].indexOf(separator);
        if (relative < 0) {
            break;
        }
        auto cut = start + cast(size_t)relative;
        result ~= Value.str(source[start .. cut]);
        start = cut + separator.length;
        ++used;
    }
    result ~= Value.str(source[start .. $]);
    return result;
}

private long normalizeSearchStart(long start, size_t length) {
    auto n = cast(long)length;
    return start < 0 ? (start + n < 0 ? 0 : start + n) : start;
}

private long normalizeSearchEnd(long end, size_t length) {
    auto n = cast(long)length;
    auto value = end < 0 ? end + n : end;
    if (value < 0) {
        return 0;
    }
    return value > n ? n : value;
}

private string evaluateReplacement(Value replacement, Memory mem, string dollarZero,
        string[] positional = null, YshDict variables = null, bool changePositional = false) {
    if (replacement.kind == ValueKind.stringValue) return replacement.stringValue;
    auto closure = cast(YshExpression)replacement.callableValue;
    auto previousZero = mem.argumentZero;
    auto previousArguments = mem.shellArgumentFrame;
    mem.argumentZero = dollarZero;
    if (changePositional) {
        import yshd.state : ShellArgumentFrame;
        mem.shellArgumentFrame = new ShellArgumentFrame(positional);
    }
    auto frame = mem.currentFrame;
    import yshd.state : Cell;
    Cell[string] previousCells;
    if (variables !is null) foreach (name, value; variables) {
        auto old = frame.cells.find(name);
        previousCells[name] = old is null ? null : *old;
        frame.cells.set(name, new Cell(value));
    }
    scope (exit) {
        mem.argumentZero = previousZero;
        if (changePositional) mem.shellArgumentFrame = previousArguments;
        foreach (name, cell; previousCells) {
            if (cell is null) frame.cells.remove(name);
            else frame.cells.set(name, cell);
        }
    }
    auto value = closure.eval(mem);
    if (value.kind != ValueKind.stringValue) throw new YshTypeError("Expected expr to eval to a Str");
    return value.stringValue;
}

private Value replaceString(string source, Value[] arguments, YshDict named, Memory mem) {
    if (arguments.length != 2 || named.length > (named.contains("count") ? 1 : 0))
        throw new YshTypeError("replace() expects pattern, substitution, and optional count");
    auto pattern = arguments[0];
    auto replacement = arguments[1];
    if (pattern.kind != ValueKind.stringValue && pattern.kind != ValueKind.eggexValue)
        throw new YshTypeError("Expected pattern to be Eggex or Str");
    if (replacement.kind != ValueKind.stringValue && replacement.kind != ValueKind.expressionValue)
        throw new YshTypeError("Expected substitution to be Str or Expr");
    long count = -1;
    if (auto supplied = named.find("count")) {
        if (supplied.kind != ValueKind.integer) throw new YshTypeError("count should be Int");
        count = bigIntToLong(supplied.integerValue, "count should fit Int");
    }
    if (!count) return Value.str(source);
    string result;
    size_t position;
    long replaced;
    if (pattern.kind == ValueKind.stringValue) {
        auto old = pattern.stringValue;
        // The reference evaluates a Str-pattern template once, even when
        // there are no occurrences. Eggex templates run for each match.
        auto substitution = evaluateReplacement(replacement, mem, old);
        while (count < 0 || replaced < count) {
            ptrdiff_t found = -1;
            foreach (index; position .. source.length + 1) {
                if (old.length <= source.length - index && source[index .. index + old.length] == old) {
                    found = index;
                    break;
                }
            }
            if (found < 0) break;
            result ~= source[position .. found] ~ substitution;
            position = found + old.length;
            ++replaced;
            if (!old.length) {
                if (position == source.length) break;
                result ~= source[position++];
            }
        }
    } else {
        if (source.indexOf('\0') >= 0)
            throw new StructuredError(3, "cannot replace by eggex on a string with NUL bytes", new YshDict());
        while (position < source.length && (count < 0 || replaced < count)) {
            auto match = pattern.regexValue.search(source, position, false, false);
            if (match is null) break;
            string[] positional;
            string dollarZero;
            auto variables = new YshDict();
            foreach (index, start; match.starts) {
                auto value = Value.str(start < 0 ? "" : source[start .. match.ends[index]]);
                if (index && index <= match.conversions.length && match.conversions[index - 1] !is null)
                    value = match.conversions[index - 1](value);
                auto text = stringify(value);
                if (!index) dollarZero = text;
                else {
                    positional ~= text;
                    if (index <= match.names.length && match.names[index - 1].length)
                        variables.set(match.names[index - 1], value);
                }
            }
            auto substitution = evaluateReplacement(replacement, mem, dollarZero, positional, variables, true);
            auto start = match.starts[0];
            auto end = match.ends[0];
            if (position == end)
                throw new StructuredError(3, "eggex should never match the empty string", new YshDict());
            result ~= source[position .. start] ~ substitution;
            position = end;
            ++replaced;
        }
    }
    return Value.str(result ~ source[position .. $]);
}

// The reference registers mutators under "M/name". Only -> selects this
// namespace. Check it at lookup, before evaluating any call arguments.
private bool valueMethodExists(ValueKind kind, string name, bool mutating) {
    if (mutating) {
        switch (kind) {
        case ValueKind.placeValue:
            return name == "setValue";
        case ValueKind.list:
            return name == "append" || name == "extend" || name == "pop" ||
                name == "clear" || name == "remove" || name == "insert" || name == "reverse";
        case ValueKind.dict:
            return name == "erase" || name == "clear" || name == "inc" ||
                name == "append" || name == "update";
        default:
            return false;
        }
    }
    switch (kind) {
    case ValueKind.debugFrameValue:
        return name == "toString";
    case ValueKind.matchValue:
        return name == "group" || name == "start" || name == "end";
    case ValueKind.commandValue:
        return name == "sourceCode";
    case ValueKind.procValue:
        return name == "docComment";
    case ValueKind.stringValue:
        switch (name) {
        case "startsWith":
        case "endsWith":
        case "trimStart":
        case "trimEnd":
        case "trim":
        case "split":
        case "lines":
        case "find":
        case "findLast":
        case "contains":
        case "replace":
        case "upper":
        case "lower":
        case "search":
        case "leftMatch":
            return true;
        default:
            return false;
        }
    case ValueKind.list:
        return name == "indexOf" || name == "lastIndexOf" || name == "join";
    case ValueKind.dict:
        return name == "keys" || name == "values" || name == "get";
    default:
        return false;
    }
}

private Value callValueMethod(Value receiver, string name,
        Value[] arguments, YshDict namedArguments, Memory mem) {
    auto named = namedArguments is null ? new YshDict() : namedArguments;

    final switch (receiver.kind) {
    case ValueKind.debugFrameValue:
        if (name != "toString" || arguments.length || named.length)
            throw new YshTypeError("DebugFrame.toString() expects no arguments");
        return Value.str((cast(DebugFrame)receiver.callableValue).render());
    case ValueKind.matchValue:
        if (arguments.length != 1 || named.length) throw new YshTypeError("Match method expects one argument");
        return receiver.matchValue.capture(arguments[0], name);
    case ValueKind.placeValue:
        if (name != "setValue" || arguments.length != 1 || named.length)
            throw new YshTypeError("Place.setValue() expects one argument");
        receiver.placeValue.assign(arguments[0]);
        return Value.nullValue();
    case ValueKind.commandValue:
        if (name != "sourceCode" || arguments.length || named.length)
            throw new YshTypeError("Command.sourceCode() expects no arguments");
        import yshd.program : YshCommand;
        return (cast(YshCommand)receiver.callableValue).sourceCode();
    case ValueKind.procValue:
        if (name != "docComment" || arguments.length || named.length)
            throw new YshTypeError("Proc.docComment() expects no arguments");
        import yshd.func_proc : YshProc;
        auto documentation = (cast(YshProc)receiver.callableValue).documentation;
        return documentation.present ? Value.str(documentation.text) : Value.nullValue();
    case ValueKind.stringValue:
        auto s = receiver.stringValue;

        if (name == "replace") return replaceString(s, arguments, named, mem);

        if (name == "search" || name == "leftMatch") {
            import yshd.eggex : searchEre;
            if (arguments.length != 1 || named.length > (named.contains("pos") ? 1 : 0))
                throw new YshTypeError(name ~ "() expects one pattern and optional pos");
            long position;
            if (auto pos = named.find("pos")) {
                if (pos.kind != ValueKind.integer) throw new YshTypeError("pos should be Int");
                position = bigIntToLong(pos.integerValue, "pos should fit Int");
            }
            auto pattern = arguments[0];
            import yshd.value : RegexMatch;
            RegexMatch match;
            if (pattern.kind == ValueKind.eggexValue) match = pattern.regexValue.search(s, position, name == "leftMatch");
            else if (pattern.kind == ValueKind.stringValue) match = searchEre(pattern.stringValue, 0, s, position, name == "leftMatch");
            else throw new YshTypeError("search pattern should be Eggex or Str");
            return match is null ? Value.nullValue() : Value.match(match);
        }

        if (name == "startsWith" || name == "endsWith" ||
                name == "contains") {
            if (arguments.length != 1 || named.length != 0) {
                throw new YshTypeError(name ~ "() expects one pattern");
            }
            if (name != "contains") {
                import yshd.string_methods : hasStringAffix;
                return Value.boolean(hasStringAffix(s, arguments[0], name == "endsWith"));
            }
            auto pattern = requireString(arguments[0],
                name ~ "() expects a Str argument");
            return Value.boolean(s.indexOf(pattern) >= 0);
        }

        if (name == "trimStart" || name == "trimEnd" || name == "trim") {
            if (arguments.length > 1 || named.length != 0) {
                throw new YshTypeError(name ~ "() expects zero or one Str");
            }
            import yshd.string_methods : trimStringAffixes;
            return Value.str(trimStringAffixes(s, name != "trimEnd", name != "trimStart", arguments));
        }

        if (name == "split") {
            if (arguments.length != 1) {
                throw new YshTypeError("split() expects one Str separator");
            }
            long count = -1;
            auto countValue = named.find("count");
            if (countValue !is null) {
                if (countValue.kind != ValueKind.integer)
                    throw new YshTypeError("split count should be Int");
                count = bigIntToLong(countValue.integerValue, "split count should be Int");
            }
            if (named.length > (countValue is null ? 0 : 1)) {
                throw new YshTypeError("split() got unknown named argument");
            }
            import yshd.string_methods : splitStringByPattern;
            return Value.list(splitStringByPattern(s, arguments[0], count));
        }

        if (name == "lines") {
            if (arguments.length != 0) {
                throw new YshTypeError("lines() takes no positional arguments");
            }
            string eol = "\n";
            auto eolValue = named.find("eol");
            if (eolValue !is null) {
                eol = requireString(*eolValue, "lines eol should be Str");
            }
            if (named.length > (eolValue is null ? 0 : 1)) {
                throw new YshTypeError("lines() got unknown named argument");
            }
            if (eol.length == 0) {
                throw new YshTypeError("lines eol cannot be empty");
            }
            auto parts = splitExact(s, eol);
            if (parts.length != 0 &&
                    parts[$ - 1].kind == ValueKind.stringValue &&
                    parts[$ - 1].stringValue.length == 0) {
                parts = parts[0 .. $ - 1];
            }
            return Value.list(parts);
        }

        if (name == "find" || name == "findLast") {
            if (arguments.length != 1) {
                throw new YshTypeError(name ~ "() expects one Str needle");
            }
            auto needle = requireString(arguments[0],
                name ~ "() expects a Str needle");
            long start = 0;
            long end = cast(long)s.length;
            auto startValue = named.find("start");
            if (startValue !is null) {
                start = methodInt(*startValue, name ~ " start should be Int");
            }
            auto endValue = named.find("end");
            if (endValue !is null) {
                end = methodInt(*endValue, name ~ " end should be Int");
            }
            auto knownNamed = (startValue is null ? 0 : 1) +
                (endValue is null ? 0 : 1);
            if (named.length > knownNamed) {
                throw new YshTypeError(name ~ "() got unknown named argument");
            }

            start = normalizeSearchStart(start, s.length);
            end = normalizeSearchEnd(end, s.length);
            if (start > cast(long)s.length || start > end) {
                return Value.integer(-1);
            }

            auto slice = s[cast(size_t)start .. cast(size_t)end];
            // YSH Str search uses byte offsets, including slice bounds that
            // split UTF-8. D's Unicode reverse traversal is inappropriate.
            ptrdiff_t relative = -1;
            if (needle.length <= slice.length) {
                auto limit = slice.length - needle.length;
                for (size_t i = 0; i <= limit; ++i) {
                    auto offset = name == "find" ? i : limit - i;
                    if (slice[offset .. offset + needle.length] == needle) {
                        relative = cast(ptrdiff_t)offset;
                        break;
                    }
                }
            }
            return Value.integer(relative < 0 ? -1 :
                start + cast(long)relative);
        }

        if (name == "upper" || name == "lower") {
            if (arguments.length != 0 || named.length != 0) {
                throw new YshTypeError(name ~ "() expects no arguments");
            }
            return Value.str(name == "upper" ? toUpper(s) : toLower(s));
        }

        throw new YshTypeError("unknown Str method " ~ name);

    case ValueKind.list:
        auto list = receiver.listValue;

        if (name == "append") {
            if (arguments.length != 1 || named.length != 0) {
                throw new YshTypeError("append() expects one argument");
            }
            list.items ~= arguments[0];
            return Value.nullValue();
        }
        if (name == "extend") {
            if (arguments.length != 1 ||
                    arguments[0].kind != ValueKind.list ||
                    named.length != 0) {
                throw new YshTypeError("extend() expects one List");
            }
            list.items ~= arguments[0].listValue.items;
            return Value.nullValue();
        }
        if (name == "pop") {
            if (arguments.length != 0 || named.length != 0 ||
                    list.items.length == 0) {
                throw new YshTypeError("pop() expects a non-empty List");
            }
            // Reject a forbidden result before removing the caller's item.
            auto result = checkedLookup(list.items[$ - 1], mem);
            list.items = list.items[0 .. $ - 1];
            return result;
        }
        if (name == "clear") {
            if (arguments.length != 0 || named.length != 0) {
                throw new YshTypeError("clear() expects no arguments");
            }
            list.items.length = 0;
            return Value.nullValue();
        }
        if (name == "remove") {
            if (arguments.length != 1 || named.length != 0) {
                throw new YshTypeError("remove() expects one argument");
            }
            foreach (index, item; list.items) {
                if (exactlyEqual(item, arguments[0])) {
                    list.items = list.items[0 .. index] ~
                        list.items[index + 1 .. $];
                    break;
                }
            }
            return Value.nullValue();
        }
        if (name == "insert") {
            if (arguments.length != 2 || named.length != 0) {
                throw new YshTypeError("insert() expects index and value");
            }
            auto index = methodInt(arguments[0], "insert index should be Int");
            auto n = cast(long)list.items.length;
            if (index < 0) {
                index += n;
                if (index < 0) {
                    index = 0;
                }
            }
            if (index > n) {
                index = n;
            }
            auto i = cast(size_t)index;
            list.items = list.items[0 .. i] ~ [arguments[1]] ~
                list.items[i .. $];
            return Value.nullValue();
        }
        if (name == "reverse") {
            if (arguments.length != 0 || named.length != 0) {
                throw new YshTypeError("reverse() expects no arguments");
            }
            reverse(list.items);
            return Value.nullValue();
        }
        if (name == "indexOf" || name == "lastIndexOf") {
            if (arguments.length != 1 || named.length != 0) {
                throw new YshTypeError(name ~ "() expects one argument");
            }
            if (name == "indexOf") {
                foreach (index, item; list.items) {
                    if (exactlyEqual(item, arguments[0])) {
                        return Value.integer(cast(long)index);
                    }
                }
            } else {
                for (auto index = list.items.length; index != 0; --index) {
                    if (exactlyEqual(list.items[index - 1], arguments[0])) {
                        return Value.integer(cast(long)(index - 1));
                    }
                }
            }
            return Value.integer(-1);
        }
        if (name == "join") {
            if (arguments.length > 1 || named.length != 0) {
                throw new YshTypeError("join() expects zero or one Str");
            }
            auto separator = arguments.length == 0
                ? ""
                : requireString(arguments[0], "join separator should be Str");
            string[] pieces;
            foreach (item; list.items) {
                pieces ~= stringify(item);
            }
            return Value.str(pieces.join(separator));
        }

        throw new YshTypeError("unknown List method " ~ name);

    case ValueKind.dict:
        auto dict = receiver.dictValue;

        if (name == "keys" || name == "values") {
            if (arguments.length != 0 || named.length != 0) {
                throw new YshTypeError(name ~ "() expects no arguments");
            }
            if (name == "keys") {
                Value[] keys;
                foreach (key; dict.keys()) {
                    keys ~= Value.str(key);
                }
                return Value.list(keys);
            }
            return Value.list(dict.values());
        }
        if (name == "erase") {
            if (arguments.length != 1 || named.length != 0) {
                throw new YshTypeError("erase() expects one Str key");
            }
            dict.erase(requireString(arguments[0],
                "erase() expects a Str key"));
            return Value.nullValue();
        }
        if (name == "clear") {
            if (arguments.length != 0 || named.length != 0) {
                throw new YshTypeError("clear() expects no arguments");
            }
            dict.clear();
            return Value.nullValue();
        }
        if (name == "get") {
            if (arguments.length < 1 || arguments.length > 2 ||
                    named.length != 0) {
                throw new YshTypeError("get() expects key and optional fallback");
            }
            auto key = requireString(arguments[0], "get key should be Str");
            auto fallback = arguments.length == 2
                ? arguments[1] : Value.nullValue();
            return dict.getOr(key, fallback);
        }
        if (name == "inc") {
            if (arguments.length != 2 || named.length != 0) {
                throw new YshTypeError("inc() expects key and amount");
            }
            auto key = requireString(arguments[0], "inc key should be Str");
            auto old = dict.find(key);
            auto next = old is null ? arguments[1] :
                numericBinary("+", *old, arguments[1]);
            dict.set(key, next);
            return Value.nullValue();
        }
        if (name == "append") {
            if (arguments.length != 2 || named.length != 0) {
                throw new YshTypeError("Dict append() expects key and value");
            }
            auto key = requireString(arguments[0], "append key should be Str");
            auto old = dict.find(key);
            if (old is null) {
                dict.set(key, Value.list([arguments[1]]));
            } else {
                if (old.kind != ValueKind.list) {
                    throw new YshTypeError(
                        "Dict append() requires an existing List value");
                }
                old.listValue.items ~= arguments[1];
            }
            return Value.nullValue();
        }
        if (name == "update") {
            if (arguments.length != 1 ||
                    arguments[0].kind != ValueKind.dict ||
                    named.length != 0) {
                throw new YshTypeError("update() expects one Dict");
            }
            foreach (key, value; arguments[0].dictValue) {
                dict.set(key, value);
            }
            return Value.nullValue();
        }

        throw new YshTypeError("unknown Dict method " ~ name);

    case ValueKind.nullValue:
    case ValueKind.boolean:
    case ValueKind.integer:
    case ValueKind.floating:
    case ValueKind.sliceValue:
    case ValueKind.rangeValue:
    case ValueKind.functionValue:
    case ValueKind.eggexValue:
    case ValueKind.expressionValue:
    case ValueKind.objectValue:
    case ValueKind.builtinFunctionValue:
    case ValueKind.builtinProcValue:
    case ValueKind.boundFunctionValue:
    case ValueKind.bashArrayValue:
    case ValueKind.bashAssocValue:
    case ValueKind.stdinValue:
    case ValueKind.frameValue:
        throw new YshTypeError("value has no method " ~ name);
    }
}

private Value objectAttribute(Value receiver, string name, bool mutating) {
    auto object = receiver.objectValue;
    if (!mutating) if (auto own = object.properties.find(name)) return *own;
    auto prototype = object.prototype;
    auto inherited = prototype is null ? null : prototype.find(mutating ? "M/" ~ name : name);
    if (inherited is null) throw new YshError("Attribute not found on Obj prototype: " ~ name);
    if (inherited.kind == ValueKind.functionValue || inherited.kind == ValueKind.builtinFunctionValue)
        return Value.bound(new YshBoundFunction(receiver, *inherited));
    return *inherited;
}

private class YshBoundFunction {
    Value receiver;
    Value target;
    this(Value receiver, Value target) { this.receiver = receiver; this.target = target; }
    Value invoke(Value[] arguments, YshDict named, Memory mem, SourcePosition position) {
        return invokeFunction(target, [receiver] ~ arguments, named, mem, position);
    }
}

private class YshNativeFunction {
    string name;
    this(string name) { this.name = name; }
    Value invoke(Value[] arguments, YshDict named, Memory mem, SourcePosition position) {
        // Check the actual builtin at invocation so binding or passing
        // a method before evalExpr cannot bypass the pure evaluator.
        if (name.startsWith("vm.")) mem.requireImpure("VM inspection operations");
        if (name == "vm.getFrame") {
            if (arguments.length != 2 || arguments[0].kind != ValueKind.objectValue ||
                    arguments[1].kind != ValueKind.integer || (named !is null && named.length))
                throw new YshTypeError("vm.getFrame() expects one Int index");
            return Value.frame(mem.indexedFrame(arguments[1].integerValue));
        }
        if (name == "vm.getDebugStack") {
            if (arguments.length != 1 || arguments[0].kind != ValueKind.objectValue ||
                    (named !is null && named.length))
                throw new YshTypeError("vm.getDebugStack() expects no arguments");
            import std.algorithm : min;
            Value[] frames;
            foreach (site; mem.debugStack[0 .. min(mem.visibleDebugDepth, mem.debugStack.length)])
                frames ~= Value.debugFrame(new DebugFrame(site.position));
            return Value.list(frames);
        }
        if (name == "vm.id") {
            if (arguments.length != 2 || (named !is null && named.length))
                throw new YshTypeError("vm.id() expects one value");
            Object identity;
            auto value = arguments[1];
            if (value.kind == ValueKind.list) identity = value.listValue;
            else if (value.kind == ValueKind.dict) identity = value.dictValue;
            else if (value.kind == ValueKind.objectValue) identity = value.objectValue;
            else throw new YshTypeError("id() expected List, Dict, or Obj");
            return Value.integer(cast(size_t)cast(void*)identity);
        }
        if (name == "Obj.new") {
            if (arguments.length < 1 || arguments.length > 2 || (named !is null && named.length))
                throw new YshTypeError("Obj.new() expects properties and optional prototype");
            return callBuiltinFunction("Object", [arguments.length == 2 ? arguments[1] : Value.nullValue(), arguments[0]], null, mem);
        }
        if (name == "io.evalInFrame") {
            if (arguments.length != 3 || arguments[0].kind != ValueKind.objectValue ||
                    arguments[1].kind != ValueKind.commandValue || arguments[2].kind != ValueKind.frameValue ||
                    (named !is null && named.length))
                throw new YshTypeError("io.evalInFrame() expects Command and Frame");
            import yshd.program : YshCommand;
            auto debugSite = DebugScope(mem, position);
            mem.pushFrame(arguments[2].frameValue);
            scope (exit) mem.popFrame();
            (cast(YshCommand)arguments[1].callableValue).evalInCurrentFrame(mem);
            return Value.nullValue();
        }
        if (name == "io.eval" || name == "io.evalToDict" || name == "io.evalExpr") {
            if (arguments.length != 2 || arguments[0].kind != ValueKind.objectValue)
                throw new YshTypeError(name ~ "() expects one captured value");
            auto debugSite = DebugScope(mem, position);
            if (name != "io.evalExpr") {
                if (arguments[1].kind != ValueKind.commandValue) throw new YshTypeError("io.eval() expects Command");
                import yshd.program : YshCommand;
                auto options = parseEvalOptions(named, true);
                if (name == "io.evalToDict") options.toDict = true;
                return (cast(YshCommand)arguments[1].callableValue).evalValue(mem, options);
            }
            if (arguments[1].kind != ValueKind.expressionValue) throw new YshTypeError("io.evalExpr() expects Expr");
            return (cast(YshExpression)arguments[1].callableValue).eval(mem, parseEvalOptions(named, false));
        }
        if (name == "io.captureStdout" || name == "io.captureAll") {
            if (arguments.length != 2 || arguments[0].kind != ValueKind.objectValue ||
                    arguments[1].kind != ValueKind.commandValue || (named !is null && named.length))
                throw new YshTypeError(name ~ "() expects one captured Command");
            import yshd.program : YshCommand;
            import yshd.process : captureSource;
            auto command = cast(YshCommand)arguments[1].callableValue;
            auto result = captureSource(command.source, mem,
                (string source, Memory child) { return command.eval(child); }, name == "io.captureAll");
            if (name == "io.captureAll") {
                auto properties = new YshDict();
                properties.set("stdout", Value.str(result.stdoutText));
                properties.set("stderr", Value.str(result.stderrText));
                properties.set("status", Value.integer(result.status));
                return Value.dictRef(properties);
            }
            if (result.status != 0) {
                auto properties = new YshDict();
                properties.set("status", Value.integer(result.status));
                throw new StructuredError(4, format("captureStdout(): command failed with status %s", result.status), properties);
            }
            auto output = result.stdoutText.replace("\0", "");
            while (output.length && output[$ - 1] == '\n') output = output[0 .. $ - 1];
            return Value.str(output);
        }
        if (name == "io.promptVal") {
            if (arguments.length != 2 || arguments[0].kind != ValueKind.objectValue ||
                    arguments[1].kind != ValueKind.stringValue || (named !is null && named.length))
                throw new YshTypeError("io.promptVal() expects one Str");
            auto code = arguments[1].stringValue;
            if (code.length != 1) {
                import yshd.pretty : encodeYshString;
                throw new YshTypeError("promptVal() expected a single char, got " ~ encodeYshString(code));
            }
            import yshd.prompt_eval : promptValue;
            return Value.str(promptValue(code[0], mem));
        }
        if (name == "io.glob" || name == "io.libcGlob") {
            if (arguments.length != 2 || arguments[0].kind != ValueKind.objectValue ||
                    arguments[1].kind != ValueKind.stringValue || (named !is null && named.length))
                throw new YshTypeError(name ~ "() expects one Str pattern");
            import yshd.glob : globPaths;
            Value[] paths;
            foreach (path; globPaths(arguments[1].stringValue, mem, name == "io.glob")) paths ~= Value.str(path);
            return Value.list(paths);
        }
        return callBuiltinFunction(name, arguments, named, mem);
    }
}

Value builtinFunctionValue(string name) {
    return builtinFunctionName(name) ? Value.builtin(new YshNativeFunction(name)) : Value.nullValue();
}

/// Namespace objects use the same own-property/prototype rules as user Obj
/// values. Keep them in builtin lookup, outside the user's lexical frames.
Value[string] builtinNamespaces() {
    Value[string] result;
    auto typeMethods = new YshDict();
    typeMethods.set("__index__", Value.builtin(new YshTypeIndexFunction()));
    auto typePrototype = new YshObject(null, typeMethods);
    foreach (name; ["Bool", "Int", "Float", "Str", "List", "Dict"]) {
        auto properties = new YshDict();
        properties.set("name", Value.str(name));
        result[name] = Value.object(new YshObject(typePrototype, properties));
    }
    auto objectFunctions = new YshDict();
    objectFunctions.set("name", Value.str("Obj"));
    objectFunctions.set("new", Value.builtin(new YshNativeFunction("Obj.new")));
    result["Obj"] = Value.object(new YshObject(typePrototype, objectFunctions));
    auto ioMethods = new YshDict();
    ioMethods.set("M/eval", Value.builtin(new YshNativeFunction("io.eval")));
    ioMethods.set("M/evalExpr", Value.builtin(new YshNativeFunction("io.evalExpr")));
    ioMethods.set("M/evalToDict", Value.builtin(new YshNativeFunction("io.evalToDict")));
    ioMethods.set("M/evalInFrame", Value.builtin(new YshNativeFunction("io.evalInFrame")));
    ioMethods.set("captureStdout", Value.builtin(new YshNativeFunction("io.captureStdout")));
    ioMethods.set("captureAll", Value.builtin(new YshNativeFunction("io.captureAll")));
    ioMethods.set("glob", Value.builtin(new YshNativeFunction("io.glob")));
    ioMethods.set("libcGlob", Value.builtin(new YshNativeFunction("io.libcGlob")));
    ioMethods.set("promptVal", Value.builtin(new YshNativeFunction("io.promptVal")));
    auto ioProperties = new YshDict();
    ioProperties.set("stdin", Value.stdinSource());
    result["io"] = Value.object(new YshObject(new YshObject(null, ioMethods), ioProperties));
    auto vmMethods = new YshDict();
    vmMethods.set("id", Value.builtin(new YshNativeFunction("vm.id")));
    vmMethods.set("getFrame", Value.builtin(new YshNativeFunction("vm.getFrame")));
    vmMethods.set("getDebugStack", Value.builtin(new YshNativeFunction("vm.getDebugStack")));
    result["vm"] = Value.object(new YshObject(new YshObject(null, vmMethods), new YshDict()));
    import yshd.native_io : nativeNamespace;
    result["native"] = nativeNamespace();
    return result;
}

private bool isFunction(Value value) {
    return value.kind == ValueKind.functionValue || value.kind == ValueKind.builtinFunctionValue ||
        value.kind == ValueKind.boundFunctionValue;
}

private Value invokeFunction(Value callee, Value[] arguments, YshDict named, Memory mem,
        SourcePosition position = SourcePosition.init) {
    // Check each call result, including intermediate values in a composition.
    // A bound Dict.get, for example, never goes through AttributeExpr again.
    return checkedLookup(dispatchFunction(callee, arguments, named, mem, position), mem);
}

private Value dispatchFunction(Value callee, Value[] arguments, YshDict named, Memory mem,
        SourcePosition position) {
    if (!isFunction(callee)) throw new YshTypeError("YSH expression call requires Func");
    if (auto userFunction = cast(YshFunction)callee.callableValue) {
        auto debugSite = DebugScope(mem, position);
        return userFunction.invoke(arguments, named, mem);
    }
    if (auto builtin = cast(YshNativeFunction)callee.callableValue) return builtin.invoke(arguments, named, mem, position);
    import yshd.native_io : NativeMethod;
    if (auto native = cast(NativeMethod)callee.callableValue) {
        mem.requireImpure("Native operations");
        return native.invoke(arguments, named);
    }
    if (auto typeIndex = cast(YshTypeIndexFunction)callee.callableValue) return typeIndex.invoke(arguments, named);
    if (auto boundFunction = cast(YshBoundFunction)callee.callableValue)
        return boundFunction.invoke(arguments, named, mem, position);
    if (auto bound = cast(YshBoundMethod)callee.callableValue) return bound.invoke(arguments, named, mem);
    throw new YshTypeError("Unknown callable value");
}

/// Capture the two callable values at construction. Only the first receives
/// the caller's argument list. The second gets the result as one value.
private final class ComposedFunction : YshFunction {
    private Value first_;
    private Value second_;

    this(Value first, Value second, Memory mem) {
        super("composition", [], "", mem);
        // Each leaf owns its lexical scope. Don't retain the frame that
        // assembled the pipeline as well.
        closure = null;
        moduleFrame = null;
        first_ = first;
        second_ = second;
    }

    override Value invoke(Value[] arguments, YshDict named, Memory mem) {
        // A loop can build a long chain. Visit its leaves in application
        // order without using one native stack frame per composition.
        Value[] pending = [second_];
        auto current = first_;
        for (;;) {
            while (auto group = cast(ComposedFunction)current.callableValue) {
                pending ~= group.second_;
                current = group.first_;
            }
            auto result = invokeFunction(current, arguments, named, mem);
            if (!pending.length) return result;
            current = pending[$ - 1];
            --pending.length;
            arguments = [result];
            named = null;
        }
    }
}

private class YshBoundMethod {
    private Value receiver_;
    private string name_;

    this(Value receiver, string name) {
        receiver_ = receiver;
        name_ = name;
    }

    Value invoke(Value[] arguments, YshDict namedArguments, Memory mem) {
        return callValueMethod(receiver_, name_, arguments,
            namedArguments, mem);
    }
}

private class MethodExpr : Expr {
    private Expr receiver_;
    private string name_;
    private bool mutating_;

    this(Expr receiver, string name, bool mutating) {
        receiver_ = receiver;
        name_ = name;
        mutating_ = mutating;
    }

    override Value eval(Memory mem) {
        auto receiver = receiver_.eval(mem);
        if (mutating_ && receiver.kind == ValueKind.objectValue)
            return objectAttribute(receiver, name_, true);
        if (valueMethodExists(receiver.kind, name_, mutating_)) {
            return Value.bound(new YshBoundMethod(receiver, name_));
        }
        if (mutating_) throw new YshTypeError("unknown mutating method " ~ name_);

        // As in ExprEvaluator._EvalAttribute, => prefers a builtin method,
        // then captures a lexical function. Obj properties belong to dot.
        auto target = mem.get(name_);
        if (target.kind != ValueKind.functionValue && target.kind != ValueKind.builtinFunctionValue)
            throw new YshTypeError("Fat arrow => expects method or function");
        return Value.bound(new YshBoundFunction(receiver, target));
    }
}

/// Resolve a capture converter when its Eggex is evaluated, preserving the
/// callable even if the name is rebound before _group() retrieves the match.
Value delegate(Value) resolveCaptureConversion(string name, Memory mem) {
    if (mem.getCell(name) is null && builtinFunctionName(name)) {
        return (Value argument) { return callBuiltinFunction(name, [argument], null, mem); };
    }
    auto value = mem.get(name);
    if (value.kind != ValueKind.functionValue && value.kind != ValueKind.builtinFunctionValue)
        throw new YshTypeError("Capture converter requires Func");
    return (Value argument) { return invokeFunction(value, [argument], null, mem); };
}

private class CallExpr : Expr {
    private Expr callee_;
    private ParsedArguments arguments_;
    private string source_;
    private size_t offset_;

    this(Expr callee, ParsedArguments arguments, string source, size_t offset) {
        callee_ = callee;
        arguments_ = arguments;
        source_ = source;
        offset_ = offset;
    }

    override Value eval(Memory mem) {
        string builtinName;
        if (auto variable = cast(VariableExpr)callee_) {
            auto cell = mem.getCell(variable.name_);
            if (cell is null && builtinFunctionName(variable.name_)) builtinName = variable.name_;
        }
        // Resolve the callee before evaluating arguments, which may rebind it.
        if (builtinName.length) {
            auto args = arguments_.eval(mem);
            return checkedLookup(callBuiltinFunction(builtinName, args.positional, args.named, mem), mem);
        }
        auto callee = callee_.eval(mem);
        auto args = arguments_.eval(mem);
        return invokeFunction(callee, args.positional, args.named, mem, mem.sourcePosition(source_, offset_));
    }

    /// x ▷ f(y) evaluates x, then f, then y. Keep spread and named arguments
    /// on the ordinary argument path and never evaluate x again.
    Value applyTo(Value input, Memory mem) {
        auto callee = callee_.eval(mem);
        auto args = arguments_.eval(mem);
        return invokeFunction(callee, [input] ~ args.positional, args.named, mem,
            mem.sourcePosition(source_, offset_));
    }
}

private Value evalLeftObject(Expr expression, Memory mem,
        AssignmentScope assignmentScope) {
    if (auto variable = cast(VariableExpr)expression) {
        return variable.evalLeft(mem, assignmentScope);
    }

    if (auto subscript = cast(SubscriptExpr)expression) {
        auto object = evalLeftObject(subscript.object_, mem, assignmentScope);
        auto index = subscript.index_.eval(mem);
        return subscriptGet(object, index, mem);
    }

    if (auto attribute = cast(AttributeExpr)expression) {
        auto object = evalLeftObject(attribute.object_, mem, assignmentScope);
        if (object.kind == ValueKind.objectValue) return objectAttribute(object, attribute.name_, false);
        if (object.kind != ValueKind.dict) {
            throw new YshTypeError("attribute lookup expected Dict");
        }
        auto found = object.dictValue.find(attribute.name_);
        if (found is null) {
            throw new YshError(format(
                "Dict key not found: '%s'", attribute.name_));
        }
        return *found;
    }

    throw new YshError("invalid left side for setvar/setglobal");
}

private class ScalarStringExpr : Expr {
    private Expr child_;

    this(Expr child) {
        child_ = child;
    }

    override Value eval(Memory mem) {
        return Value.str(stringify(child_.eval(mem)));
    }
}

private class ArrayStringExpr : Expr {
    private Expr child_;

    this(Expr child) {
        child_ = child;
    }

    override Value eval(Memory mem) {
        auto value = child_.eval(mem);
        if (value.kind != ValueKind.list) {
            throw new YshTypeError("@[expr] expects List");
        }

        Value[] items;
        foreach (item; value.listValue.items) {
            items ~= Value.str(stringify(item));
        }
        return Value.list(items);
    }
}

private class ListExpr : Expr {
    private Expr[] items_;
    private bool bracketed_;

    this(Expr[] items, bool bracketed = false) {
        items_ = items;
        bracketed_ = bracketed;
    }

    override Value eval(Memory mem) {
        Value[] values;
        foreach (item; items_) {
            values ~= item.eval(mem);
        }
        return Value.list(values);
    }
}

private class UnaryExpr : Expr {
    private string op_;
    private Expr child_;

    this(string op, Expr child) {
        op_ = op;
        child_ = child;
    }

    override Value eval(Memory mem) {
        auto value = child_.eval(mem);
        switch (op_) {
        case "+":
            auto number = convertToNumber(value);
            return number.kind == NumericKind.integer
                ? Value.integer(number.integerValue)
                : Value.floating(number.floatValue);
        case "-":
            auto number = convertToNumber(value);
            return number.kind == NumericKind.integer
                ? Value.integer(-number.integerValue)
                : Value.floating(-number.floatValue);
        case "not":
            return Value.boolean(!toBool(value));
        case "~":
            // Infinite-precision two's-complement identity.
            return Value.integer(-convertToInt(value) - 1);
        default:
            assert(false, "unknown unary operator");
        }
    }
}

private final class FlowExpr : BinaryExpr {
    private string source_;
    private size_t offset_;

    this(Token op, Expr left, Expr right, string source) {
        super(op.text, left, right);
        source_ = source;
        offset_ = op.offset;
    }

    private Value apply(Value left, Memory mem) {
        if (op_ == "▷") {
            if (auto call = cast(CallExpr)right_) return call.applyTo(left, mem);
            auto callee = right_.eval(mem);
            return invokeFunction(callee, [left], null, mem, mem.sourcePosition(source_, offset_));
        }
        auto right = right_.eval(mem);
        if (!isFunction(left) || !isFunction(right))
            throw new YshTypeError(op_ ~ " requires two functions");
        if (op_ == "≫") return Value.callable(new ComposedFunction(left, right, mem));
        return Value.callable(new ComposedFunction(right, left, mem));
    }

    protected override Value evaluateRight(Value left, Memory mem) {
        try {
            return apply(left, mem);
        } catch (YshError error) {
            error.locate(source_, offset_, op_.length);
            throw error;
        }
    }
}

private class BinaryExpr : Expr {
    private string op_;
    private Expr left_;
    private Expr right_;

    this(string op, Expr left, Expr right) {
        op_ = op;
        left_ = left;
        right_ = right;
    }

    override final Value eval(Memory mem) {
        // Visit the left spine iteratively. Save expressions, never their
        // values. A stage can rebind the name on the right of the next
        // pipe, and a short-circuiting operator may skip its right side.
        BinaryExpr node = this;
        BinaryExpr[] pending;
        while (auto child = cast(BinaryExpr)node.left_) {
            pending ~= node;
            node = child;
        }
        auto result = node.evaluateRight(node.left_.eval(mem), mem);
        foreach_reverse (parent; pending) result = parent.evaluateRight(result, mem);
        return result;
    }

    protected Value evaluateRight(Value left, Memory mem) {
        if (op_ == "and") {
            return toBool(left) ? right_.eval(mem) : left;
        }
        if (op_ == "or") {
            return toBool(left) ? left : right_.eval(mem);
        }

        auto right = right_.eval(mem);
        switch (op_) {
        case "×":
            return numericBinary("*", left, right);
        case "+":
        case "-":
        case "*":
        case "/":
            return numericBinary(op_, left, right);
        case "//":
        case "%":
        case "**":
        case "&":
        case "|":
        case "^":
        case "<<":
        case ">>":
            return intBinary(op_, left, right);
        case "++":
            return concat(left, right);
        default:
            assert(false, "unknown binary operator");
        }
    }
}

private class IfExpr : Expr {
    private Expr test_;
    private Expr body_;
    private Expr alternative_;

    this(Expr test, Expr body, Expr alternative) {
        test_ = test;
        body_ = body;
        alternative_ = alternative;
    }

    override Value eval(Memory mem) {
        return toBool(test_.eval(mem))
            ? body_.eval(mem)
            : alternative_.eval(mem);
    }
}

private class CompareExpr : Expr {
    private Expr left_;
    private CompareOp[] operators_;
    private Expr[] comparators_;

    this(Expr left, CompareOp[] operators, Expr[] comparators) {
        left_ = left;
        operators_ = operators;
        comparators_ = comparators;
    }

    override Value eval(Memory mem) {
        Value left = left_.eval(mem);
        foreach (index, op; operators_) {
            Value right = comparators_[index].eval(mem);
            bool result;
            final switch (op) {
            case CompareOp.less:
                result = numericCompare("<", left, right);
                break;
            case CompareOp.greater:
                result = numericCompare(">", left, right);
                break;
            case CompareOp.lessEqual:
                result = numericCompare("<=", left, right);
                break;
            case CompareOp.greaterEqual:
                result = numericCompare(">=", left, right);
                break;
            case CompareOp.exactEqual:
                result = exactlyEqual(left, right);
                break;
            case CompareOp.notExactEqual:
                result = !exactlyEqual(left, right);
                break;
            case CompareOp.approximateEqual:
                if (left.kind != ValueKind.stringValue)
                    throw new FatalRuntimeError("~== expects a string on the left");
                auto text = strip(left.stringValue);
                switch (right.kind) {
                case ValueKind.stringValue: result = text == right.stringValue; break;
                case ValueKind.boolean:
                    auto lower = toLower(text);
                    result = (lower == "true" || lower == "false") &&
                        (lower == "true") == right.booleanValue;
                    break;
                case ValueKind.integer:
                    result = looksLikeYshInt(text) && BigInt(text.replace("_", "")) == right.integerValue;
                    break;
                default: throw new FatalRuntimeError("~== expects Str, Int, or Bool on the right");
                }
                break;
            case CompareOp.regexMatch:
            case CompareOp.notRegexMatch:
                import yshd.eggex : searchEre;
                import yshd.value : RegexMatch;
                if (left.kind != ValueKind.stringValue) throw new YshTypeError("LHS of regex match must be Str");
                RegexMatch match;
                if (right.kind == ValueKind.eggexValue) match = right.regexValue.search(left.stringValue);
                else if (right.kind == ValueKind.stringValue) match = searchEre(right.stringValue, 0, left.stringValue);
                else throw new YshTypeError("RHS of regex match must be Eggex or Str");
                if (op == CompareOp.regexMatch) mem.regexMatch = match;
                result = (match !is null) == (op == CompareOp.regexMatch);
                break;
            case CompareOp.globMatch:
            case CompareOp.notGlobMatch:
                import yshd.libc_patterns : fnmatch;
                import std.string : toStringz;
                if (left.kind != ValueKind.stringValue || right.kind != ValueKind.stringValue)
                    throw new YshTypeError("Glob comparison requires two Str values");
                if (left.stringValue.indexOf('\0') >= 0 || right.stringValue.indexOf('\0') >= 0)
                    throw new YshError("Glob comparison cannot contain NUL bytes");
                result = (fnmatch(right.stringValue.toStringz(), left.stringValue.toStringz(), 0) == 0) == (op == CompareOp.globMatch);
                break;
            case CompareOp.identical:
            case CompareOp.notIdentical:
                import yshd.value : sameIdentity;
                result = sameIdentity(left, right) == (op == CompareOp.identical);
                break;
            case CompareOp.contains:
                if (right.kind != ValueKind.dict) {
                    throw new YshTypeError("RHS of 'in' should be Dict");
                }
                if (left.kind != ValueKind.stringValue) {
                    throw new YshTypeError("LHS of 'in' should be Str");
                }
                result = right.dictValue.contains(left.stringValue);
                break;
            case CompareOp.notContains:
                if (right.kind != ValueKind.dict) {
                    throw new YshTypeError("RHS of 'not in' should be Dict");
                }
                if (left.kind != ValueKind.stringValue) {
                    throw new YshTypeError("LHS of 'not in' should be Str");
                }
                result = !right.dictValue.contains(left.stringValue);
                break;
            }
            if (!result) {
                return Value.boolean(false);
            }
            left = right;
        }
        return Value.boolean(true);
    }
}

private struct ExpressionSyntaxAtoms {
    BraceWordPart[Expr] words;
    CaptureSyntaxParser capture;
}

private class Parser {
    private string source_;
    private Lexer lexer_;
    private Token current_;
    private bool validateNested_;
    private size_t lastConsumedEnd_;
    private ShellOptions options_;
    private bool retainSyntaxAtoms_;
    private CaptureBoundaries syntaxCaptures_;
    private ExpressionSyntaxAtoms syntaxAtoms_;

    private SpliceSyntax spliceSyntax_;

    this(string input, bool validateNested = false, ShellOptions options = null,
            const SpliceSyntax* spliceSyntax = null) {
        source_ = input;
        validateNested_ = validateNested;
        options_ = options;
        spliceSyntax_ = spliceSyntax !is null ? *spliceSyntax : options is null ? SpliceSyntax.init : options.spliceSyntax();
        lexer_ = new Lexer(input, false, 0, true, options);
        current_ = lexer_.next();
    }

    Expr parse(bool casePattern = false) {
        // pat_exprs takes expr, with Grease value flow and composition.
        // A range, comparison or conditional needs a grouped expression.
        Expr result = casePattern ? parsePipeline(false) : parseTest();
        if (current_.kind != TokenKind.eof) {
            throw new ParseError(format("unexpected '%s' at byte %s", current_.text, current_.offset));
        }
        return result;
    }

    private Expr rememberAtom(Expr expression, Token token) {
        if (retainSyntaxAtoms_)
            syntaxAtoms_.words[expression] = BraceWordPart(token, source_[token.offset .. lastConsumedEnd_]);
        return expression;
    }

    private void advance() {
        lastConsumedEnd_ = lexer_.offset;
        current_ = lexer_.next();
    }

    private Expr parseTest() {
        Expr body = parseOr();
        if (current_.kind == TokenKind.ifKeyword) {
            advance();
            auto condition = parseOr();
            require(TokenKind.elseKeyword, "else");
            auto alternative = parseTest();
            return new IfExpr(condition, body, alternative);
        }
        return body;
    }

    private Expr parseOr() {
        Expr left = parseAnd();
        while (current_.kind == TokenKind.orKeyword) {
            auto op = current_.text;
            advance();
            left = new BinaryExpr(op, left, parseAnd());
        }
        return left;
    }

    private Expr parseAnd() {
        Expr left = parseNot();
        while (current_.kind == TokenKind.andKeyword) {
            auto op = current_.text;
            advance();
            left = new BinaryExpr(op, left, parseNot());
        }
        return left;
    }

    private Expr parseNot() {
        if (current_.kind == TokenKind.notKeyword) {
            auto op = current_.text;
            advance();
            return new UnaryExpr(op, parseNot());
        }
        return parseComparison();
    }

    private Expr parseComparison() {
        Expr left = parsePipeline();
        CompareOp[] operators;
        Expr[] comparators;

        while (isComparison(current_.kind) || (current_.kind == TokenKind.name && current_.text == "is")) {
            if (current_.kind == TokenKind.name && current_.text == "is") {
                advance();
                bool negated = current_.kind == TokenKind.notKeyword;
                if (negated) advance();
                operators ~= negated ? CompareOp.notIdentical : CompareOp.identical;
            } else if (current_.kind == TokenKind.tilde || current_.kind == TokenKind.bang) {
                bool negated = current_.kind == TokenKind.bang;
                if (negated) { advance(); require(TokenKind.tilde, "~"); }
                else advance();
                bool glob = current_.kind == TokenKind.tilde;
                if (glob) advance();
                operators ~= glob ? (negated ? CompareOp.notGlobMatch : CompareOp.globMatch)
                    : (negated ? CompareOp.notRegexMatch : CompareOp.regexMatch);
            } else if (current_.kind == TokenKind.notKeyword) {
                advance();
                if (current_.kind != TokenKind.inKeyword) {
                    throw new ParseError(format("expected 'in' at byte %s", current_.offset));
                }
                operators ~= CompareOp.notContains;
                advance();
            } else {
                switch (current_.kind) {
                case TokenKind.less:
                    operators ~= CompareOp.less;
                    break;
                case TokenKind.greater:
                    operators ~= CompareOp.greater;
                    break;
                case TokenKind.lessEqual:
                    operators ~= CompareOp.lessEqual;
                    break;
                case TokenKind.greaterEqual:
                    operators ~= CompareOp.greaterEqual;
                    break;
                case TokenKind.tripleEqual:
                    operators ~= CompareOp.exactEqual;
                    break;
                case TokenKind.notDoubleEqual:
                    operators ~= CompareOp.notExactEqual;
                    break;
                case TokenKind.approximateEqual:
                    operators ~= CompareOp.approximateEqual;
                    break;
                case TokenKind.inKeyword:
                    operators ~= CompareOp.contains;
                    break;
                default:
                    throw new ParseError("invalid comparison operator");
                }
                advance();
            }
            comparators ~= parsePipeline();
        }

        if (operators.length == 0) {
            return left;
        }
        return new CompareExpr(left, operators, comparators);
    }

    private bool isComparison(TokenKind kind) {
        if (kind == TokenKind.bang) return lexer_.peek().kind == TokenKind.tilde;
        switch (kind) {
        case TokenKind.tilde:
        case TokenKind.less:
        case TokenKind.greater:
        case TokenKind.lessEqual:
        case TokenKind.greaterEqual:
        case TokenKind.tripleEqual:
        case TokenKind.notDoubleEqual:
        case TokenKind.approximateEqual:
        case TokenKind.inKeyword:
        case TokenKind.notKeyword:
            return true;
        default:
            return false;
        }
    }

    // A value flows through the completed function to its right. Require
    // parentheses at a change of composition direction.
    private Expr parsePipeline(bool allowRange = true) {
        Expr left = parseComposition(allowRange);
        while (current_.kind == TokenKind.valuePipe) {
            auto op = current_;
            advance();
            left = new FlowExpr(op, left, parseComposition(allowRange), source_);
        }
        return left;
    }

    private Expr parseComposition(bool allowRange) {
        Expr left = allowRange ? parseRange() : parseBitOr();
        auto direction = current_.kind;
        while (current_.kind == TokenKind.composeThen || current_.kind == TokenKind.compose) {
            auto op = current_;
            if (op.kind != direction) {
                auto error = new ParseError("Group mixed ≫ and ∘ with parentheses");
                error.locate(source_, op.offset, op.text.length);
                throw error;
            }
            advance();
            left = new FlowExpr(op, left, allowRange ? parseRange() : parseBitOr(), source_);
        }
        return left;
    }

    private Expr parseRange() {
        Expr lower = parseBitOr();
        if (current_.kind == TokenKind.dotDotLess ||
                current_.kind == TokenKind.dotDotEqual) {
            bool closed = current_.kind == TokenKind.dotDotEqual;
            advance();
            auto upper = parseBitOr();
            return new RangeExpr(lower, upper, closed);
        }
        return lower;
    }

    private Expr parseBitOr() {
        Expr left = parseBitXor();
        while (current_.kind == TokenKind.pipe) {
            advance();
            left = new BinaryExpr("|", left, parseBitXor());
        }
        return left;
    }

    private Expr parseBitXor() {
        Expr left = parseBitAnd();
        while (current_.kind == TokenKind.caret) {
            advance();
            left = new BinaryExpr("^", left, parseBitAnd());
        }
        return left;
    }

    private Expr parseBitAnd() {
        Expr left = parseShift();
        while (current_.kind == TokenKind.amp) {
            advance();
            left = new BinaryExpr("&", left, parseShift());
        }
        return left;
    }

    private Expr parseShift() {
        Expr left = parseAdditive();
        while (current_.kind == TokenKind.shiftLeft ||
                current_.kind == TokenKind.shiftRight) {
            auto op = current_.text;
            advance();
            left = new BinaryExpr(op, left, parseAdditive());
        }
        return left;
    }

    private Expr parseAdditive() {
        Expr left = parseMultiplicative();
        while (current_.kind == TokenKind.plus || current_.kind == TokenKind.minus ||
                current_.kind == TokenKind.plusPlus) {
            auto op = current_.text;
            advance();
            left = new BinaryExpr(op, left, parseMultiplicative());
        }
        return left;
    }

    private Expr parseMultiplicative() {
        Expr left = parseFactor();
        while (current_.kind == TokenKind.star || current_.kind == TokenKind.multiply ||
                current_.kind == TokenKind.slash ||
                current_.kind == TokenKind.slashSlash || current_.kind == TokenKind.percent) {
            auto op = current_.text;
            advance();
            left = new BinaryExpr(op, left, parseFactor());
        }
        return left;
    }

    // Mirrors grammar.pgen2: factor -> ('+'|'-'|'~') factor | power.
    private Expr parseFactor() {
        if (current_.kind == TokenKind.plus ||
                current_.kind == TokenKind.minus ||
                current_.kind == TokenKind.tilde) {
            auto op = current_.text;
            advance();
            return new UnaryExpr(op, parseFactor());
        }
        return parsePower();
    }

    // ysh/expr_parse.py classifies '..' as Unknown_DDot. The shared lexer
    // has already matched the longer '..<', '..=' and '...' tokens. Check
    // here so shell words such as ../lib inside a command or array stay raw.
    private void rejectRetiredRange() {
        if (current_.kind != TokenKind.dot || !source_[current_.offset .. $].startsWith("..")) return;
        auto error = new ParseError("Use ..< for half-open range, or ..= for closed range (OILS-ERR-16)");
        error.locate(source_, current_.offset, 2);
        throw error;
    }

    // Mirrors grammar.pgen2: power -> atom trailer* ['**' factor].
    private Expr parsePower() {
        const head = current_.offset;
        Expr left = parseAtom();

        while (current_.kind == TokenKind.leftBracket ||
                current_.kind == TokenKind.leftParen ||
                current_.kind == TokenKind.dot ||
                current_.kind == TokenKind.fatArrow ||
                current_.kind == TokenKind.thinArrow) {
            if (current_.kind == TokenKind.leftBracket) {
                advance();

                Expr index = parseSubscriptItem();
                if (current_.kind == TokenKind.comma) {
                    auto comma = current_;
                    Expr[] indexes = [index];
                    while (current_.kind == TokenKind.comma) {
                        advance();
                        if (current_.kind == TokenKind.rightBracket) break;
                        indexes ~= parseSubscriptItem();
                    }
                    index = new ListExpr(indexes);
                    // A multidimensional subscript is anchored by its first comma.
                    if (retainSyntaxAtoms_) syntaxAtoms_.words[index] = BraceWordPart(comma, ",");
                }

                require(TokenKind.rightBracket, "]");
                left = new SubscriptExpr(left, index);
            } else if (current_.kind == TokenKind.leftParen) {
                const offset = current_.offset;
                auto simple = cast(VariableExpr)left;
                left = new CallExpr(left, parseArguments(false, false, head,
                    simple is null ? null : simple.name_), source_, offset);
            } else {
                auto accessKind = current_.kind;
                rejectRetiredRange();
                advance();
                if (current_.kind != TokenKind.name) {
                    throw new ParseError(format(
                        "expected attribute or method name at byte %s",
                        current_.offset));
                }
                auto name = current_.text;
                advance();
                if (accessKind == TokenKind.dot) {
                    left = new AttributeExpr(left, name);
                } else {
                    left = new MethodExpr(left, name,
                        accessKind == TokenKind.thinArrow);
                }
            }
        }

        if (current_.kind == TokenKind.starStar) {
            auto op = current_.text;
            advance();
            return new BinaryExpr(op, left, parseFactor());
        }
        return left;
    }

    private Expr parseSubscriptItem() {
        Expr lower;
        if (current_.kind != TokenKind.colon) lower = parseOr();
        if (current_.kind != TokenKind.colon) return lower;
        advance();
        Expr upper;
        if (current_.kind != TokenKind.rightBracket && current_.kind != TokenKind.comma)
            upper = parseOr();
        return new SliceExpr(lower, upper);
    }

    private static bool isNamedBinder(TokenKind kind) {
        return kind == TokenKind.namedBind || kind == TokenKind.equal;
    }

    ParsedArguments parseArguments(bool allowBlock, bool deferEvaluation = false,
            size_t head = size_t.max, string owner = null) {
        auto edits = syntaxCaptures_ is null ? null : syntaxCaptures_.edits;
        const base = edits is null ? size_t.max : edits.offset(source_);
        auto site = edits is null ? null : edits.arguments(base, current_.offset, head, lastConsumedEnd_, owner);
        if (site !is null) site.deferred = deferEvaluation;
        require(deferEvaluation ? TokenKind.leftBracket : TokenKind.leftParen, deferEvaluation ? "[" : "(");
        auto arguments = new ParsedArguments();
        arguments.lazy_ = deferEvaluation;
        size_t group;
        auto closing = deferEvaluation ? TokenKind.rightBracket : TokenKind.rightParen;
        while (current_.kind != closing) {
            if (current_.kind == TokenKind.semicolon) {
                ++group;
                if (group > (allowBlock ? 2 : 1))
                    throw new ParseError("too many typed-argument groups");
                if (retainSyntaxAtoms_) arguments.syntaxSemicolons_ = group;
                if (site !is null) {
                    if (group == 1) site.needComma = false;
                    else site.insertion = base + current_.offset;
                }
                advance();
                continue;
            }
            const label = current_.offset;
            size_t valueStart = label;
            string key;
            string role = group == 2 ? "block" : "positional";
            if (site !is null && group != 2) site.needComma = true;
            if (group == 2) {
                if (arguments.block_ !is null) throw new ParseError("expected one block argument");
                arguments.block_ = parseTest();
                if (retainSyntaxAtoms_) break;
            } else if (current_.kind == TokenKind.ellipsis || current_.kind == TokenKind.spread) {
                if (deferEvaluation) throw new ParseError("Spread arguments in lazy calls are not translated");
                auto spread = current_.text;
                advance();
                role = "spread";
                valueStart = current_.offset;
                if (site !is null && group == 1) site.hasNamedSpread = true;
                auto expression = parseTest();
                arguments.items_ ~= CallArgument(expression, group == 1, false, "", spread);
            } else if (current_.kind == TokenKind.name && isNamedBinder(lexer_.peek().kind)) {
                auto name = current_.text;
                advance();
                const dedicated = current_.kind == TokenKind.namedBind;
                advance();
                role = "named";
                key = name;
                valueStart = current_.offset;
                arguments.items_ ~= CallArgument(parseTest(), true, dedicated, name);
            } else {
                if (group == 1) throw new ParseError("expected named argument");
                arguments.items_ ~= CallArgument(parseTest());
            }
            if (site !is null) {
                site.add(role, base + label, base + valueStart, base + lastConsumedEnd_, key);
                if (group < 2 && current_.kind == TokenKind.comma) site.needComma = false;
            }
            if (current_.kind == TokenKind.comma) { advance(); continue; }
            if (current_.kind != TokenKind.semicolon) break;
        }
        if (site !is null) {
            site.end = base + current_.offset + 1;
            site.namedOnly = group == 1;
            if (group < 2) site.insertion = site.end - 1;
        }
        require(closing, deferEvaluation ? "]" : ")");
        return arguments;
    }

    private Expr parseCommandFragment(char prefix) {
        import yshd.program : commandFragmentClose, parseProgram;
        const start = current_.offset + 1;
        auto close = commandFragmentClose(source_, start, options_, &spliceSyntax_);
        auto command = source_[start .. close];
        // Read the actual closer so the expression lexer pops its boundary.
        lexer_.skipScalarExpansion(close);
        current_ = lexer_.next();
        require(TokenKind.rightParen, ")");
        SyntaxNode[] children;
        if (retainSyntaxAtoms_ || validateNested_ || command.indexOf("<<") >= 0)
            parseProgram(command, ReturnMode.shell, options_, null, false, false, false, &spliceSyntax_,
                null, HereDocumentPolicy.disallow, syntaxCaptures_, retainSyntaxAtoms_ ? &children : null);
        SyntaxNode syntax;
        if (retainSyntaxAtoms_) {
            auto child = children.length ? syntaxCommandList(children) : SyntaxNode.group("command.NoOp", []);
            if (child !is null) {
                auto opening = prefix == '^' ? SyntaxNode.token("Left_CaretParen", "^(")
                    : prefix == '@' ? SyntaxNode.token("Left_AtParen", "@(")
                    : SyntaxNode.token("Left_DollarParen", "$(");
                syntax = SyntaxNode.record("CommandSub", [
                    SyntaxField("left_token", opening), SyntaxField("child", child),
                    SyntaxField("right", SyntaxNode.token("Eof_RParen", ")")),
                ]);
            }
        }
        if (prefix == '^') return new CommandClosureExpr(command, spliceSyntax_, syntax);
        return new CommandSubstitutionExpr(command, spliceSyntax_, prefix == '@', syntax);
    }

    private Expr parseAtom() {
        rejectRetiredRange();
        auto token = current_;
        switch (token.kind) {
        case TokenKind.caret:
            advance();
            if (retainSyntaxAtoms_ && current_.offset != token.offset + 1)
                throw syntaxTokenError(token, "Arith_Caret");
            if (current_.kind == TokenKind.leftBracket) {
                advance();
                return new ExpressionClosureExpr(parseGroupedExpression(TokenKind.rightBracket, "]"));
            }
            if (current_.kind == TokenKind.doubleQuoted)
                return new ExpressionClosureExpr(parseAtom(), true);
            if (current_.kind == TokenKind.leftParen)
                return parseCommandFragment('^');
            throw new ParseError("Expected [, double quote, or ( after ^");
        case TokenKind.slash:
            import yshd.eggex : parseEggex;
            // Keep the Eggex parser's tree in inspection mode, including
            // the source spelling of each boundary and repetition operator.
            SyntaxNode syntax;
            auto regex = parseEggex(source_[token.offset .. $], options_, retainSyntaxAtoms_ ? &syntax : null);
            lastConsumedEnd_ = token.offset + regex.endOffset;
            lexer_ = new Lexer(source_, false, token.offset + regex.endOffset, true, options_);
            current_ = lexer_.next();
            return new EggexExpr(regex, syntax);
        case TokenKind.amp:
            advance();
            if (current_.kind != TokenKind.name) throw new ParseError("expected variable name after &");
            auto name = current_.text;
            advance();
            // expr_to_ast.py rejects place_trailer here. Parenthesized
            // Places and ->setValue() still take ordinary trailers.
            if (current_.kind == TokenKind.dot || current_.kind == TokenKind.leftBracket) {
                auto error = new ParseError("Places in containers not implemented yet");
                error.locate(source_, current_.offset);
                throw error;
            }
            return new PlaceExpr(name);
        case TokenKind.nullKeyword:
            advance();
            return rememberAtom(new LiteralExpr(Value.nullValue()), token);
        case TokenKind.trueKeyword:
            advance();
            return rememberAtom(new LiteralExpr(Value.boolean(true)), token);
        case TokenKind.falseKeyword:
            advance();
            return rememberAtom(new LiteralExpr(Value.boolean(false)), token);
        case TokenKind.integer:
            advance();
            auto digits = token.text.replace("_", "");
            BigInt integer = 0;
            uint radix = 10;
            size_t first;
            if (digits.length > 2 && digits[0] == '0') {
                switch (digits[1]) {
                case 'b': radix = 2; first = 2; break;
                case 'o': radix = 8; first = 2; break;
                case 'x': radix = 16; first = 2; break;
                default: break;
                }
            }
            foreach (digit; digits[first .. $]) {
                uint value = digit >= '0' && digit <= '9' ? digit - '0'
                    : digit >= 'a' && digit <= 'f' ? digit - 'a' + 10 : digit - 'A' + 10;
                integer = integer * radix + value;
            }
            if (integer > BigInt(long.max)) throw new ParseError("integer constant is too large");
            return rememberAtom(new LiteralExpr(Value.integer(integer)), token);
        case TokenKind.floating:
            advance();
            return rememberAtom(new LiteralExpr(Value.floating(parseFloating(token.text.replace("_", "")))), token);
        case TokenKind.doubleQuoted:
            advance();
            if (validateNested_) {
                import yshd.program : validateDoubleQuoted;
                validateDoubleQuoted(token.text, options_, &spliceSyntax_, HereDocumentPolicy.disallow, true);
            }
            return rememberAtom(new DoubleQuotedExpr(token.text, spliceSyntax_, true), token);
        case TokenKind.stringValue:
        case TokenKind.charValue:
            // Check actual expression atoms. Eggex and shell arrays own
            // their escapes even inside a parenthesized pattern.
            if (token.kind == TokenKind.charValue) {
                auto spelling = source_[token.offset .. lexer_.offset];
                if (!characterId(spelling)) {
                    auto error = new ParseError("Invalid character literal in expression");
                    error.locate(source_, token.offset, spelling.length);
                    throw error;
                }
            }
            advance();
            return rememberAtom(new LiteralExpr(Value.str(token.text)), token);
        case TokenKind.name:
            advance();
            return new VariableExpr(token.text);
        case TokenKind.dollar:
            if (token.offset + 2 < source_.length && source_[token.offset + 1 .. token.offset + 3] == "((") {
                import yshd.arith : shellArithmeticEnd;
                auto end = shellArithmeticEnd(source_, token.offset + 1);
                auto word = source_[token.offset .. end];
                lastConsumedEnd_ = end;
                lexer_ = new Lexer(source_, false, end, true, options_);
                current_ = lexer_.next();
                if (validateNested_) {
                    import yshd.program : validateDoubleQuoted;
                    validateDoubleQuoted(word, options_, &spliceSyntax_, HereDocumentPolicy.disallow);
                }
                return new DoubleQuotedExpr(word, spliceSyntax_);
            }
            // Simple substitutions consume exactly two bytes. In particular,
            // $# must be recognized before the expression lexer sees a comment,
            // and $10 means $1 followed by an integer token rather than ${10}.
            if (token.offset + 1 < source_.length && "0123456789?!@#$*-".indexOf(source_[token.offset + 1]) >= 0) {
                auto name = source_[token.offset + 1];
                lastConsumedEnd_ = token.offset + 2;
                lexer_ = new Lexer(source_, false, lastConsumedEnd_, true, options_);
                current_ = lexer_.next();
                return rememberAtom(new ShellParameterExpr(name), token);
            }
            advance();
            if (current_.kind == TokenKind.name)
                throw new ParseError("In expressions, remove $ and use " ~ current_.text);
            if (current_.kind == TokenKind.leftBrace) {
                int depth = 1;
                advance();
                while (current_.kind != TokenKind.eof && depth) {
                    if (current_.kind == TokenKind.leftBrace) ++depth;
                    if (current_.kind == TokenKind.rightBrace) --depth;
                    if (!depth) break;
                    advance();
                }
                if (depth) throw new ParseError("Unterminated braced substitution");
                auto word = source_[token.offset .. current_.offset + 1];
                advance();
                if (validateNested_) {
                    import yshd.program : validateDoubleQuoted;
                    validateDoubleQuoted(word, options_, &spliceSyntax_, HereDocumentPolicy.disallow);
                }
                return rememberAtom(new DoubleQuotedExpr(word, spliceSyntax_), token);
            }
            if (current_.kind == TokenKind.doubleQuoted && current_.offset == token.offset + 1) {
                auto content = current_.text;
                advance();
                if (validateNested_) {
                    import yshd.program : validateDoubleQuoted;
                    validateDoubleQuoted(content, options_, &spliceSyntax_, HereDocumentPolicy.disallow, true);
                }
                return rememberAtom(new DoubleQuotedExpr(content, spliceSyntax_, true),
                    Token(TokenKind.doubleQuoted, content, token.offset));
            }
            if (current_.kind == TokenKind.leftParen) {
                if (retainSyntaxAtoms_ && current_.offset != token.offset + 1)
                    throw syntaxTokenError(token, "Expr_Dollar");
                return parseCommandFragment('$');
            }
            require(TokenKind.leftBracket, "[");
            auto scalarChild = parseGroupedExpression(TokenKind.rightBracket, "]");
            return new ScalarStringExpr(scalarChild);
        case TokenKind.at:
            advance();
            if (current_.kind == TokenKind.leftParen && current_.offset == token.offset + 1)
                return parseCommandFragment('@');
            require(TokenKind.leftBracket, "[");
            auto arrayChild = parseGroupedExpression(TokenKind.rightBracket, "]");
            return new ArrayStringExpr(arrayChild);
        case TokenKind.leftParen:
            advance();
            if (current_.kind == TokenKind.rightParen) {
                advance();
                return rememberAtom(new ListExpr([]), token);
            }
            return parseGroupedExpression(TokenKind.rightParen, ")");
        case TokenKind.leftBracket:
            return parseList();
        case TokenKind.percent:
            advance();
            if (current_.kind != TokenKind.leftParen || current_.offset != token.offset + 1)
                throw new ParseError("Expected adjacent ( after %");
            return parseShellArray(TokenKind.rightParen);
        case TokenKind.colon:
            advance();
            if (current_.kind == TokenKind.orIf) {
                advance();
                return new ShellArrayExpr("", spliceSyntax_);
            }
            if (current_.kind != TokenKind.pipe) throw new ParseError("Expected | after :");
            return parseShellArray(TokenKind.pipe);
        case TokenKind.leftBrace:
            return parseDict();
        default:
            throw new ParseError(format("expected expression at byte %s, got '%s'", token.offset, token.text));
        }
    }

    /// Both reference word-array spellings use shell word parsing and the
    /// same evaluator. Their delimiters are syntax, never executable text.
    private Expr parseShellArray(TokenKind closing) {
        auto previousStrings = lexer_.expressionStrings;
        lexer_.expressionStrings = false;
        scope (exit) lexer_.expressionStrings = previousStrings;
        advance(); // opening | or (
        auto start = current_.offset;
        int depth;
        while (current_.kind != TokenKind.eof) {
            if (current_.kind == closing && depth == 0) {
                auto words = source_[start .. current_.offset];
                lexer_.expressionStrings = previousStrings;
                advance();
                if (validateNested_) {
                    import yshd.program : validateShellWords;
                    validateShellWords(words, options_, &spliceSyntax_);
                }
                return new ShellArrayExpr(words, spliceSyntax_);
            }
            if (depth == 0 && (current_.kind == TokenKind.semicolon || current_.kind == TokenKind.pipe ||
                    current_.kind == TokenKind.orIf || current_.kind == TokenKind.andIf ||
                    current_.kind == TokenKind.rightParen || current_.kind == TokenKind.rightBracket))
                throw new ParseError("Unexpected token in word array");
            if (current_.kind == TokenKind.leftParen || current_.kind == TokenKind.leftBracket) ++depth;
            if (current_.kind == TokenKind.rightParen || current_.kind == TokenKind.rightBracket) --depth;
            advance();
        }
        throw new ParseError("unterminated shell array");
    }

    Expr parseTestList() {
        return parseGroupedExpression(TokenKind.eof, "end of expression");
    }

    private Expr parseGroupedExpression(TokenKind end, string delimiter) {
        auto start = current_;
        // Capture the spelling before parsing advances through the tuple.
        // A decoded character's byte count does not give its source length.
        const startEnd = lexer_.offset;
        auto first = parseTest();
        if (current_.kind != TokenKind.comma) {
            if (end == TokenKind.eof && current_.kind != end)
                throw new ParseError(format("unexpected '%s' at byte %s", current_.text, current_.offset));
            require(end, delimiter);
            return first;
        }
        // Distinguish the delimiter of () from an outer grouping like
        // (()), and ^[ from ^" without asking the lexer to scan ahead.
        const openingEnd = start.kind == TokenKind.leftParen || start.kind == TokenKind.caret
            ? current_.offset : startEnd;
        Expr[] items = [first];
        while (current_.kind == TokenKind.comma) {
            const comma = current_.offset;
            advance();
            if (current_.kind == end) {
                if (items.length == 1) {
                    auto error = new ParseError("Invalid trailing comma");
                    error.locate(source_, comma);
                    throw error;
                }
                break;
            }
            items ~= parseTest();
        }
        require(end, delimiter);
        auto tuple = new ListExpr(items);
        if (retainSyntaxAtoms_)
            syntaxAtoms_.words[tuple] = BraceWordPart(start, source_[start.offset .. openingEnd]);
        return tuple;
    }

    private Expr parseList() {
        require(TokenKind.leftBracket, "[");
        Expr[] items;
        if (current_.kind != TokenKind.rightBracket) {
            while (true) {
                items ~= parseTest();
                if (current_.kind != TokenKind.comma) {
                    break;
                }
                advance();
                if (current_.kind == TokenKind.rightBracket) {
                    break;
                }
            }
        }
        require(TokenKind.rightBracket, "]");
        return new ListExpr(items, true);
    }

    private Expr parseDict() {
        require(TokenKind.leftBrace, "{");
        Expr[] keys;
        Expr[] values;

        if (current_.kind != TokenKind.rightBrace) {
            while (true) {
                Expr key;
                Expr value;

                if (current_.kind == TokenKind.name) {
                    auto name = current_;
                    advance();
                    key = rememberAtom(new LiteralExpr(Value.str(name.text)), name);
                    if (current_.kind == TokenKind.colon) {
                        advance();
                        value = parseTest();
                    } else {
                        value = rememberAtom(new VariableExpr(name.text), name);
                    }
                } else if (current_.kind == TokenKind.doubleQuoted) {
                    key = parseAtom();
                    require(TokenKind.colon, ":");
                    value = parseTest();
                } else if (current_.kind == TokenKind.stringValue) {
                    auto token = current_;
                    advance();
                    key = rememberAtom(new LiteralExpr(Value.str(token.text)), token);
                    require(TokenKind.colon, ":");
                    value = parseTest();
                } else if (current_.kind == TokenKind.leftBracket) {
                    advance();
                    key = parseTest();
                    require(TokenKind.rightBracket, "]");
                    require(TokenKind.colon, ":");
                    value = parseTest();
                } else {
                    throw new ParseError(format(
                        "expected Dict key at byte %s", current_.offset));
                }

                keys ~= key;
                values ~= value;

                if (current_.kind != TokenKind.comma) {
                    break;
                }
                advance();
                if (current_.kind == TokenKind.rightBrace) {
                    break;
                }
            }
        }

        require(TokenKind.rightBrace, "}");
        return new DictExpr(keys, values);
    }

    private void require(TokenKind kind, string spelling) {
        if (current_.kind != kind) {
            throw new ParseError(format("expected '%s' at byte %s", spelling, current_.offset));
        }
        advance();
    }

    private ParseError syntaxTokenError(Token token, string id) {
        auto error = new ParseError("Syntax error in expression (near Id." ~ id ~ ")");
        error.locate(source_, token.offset, token.text.length);
        return error;
    }
}

enum AssignmentScope {
    local,
    global,
}

abstract class ResolvedPlace {
    abstract void assign(Value value);
    abstract Value read();
}

private class NameResolvedPlace : ResolvedPlace {
    private Memory mem_;
    private string name_;
    private AssignmentScope assignmentScope_;

    this(Memory mem, string name, AssignmentScope assignmentScope) {
        mem_ = mem;
        name_ = name;
        assignmentScope_ = assignmentScope;
    }

    override void assign(Value value) {
        if (assignmentScope_ == AssignmentScope.global) {
            mem_.setGlobal(name_, value);
        } else {
            mem_.setVar(name_, value);
        }
    }

    override Value read() {
        return assignmentScope_ == AssignmentScope.global
            ? mem_.getGlobal(name_) : mem_.get(name_);
    }
}

// _DoMutation and EvalAugmented write the container's own slot. An Obj
// prototype or __index__ participates only when reading a subexpression.
private class ContainerResolvedPlace : ResolvedPlace {
    private Value object_;
    private Value index_;

    this(Value object, Value index) {
        object_ = object;
        index_ = index;
    }

    private size_t itemIndex() {
        auto i = normalizeIndex(listIndex(index_), object_.listValue.length);
        if (i < 0 || i >= object_.listValue.length) throw new YshError("index out of range");
        return cast(size_t)i;
    }

    private YshDict properties() {
        if (object_.kind == ValueKind.dict) return object_.dictValue;
        if (object_.kind == ValueKind.objectValue) return object_.objectValue.properties;
        throw new YshTypeError("obj[index] expected List, Dict, or Obj");
    }

    private string propertyName() {
        if (object_.kind == ValueKind.objectValue)
            return requireString(index_, "Obj index should be Str");
        return dictKey(index_);
    }

    override Value read() {
        if (object_.kind == ValueKind.list) return object_.listValue.items[itemIndex()];
        auto props = properties();
        auto name = propertyName();
        if (auto found = props.find(name)) return *found;
        auto missing = object_.kind == ValueKind.dict ? "Dict key" : "Obj attribute";
        throw new YshError(format("%s not found: '%s'", missing, name));
    }

    override void assign(Value value) {
        if (object_.kind == ValueKind.list) object_.listValue.items[itemIndex()] = value;
        else properties().set(propertyName(), value);
    }
}

ResolvedPlace resolvePlace(string source, Memory mem,
        AssignmentScope assignmentScope = AssignmentScope.local, const SpliceSyntax* spliceSyntax = null) {
    auto optionNumbers = mem.options.pushExpression();
    scope (exit) mem.options.pop(optionNumbers);
    auto syntax = spliceSyntax is null ? mem.options.spliceSyntax() : *spliceSyntax;
    auto parser = new Parser(source, false, null, &syntax);
    auto target = parser.parse();

    if (auto variable = cast(VariableExpr)target) {
        return new NameResolvedPlace(mem, variable.name_, assignmentScope);
    }

    if (auto subscript = cast(SubscriptExpr)target) {
        auto object = evalLeftObject(
            subscript.object_, mem, assignmentScope);
        auto index = subscript.index_.eval(mem);
        // Ordinary objects require dot assignment (spec/ysh-object).
        // Validate indexing without invoking a getter on the final slot.
        if (object.kind == ValueKind.objectValue) requireIndexMethod(object.objectValue);
        return new ContainerResolvedPlace(object, index);
    }

    if (auto attribute = cast(AttributeExpr)target) {
        auto object = evalLeftObject(
            attribute.object_, mem, assignmentScope);
        return new ContainerResolvedPlace(object, Value.str(attribute.name_));
    }

    throw new YshError(
        "assignment target must be a variable, subscript, or attribute");
}

void assignPlace(string source, Value value, Memory mem,
        AssignmentScope assignmentScope = AssignmentScope.local) {
    resolvePlace(source, mem, assignmentScope).assign(value);
}

Value evaluate(string source) {
    return evaluate(source, new Memory());
}

void augmentPlace(string target, string op, string rhs, Memory mem,
        AssignmentScope assignmentScope, const SpliceSyntax* spliceSyntax = null) {
    // Resolve the target once. The RHS can change the value in that slot.
    auto place = resolvePlace(target, mem, assignmentScope, spliceSyntax);
    auto right = evaluateTestList(rhs, mem, spliceSyntax);
    auto left = place.read();
    auto result = (new BinaryExpr(op, new LiteralExpr(left), new LiteralExpr(right))).eval(mem);
    place.assign(result);
}

/// A testlist preserves the written tuple in the tree, and still yields a
/// List when evaluated. Calls and defaults keep their own comma grammar.
package void validateTestList(string source, ShellOptions options, const SpliceSyntax* spliceSyntax,
        CaptureBoundaries captures = null) {
    auto parser = new Parser(source, true, options, spliceSyntax);
    parser.syntaxCaptures_ = captures;
    parser.parseTestList();
}

/// Build the expression tree without looking up names or evaluating it.
void validateExpression(string source, ShellOptions options = null, const SpliceSyntax* spliceSyntax = null,
        bool casePattern = false, CaptureBoundaries captures = null) {
    auto parser = new Parser(source, true, options, spliceSyntax);
    parser.syntaxCaptures_ = captures;
    parser.parse(casePattern);
}

package string expressionOperatorId(string spelling) {
    string id;
    switch (spelling) {
    case "+": id = "Arith_Plus"; break;
    case "-": id = "Arith_Minus"; break;
    case "*": id = "Arith_Star"; break;
    case "×": id = "Expr_Multiply"; break;
    case "▷": id = "Expr_ValuePipe"; break;
    case "≫": id = "Expr_Then"; break;
    case "∘": id = "Expr_Compose"; break;
    case "/": id = "Arith_Slash"; break;
    case "//": id = "Expr_DSlash"; break;
    case "%": id = "Arith_Percent"; break;
    case "**": id = "Arith_DStar"; break;
    case "&": id = "Arith_Amp"; break;
    case "|": id = "Arith_Pipe"; break;
    case "^": id = "Arith_Caret"; break;
    case "~": id = "Arith_Tilde"; break;
    case "<<": id = "Arith_DLess"; break;
    case ">>": id = "Arith_DGreat"; break;
    case "++": id = "Arith_DPlus"; break;
    case "and": id = "Expr_And"; break;
    case "or": id = "Expr_Or"; break;
    case "not": id = "Expr_Not"; break;
    default: return null;
    }
    return id;
}

private SyntaxNode syntaxOperator(string spelling) {
    auto id = expressionOperatorId(spelling);
    return id.length ? SyntaxNode.token(id, spelling) : null;
}

private SyntaxNode syntaxComparison(CompareOp op) {
    final switch (op) {
    case CompareOp.less: return SyntaxNode.token("Arith_Less", "<");
    case CompareOp.greater: return SyntaxNode.token("Arith_Great", ">");
    case CompareOp.lessEqual: return SyntaxNode.token("Arith_LessEqual", "<=");
    case CompareOp.greaterEqual: return SyntaxNode.token("Arith_GreatEqual", ">=");
    case CompareOp.exactEqual: return SyntaxNode.token("Expr_TEqual", "===");
    case CompareOp.notExactEqual: return SyntaxNode.token("Expr_NotDEqual", "!==");
    case CompareOp.approximateEqual: return SyntaxNode.token("Expr_TildeDEqual", "~==");
    case CompareOp.contains: return SyntaxNode.token("Expr_In", "in");
    case CompareOp.notContains: return SyntaxNode.token("Node_NotIn", "not");
    case CompareOp.regexMatch: return SyntaxNode.token("Arith_Tilde", "~");
    case CompareOp.notRegexMatch: return SyntaxNode.token("Expr_NotTilde", "!~");
    case CompareOp.globMatch: return SyntaxNode.token("Expr_DTilde", "~~");
    case CompareOp.notGlobMatch: return SyntaxNode.token("Expr_NotDTilde", "!~~");
    case CompareOp.identical: return SyntaxNode.token("Expr_Is", "is");
    case CompareOp.notIdentical: return SyntaxNode.token("Node_IsNot", "is");
    }
}

private SyntaxNode syntaxArgument(Expr expression, string spread, ExpressionSyntaxAtoms atoms) {
    auto child = syntaxExpressionNode(expression, atoms);
    if (child is null || !spread) return child;
    return SyntaxNode.record("expr.Spread", [
        SyntaxField("left", SyntaxNode.token("Expr_Ellipsis", spread)), SyntaxField("child", child),
    ]);
}

private SyntaxNode syntaxArguments(ParsedArguments arguments, ExpressionSyntaxAtoms atoms) {
    SyntaxNode[] positional, named;
    bool interleaved;
    foreach (argument; arguments.items_) {
        auto value = syntaxArgument(argument.expression, argument.spread, atoms);
        if (value is null) return null;
        if (!argument.named) {
            interleaved |= named.length != 0;
            positional ~= value;
            continue;
        }
        SyntaxField[] field;
        if (!argument.spread) field ~= SyntaxField("name", SyntaxNode.token("Expr_Name", argument.name));
        if (argument.dedicatedBind) field ~= SyntaxField("bind", SyntaxNode.token("Expr_NamedBind", "↦"));
        field ~= SyntaxField("value", value);
        named ~= SyntaxNode.record("NamedArg", field);
    }
    auto fields = [SyntaxField("left", arguments.lazy_ ? SyntaxNode.token("Op_LBracket", "[")
        : SyntaxNode.token("Op_LParen", "(")),
        SyntaxField("pos_args", SyntaxNode.array(positional))];
    if (arguments.syntaxSemicolons_)
        fields ~= SyntaxField("semi_tok", SyntaxNode.token("Op_Semi", ";"));
    fields ~= SyntaxField("named_args", SyntaxNode.array(named));
    // Preserve the familiar ASDL shape for ordinary lists. The two
    // arrays alone cannot distinguish f(a=first(), last()) from the
    // reversed spelling, so record the order when it would be lost.
    if (interleaved) {
        SyntaxNode[] order;
        foreach (argument; arguments.items_)
            order ~= SyntaxNode.leaf(argument.named ? "named" : "pos");
        fields ~= SyntaxField("source_order", SyntaxNode.array(order));
    }
    if (arguments.syntaxSemicolons_ == 2)
        fields ~= SyntaxField("semi_tok2", SyntaxNode.token("Op_Semi", ";"));
    if (arguments.block_ !is null) {
        auto expression = syntaxExpressionNode(arguments.block_, atoms);
        if (expression is null) return null;
        fields ~= SyntaxField("block_expr", expression);
    }
    fields ~= SyntaxField("right", arguments.lazy_ ? SyntaxNode.token("Op_RBracket", "]")
        : SyntaxNode.token("Op_RParen", ")"));
    return SyntaxNode.record("ArgList", fields);
}

private SyntaxNode syntaxAttribute(Expr receiver, string name, string opId, string spelling, ExpressionSyntaxAtoms atoms) {
    auto object = syntaxExpressionNode(receiver, atoms);
    if (object is null) return null;
    return SyntaxNode.record("Attribute", [SyntaxField("obj", object),
        SyntaxField("op", SyntaxNode.token(opId, spelling)),
        SyntaxField("attr", SyntaxNode.token("Expr_Name", name)),
        SyntaxField("attr_name", SyntaxNode.leaf(name)),
        SyntaxField("ctx", SyntaxNode.leaf("expr_context.Store")),
    ]);
}

package string syntaxExpressionAtomId(BraceWordPart atom) {
    const token = atom.token;
    switch (token.kind) {
    case TokenKind.charValue:
        // The value is already decoded. Keep the escape family from the
        // source, including when all three spellings denote the same byte.
        return characterId(atom.source);
    case TokenKind.nullKeyword: return "Expr_Null";
    case TokenKind.trueKeyword: return "Expr_True";
    case TokenKind.falseKeyword: return "Expr_False";
    case TokenKind.integer:
        return token.text.startsWith("0x") ? "Expr_HexInt" : token.text.startsWith("0o") ? "Expr_OctInt" :
            token.text.startsWith("0b") ? "Expr_BinInt" : "Expr_DecInt";
    case TokenKind.floating: return "Expr_Float";
    case TokenKind.name: return "Expr_Name";
    default: return null;
    }
}

// A tuple shares its first token with the first element when that
// element retains it in the abbreviated tree. For example [1][0], 2
// shares the opening of the list literal, not the subscript bracket.
private SyntaxNode syntaxTupleStart(BraceWordPart atom, SyntaxNode first) {
    if (auto id = syntaxExpressionAtomId(atom))
        return SyntaxNode.token(id, atom.token.kind == TokenKind.charValue ? atom.source : atom.token.text);
    switch (atom.token.kind) {
    case TokenKind.comma: return SyntaxNode.token("Arith_Comma", ",");
    case TokenKind.amp: return SyntaxNode.token("Arith_Amp", "&");
    case TokenKind.leftParen:
        if (first is null || !atom.source[1 .. $].stripLeft().startsWith(")"))
            return SyntaxNode.token("Op_LParen", "(");
        break;
    case TokenKind.caret:
        if (atom.source.startsWith("^[")) return SyntaxNode.token("Left_CaretBracket", "^[");
        break;
    case TokenKind.doubleQuoted:
        if (atom.source.startsWith(`"""`)) break;
        return SyntaxNode.token("Left_DoubleQuote", `"`);
    case TokenKind.stringValue:
        if (atom.source.startsWith("'''") || atom.source.length && "rub".indexOf(atom.source[0]) >= 0) break;
        return atom.source.startsWith("'") ? SyntaxNode.token("Left_SingleQuote", "'") : null;
    default: break;
    }
    while (first !is null) {
        string next;
        switch (first.label) {
        case "expr.Binary", "expr.Compare": next = "left"; break;
        case "expr.IfExp": next = "body"; break;
        case "expr.Range": next = "lower"; break;
        case "Attribute", "Subscript": next = "obj"; break;
        case "expr.FuncCall": next = "func"; break;
        case "expr.Literal": next = "inner"; break;
        case "expr.Unary", "SingleQuoted", "DoubleQuoted", "CommandSub", "ExprSub",
                "Eggex", "expr.List", "expr.Dict", "expr.Tuple":
            auto opening = first.fields[0].value;
            opening.trackIdentity = true;
            return opening;
        default: return null;
        }
        auto fields = first.fields;
        first = null;
        foreach (field; fields) if (field.name == next) { first = field.value; break; }
    }
    return null;
}

private SyntaxNode syntaxPrefixedDoubleQuote(SyntaxNode quoted, string id, string opening) {
    SyntaxNode[] parts;
    foreach (field; quoted.fields) parts ~= field.value;
    return SyntaxNode.record("DoubleQuoted", [
        SyntaxField("left", SyntaxNode.token(id, opening)),
        SyntaxField("parts", SyntaxNode.array(parts)),
        SyntaxField("right", SyntaxNode.token("Right_DoubleQuote", `"`)),
    ]);
}

private SyntaxNode syntaxExpressionNode(Expr expr, ExpressionSyntaxAtoms atoms) {
    if (auto atom = expr in atoms.words) {
        if (auto tuple = cast(ListExpr)expr) {
            SyntaxNode[] elements;
            foreach (item; tuple.items_) elements ~= syntaxExpressionNode(item, atoms);
            if (!completeSyntax(elements)) return null;
            auto left = syntaxTupleStart(*atom, elements.length ? elements[0] : null);
            if (left is null) return null;
            return SyntaxNode.record("expr.Tuple", [SyntaxField("left", left),
                SyntaxField("elts", SyntaxNode.array(elements)), SyntaxField("ctx", SyntaxNode.leaf("expr_context.Store"))]);
        }
        if (atom.token.kind == TokenKind.name && cast(VariableExpr)expr !is null)
            return SyntaxNode.group("expr.Implicit", []);
        auto id = syntaxExpressionAtomId(*atom);
        if (id is null) {
            // Never report an unrecognized expression character as an
            // escaped shell word.
            if (atom.token.kind == TokenKind.charValue) return null;
            if (atom.token.kind == TokenKind.stringValue && atom.source.length &&
                    ("rub".indexOf(atom.source[0]) >= 0 || atom.source.startsWith("'''")))
                return syntaxPrefixedSingleQuote(*atom, true);
            if (atom.token.kind == TokenKind.doubleQuoted &&
                    (atom.source.startsWith(`$"`) || atom.source.startsWith(`"""`)))
                return syntaxFullDoubleQuote(atom.source, atoms.capture, true);
            auto word = syntaxWord([*atom], atoms.capture);
            if (word is null) return null;
            return word.fields[0].value;
        }
        return SyntaxNode.group("Const", [SyntaxNode.leaf(id), SyntaxNode.leaf("_")]);
    }
    if (auto variable = cast(VariableExpr)expr)
        return SyntaxNode.group("Var", [SyntaxNode.leaf(variable.name_)]);
    if (auto place = cast(PlaceExpr)expr) {
        // expr.Place keeps the name token, not the leading ampersand.
        // expr_to_ast.py rejects container trailers before building this node.
        return SyntaxNode.record("expr.Place", [
            SyntaxField("blame_tok", SyntaxNode.token("Expr_Name", place.name)),
            SyntaxField("var_name", SyntaxNode.leaf(place.name)),
            SyntaxField("ops", SyntaxNode.array([])),
        ]);
    }
    if (auto regex = cast(EggexExpr)expr) return regex.syntax_;
    auto scalar = cast(ScalarStringExpr)expr;
    auto array = cast(ArrayStringExpr)expr;
    if (scalar !is null || array !is null) {
        auto child = syntaxExpressionNode(scalar !is null ? scalar.child_ : array.child_, atoms);
        if (child is null) return null;
        auto left = scalar !is null ? SyntaxNode.token("Left_DollarBracket", "$[")
            : SyntaxNode.token("Left_AtBracket", "@[");
        return SyntaxNode.record("ExprSub", [SyntaxField("left", left), SyntaxField("child", child),
            SyntaxField("right", SyntaxNode.token("Op_RBracket", "]"))]);
    }
    if (auto closure = cast(CommandClosureExpr)expr) return closure.syntax_;
    if (auto substitution = cast(CommandSubstitutionExpr)expr) return substitution.syntax_;
    if (auto closure = cast(ExpressionClosureExpr)expr) {
        auto inner = syntaxExpressionNode(closure.expression, atoms);
        if (inner is null) return null;
        if (closure.quoted) inner = syntaxPrefixedDoubleQuote(inner, "Left_CaretDoubleQuote", `^"`);
        return SyntaxNode.record("expr.Literal", [SyntaxField("inner", inner)]);
    }
    if (auto unary = cast(UnaryExpr)expr) {
        auto op = syntaxOperator(unary.op_);
        auto operand = syntaxExpressionNode(unary.child_, atoms);
        if (op is null || operand is null) return null;
        return SyntaxNode.record("expr.Unary", [SyntaxField("op", op), SyntaxField("child", operand)]);
    }
    if (auto binary = cast(BinaryExpr)expr) {
        auto op = syntaxOperator(binary.op_);
        auto left = syntaxExpressionNode(binary.left_, atoms);
        auto right = syntaxExpressionNode(binary.right_, atoms);
        if (op is null || left is null || right is null) return null;
        return SyntaxNode.record("expr.Binary", [SyntaxField("op", op), SyntaxField("left", left),
            SyntaxField("right", right)]);
    }
    if (auto comparison = cast(CompareExpr)expr) {
        auto left = syntaxExpressionNode(comparison.left_, atoms);
        if (left is null) return null;
        SyntaxNode[] ops, comparators;
        foreach (index, op; comparison.operators_) {
            ops ~= syntaxComparison(op);
            comparators ~= syntaxExpressionNode(comparison.comparators_[index], atoms);
        }
        if (!completeSyntax(comparators)) return null;
        return SyntaxNode.record("expr.Compare", [SyntaxField("left", left),
            SyntaxField("ops", SyntaxNode.array(ops)), SyntaxField("comparators", SyntaxNode.array(comparators))]);
    }
    if (auto conditional = cast(IfExpr)expr) {
        auto test = syntaxExpressionNode(conditional.test_, atoms);
        auto body = syntaxExpressionNode(conditional.body_, atoms);
        auto alternative = syntaxExpressionNode(conditional.alternative_, atoms);
        if (test is null || body is null || alternative is null) return null;
        return SyntaxNode.record("expr.IfExp", [SyntaxField("test", test),
            SyntaxField("body", body), SyntaxField("orelse", alternative)]);
    }
    if (auto list = cast(ListExpr)expr) {
        if (!list.bracketed_) return null;
        SyntaxNode[] items;
        foreach (item; list.items_) items ~= syntaxExpressionNode(item, atoms);
        if (!completeSyntax(items)) return null;
        return SyntaxNode.record("expr.List", [SyntaxField("left", SyntaxNode.token("Op_LBracket", "[")),
            SyntaxField("elts", SyntaxNode.array(items)), SyntaxField("ctx", SyntaxNode.leaf("expr_context.Store"))]);
    }
    if (auto dict = cast(DictExpr)expr) {
        SyntaxNode[] keys, values;
        foreach (index, key; dict.keys_) {
            keys ~= syntaxExpressionNode(key, atoms);
            values ~= syntaxExpressionNode(dict.values_[index], atoms);
        }
        if (!completeSyntax(keys) || !completeSyntax(values)) return null;
        return SyntaxNode.record("expr.Dict", [SyntaxField("left", SyntaxNode.token("Op_LBrace", "{")),
            SyntaxField("keys", SyntaxNode.array(keys)), SyntaxField("values", SyntaxNode.array(values))]);
    }
    if (auto subscript = cast(SubscriptExpr)expr) {
        auto object = syntaxExpressionNode(subscript.object_, atoms);
        auto index = syntaxExpressionNode(subscript.index_, atoms);
        if (object is null || index is null) return null;
        return SyntaxNode.record("Subscript", [SyntaxField("left", SyntaxNode.token("Op_LBracket", "[")),
            SyntaxField("obj", object), SyntaxField("index", index)]);
    }
    if (auto slice = cast(SliceExpr)expr) {
        auto lower = syntaxExpressionNode(slice.lower_, atoms);
        auto upper = syntaxExpressionNode(slice.upper_, atoms);
        if (slice.lower_ !is null && lower is null || slice.upper_ !is null && upper is null) return null;
        SyntaxField[] fields;
        if (lower !is null) fields ~= SyntaxField("lower", lower);
        fields ~= SyntaxField("op", SyntaxNode.token("Arith_Colon", ":"));
        if (upper !is null) fields ~= SyntaxField("upper", upper);
        return SyntaxNode.record("expr.Slice", fields);
    }
    if (auto range = cast(RangeExpr)expr) {
        auto lower = syntaxExpressionNode(range.lower_, atoms);
        auto upper = syntaxExpressionNode(range.upper_, atoms);
        if (lower is null || upper is null) return null;
        auto op = range.closed_ ? SyntaxNode.token("Expr_DDotEqual", "..=") :
            SyntaxNode.token("Expr_DDotLessThan", "..<");
        return SyntaxNode.record("expr.Range", [SyntaxField("lower", lower),
            SyntaxField("op", op), SyntaxField("upper", upper)]);
    }
    if (auto attribute = cast(AttributeExpr)expr)
        return syntaxAttribute(attribute.object_, attribute.name_, "Expr_Dot", ".", atoms);
    if (auto method = cast(MethodExpr)expr)
        return method.mutating_ ? syntaxAttribute(method.receiver_, method.name_, "Expr_RArrow", "->", atoms) :
            syntaxAttribute(method.receiver_, method.name_, "Expr_RDArrow", "=>", atoms);
    if (auto call = cast(CallExpr)expr) {
        auto functionNode = syntaxExpressionNode(call.callee_, atoms);
        auto arguments = syntaxArguments(call.arguments_, atoms);
        if (functionNode is null || arguments is null) return null;
        return SyntaxNode.record("expr.FuncCall", [SyntaxField("func", functionNode), SyntaxField("args", arguments)]);
    }
    return null;
}

package enum SyntaxExpressionMode { test, testList, parameterDefault, casePattern }

package SyntaxNode parseSyntaxExpression(string source, ShellOptions options, const SpliceSyntax* spliceSyntax,
        CaptureSyntaxParser capture, SyntaxExpressionMode mode, CaptureBoundaries captures = null) {
    auto parser = new Parser(source, true, options, spliceSyntax);
    parser.retainSyntaxAtoms_ = true;
    parser.syntaxAtoms_.capture = capture;
    parser.syntaxCaptures_ = captures;
    Expr expression;
    final switch (mode) {
    case SyntaxExpressionMode.test: expression = parser.parse(); break;
    case SyntaxExpressionMode.casePattern: expression = parser.parse(true); break;
    case SyntaxExpressionMode.testList: expression = parser.parseTestList(); break;
    case SyntaxExpressionMode.parameterDefault:
        // A parameter default uses the narrower expr production. Grouped
        // comparisons and conditionals still parse as expression atoms.
        expression = parser.parseBitOr();
        if (parser.current_.kind != TokenKind.eof) {
            auto token = parser.current_;
            string id;
            switch (token.kind) {
            case TokenKind.ifKeyword: id = "Expr_If"; break;
            case TokenKind.andKeyword: id = "Expr_And"; break;
            case TokenKind.orKeyword: id = "Expr_Or"; break;
            case TokenKind.less: id = "Arith_Less"; break;
            case TokenKind.greater: id = "Arith_Great"; break;
            default: break;
            }
            if (id.length) throw parser.syntaxTokenError(token, id);
            auto error = new ParseError("Unexpected token in parameter default");
            error.locate(source, token.offset, token.text.length);
            throw error;
        }
        break;
    }
    return syntaxExpressionNode(expression, parser.syntaxAtoms_);
}

unittest {
    import yshd.program : syntaxTreeText;
    import std.exception : assertThrown;
    auto options = new ShellOptions(true);
    auto input = syntaxTreeText("read --all (&answer)", options);
    assert(input.indexOf("(expr.Place blame_tok:<Expr_Name answer> var_name:answer ops:[])") >= 0, input);
    auto tuple = syntaxTreeText("var pair = &first, &second", options);
    assert(tuple.indexOf(`left:<Arith_Amp "&">`) >= 0, tuple);
    assert(tuple.indexOf("var_name:first") >= 0 && tuple.indexOf("var_name:second") >= 0, tuple);
    assertThrown!ParseError(syntaxTreeText("read --all (&d.key)", options));
    assertThrown!ParseError(syntaxTreeText("var p = &xs[0]", options));
}

unittest {
    import yshd.program : syntaxTreeText;
    auto options = new ShellOptions(true);
    auto input = syntaxTreeText("var valid = s ~ / ⟪ 'ab' ⋆ ⟫ /", options);
    foreach (name; ["Eggex_InputStart", "Eggex_ZeroOrMore", "Eggex_InputEnd"])
        assert(input.indexOf(name) >= 0, name);
    auto line = syntaxTreeText("var re = / ⊢ digit+ ⊣ /", options);
    assert(line.indexOf("Eggex_LineStart") >= 0 && line.indexOf("Eggex_LineEnd") >= 0);
    auto ascii = syntaxTreeText("var re = / 'ab' * /", options);
    assert(ascii.indexOf(`op:<Arith_Star "*">`) >= 0);
}

/// Command collectors use the actual expression atom parser for constructs
/// with their own internal delimiters, rather than interpreting their tokens
/// as command separators (notably Eggex flags and multiline word arrays).
size_t expressionAtomEnd(string source, ShellOptions options = null, const SpliceSyntax* spliceSyntax = null) {
    auto parser = new Parser(source, true, options, spliceSyntax);
    parser.parseAtom();
    return parser.lastConsumedEnd_;
}

ParsedArguments parseTypedArguments(string source, bool validateNested = false, ShellOptions options = null,
        const SpliceSyntax* spliceSyntax = null, SyntaxNode* singleSyntax = null, SyntaxNode* argumentSyntax = null,
        CaptureSyntaxParser capture = null, CaptureBoundaries captures = null) {
    auto parser = new Parser(source, validateNested, options, spliceSyntax);
    parser.retainSyntaxAtoms_ = singleSyntax !is null || argumentSyntax !is null;
    parser.syntaxAtoms_.capture = capture;
    if (parser.retainSyntaxAtoms_ || (captures !is null && captures.edits !is null))
        parser.syntaxCaptures_ = captures;
    bool deferEvaluation = parser.current_.kind == TokenKind.leftBracket;
    auto arguments = parser.parseArguments(!deferEvaluation, deferEvaluation);
    if (parser.current_.kind != TokenKind.eof) throw new ParseError("unexpected token after typed arguments");
    if (singleSyntax !is null) *singleSyntax = syntaxExpressionNode(arguments.singleExpression(), parser.syntaxAtoms_);
    if (argumentSyntax !is null) *argumentSyntax = syntaxArguments(arguments, parser.syntaxAtoms_);
    return arguments;
}

string validateAssignmentTarget(string source, ShellOptions options = null, const SpliceSyntax* spliceSyntax = null,
        SyntaxNode* syntax = null, CaptureSyntaxParser capture = null, CaptureBoundaries captures = null) {
    auto parser = new Parser(source, true, options, spliceSyntax);
    parser.retainSyntaxAtoms_ = syntax !is null;
    parser.syntaxAtoms_.capture = capture;
    if (parser.retainSyntaxAtoms_) parser.syntaxCaptures_ = captures;
    auto target = parser.parse();
    if (auto variable = cast(VariableExpr)target) {
        if (syntax !is null) *syntax = SyntaxNode.token("Expr_Name", variable.name_);
        return variable.name_;
    }
    Expr object;
    if (auto subscript = cast(SubscriptExpr)target) object = subscript.object_;
    else if (auto attribute = cast(AttributeExpr)target) object = attribute.object_;
    else throw new ParseError("assignment target must be a variable, subscript, or attribute");
    if (syntax !is null) *syntax = syntaxExpressionNode(target, parser.syntaxAtoms_);
    // Match the retained checker's immediate-base rule; complex container
    // targets receive runtime lookup rather than invented static inference.
    if (auto variable = cast(VariableExpr)object) return variable.name_;
    return "";
}

package Value evaluateTestList(string source, Memory mem, const SpliceSyntax* spliceSyntax) {
    auto optionNumbers = mem.options.pushExpression();
    scope (exit) mem.options.pop(optionNumbers);
    auto parser = new Parser(source, false, mem.options, spliceSyntax);
    return parser.parseTestList().eval(mem);
}

Value evaluate(string source, Memory mem, const SpliceSyntax* spliceSyntax = null) {
    auto optionNumbers = mem.options.pushExpression();
    scope (exit) mem.options.pop(optionNumbers);
    auto parser = new Parser(source, false, mem.options, spliceSyntax);
    return parser.parse().eval(mem);
}

/// Only a single exact comparison receives expected/actual diagnostics.
package void assertValue(Value value, Memory mem) {
    import yshd.pretty : prettyValue, terminalWidth;
    if (value.kind == ValueKind.expressionValue) {
        auto expression = (cast(YshExpression)value.callableValue).expression;
        auto options = mem.options.pushExpression();
        scope (exit) mem.options.pop(options);
        if (auto comparison = cast(CompareExpr)expression) {
            if (comparison.operators_ == [CompareOp.exactEqual]) {
                auto expected = comparison.left_.eval(mem);
                auto actual = comparison.comparators_[0].eval(mem);
                if (exactlyEqual(expected, actual)) return;
                auto width = terminalWidth(mem.outputFile.fileno());
                mem.outputFile.writeln();
                mem.outputFile.writeln(prettyValue(expected, width, "Expected: "));
                mem.outputFile.writeln(prettyValue(actual, width, "Got:      "));
                throw new YshError("Not equal");
            }
        }
        if (!toBool(expression.eval(mem))) throw new YshError("Expression isn't true");
    } else if (!toBool(value)) {
        mem.outputFile.writeln();
        mem.outputFile.writeln(prettyValue(value, terminalWidth(mem.outputFile.fileno()), "Value isn't true: "));
        throw new YshError("assertion");
    }
}

unittest {
    import std.exception : collectException;
    import yshd.program : sourceTokenReport;
    auto options = new ShellOptions(true);
    foreach (source; ["var x = 1..4", "var x = ..4", "echo $[1..4]",
            "if (\n  x .. y\n) { echo yes }",
            "case (x) {\n  ((1 .. 3)) { echo yes }\n}",
            "proc p {\n  fork {\n    for i in (0 .. n) { echo $i }\n  }\n}"]) {
        auto error = collectException!ParseError(sourceTokenReport(source, options, "[ stdin ]", false));
        assert(error !is null && error.status == 2);
        assert(error.msg == "Use ..< for half-open range, or ..= for closed range (OILS-ERR-16)");
        assert(error.sourceSpan.length == 2);
        assert(error.sourceSpan.source.ptr + error.sourceSpan.offset == source.ptr + source.indexOf(".."));
    }
    foreach (source; ["1..<4", "1..=4", "d.key", "f(...xs)", "'..'", ":| .. ../lib |",
            "$(echo ..)", "${a:-..}"])
        validateExpression(source, options);
}

unittest {
    import yshd.value : repr;

    assert(repr(evaluate("1 + 2 * 3")) == "7");
    assert(repr(evaluate("-2 ** 2")) == "-4");
    assert(repr(evaluate("(-2) ** 2")) == "4");
    assert(repr(evaluate("7 / 2")) == "3.5");
    assert(repr(evaluate("-7 // 2")) == "-3");
    assert(repr(evaluate("-7 % 2")) == "-1");
    assert(repr(evaluate("2 ** 10")) == "1024");
    assert(repr(evaluate("'a' ++ 'b'")) == "\"ab\"");
    assert(repr(evaluate("[1, 2] ++ [3]")) == "[1, 2, 3]");
    assert(repr(evaluate("0 or 42")) == "42");
    assert(repr(evaluate("1 and 42")) == "42");
    assert(repr(evaluate("not []")) == "true");
    assert(repr(evaluate("1 < 2 < 3")) == "true");
    assert(repr(evaluate("10 if true else 20")) == "10");
    assert(repr(evaluate("10 if false else 20")) == "20");
    assert(repr(evaluate("1 if false else 2 if false else 3")) == "3");
    assert(repr(evaluate("(1, 2, 3)")) == "[1, 2, 3]");
    assert(repr(evaluate("()")) == "[]");
    assert(repr(evaluate("1 === 1")) == "true");
    assert(repr(evaluate("1 !== '1'")) == "true");
    assert(repr(evaluate("'40' + 2")) == "42");
    assert(repr(evaluate("+'3_000'")) == "3000");
    assert(repr(evaluate("0 and (1 / 0)")) == "0");
    assert(repr(evaluate("1 or (1 / 0)")) == "1");

    bool rejectedFloatEquality;
    try {
        evaluate("1.0 === 1.0");
    } catch (YshTypeError error) {
        rejectedFloatEquality = true;
    }
    assert(rejectedFloatEquality);

    bool rejectedNegativeDivisor;
    try {
        evaluate("7 % -2");
    } catch (YshError error) {
        rejectedNegativeDivisor = true;
    }
    assert(rejectedNegativeDivisor);

    auto mem = new Memory();
    mem.declareLocal("x", Value.integer(40));
    assert(repr(evaluate("x + 2", mem)) == "42");

    mem.declareLocal("name", Value.str("foo"));
    assert(repr(evaluate("{name, other: 2}", mem)) == "{\"name\": \"foo\", \"other\": 2}" ||
           repr(evaluate("{name, other: 2}", mem)) == "{\"other\": 2, \"name\": \"foo\"}");
    assert(repr(evaluate("{answer: 42}.answer", mem)) == "42");
    mem.declareLocal("key", Value.str("computed"));
    assert(repr(evaluate("{[key]: 7}['computed']", mem)) == "7");
    assert(repr(evaluate("[10, 20, 30][1]", mem)) == "20");
    assert(repr(evaluate("'answer' in {answer: 42}", mem)) == "true");
    assert(repr(evaluate("'missing' not in {answer: 42}", mem)) == "true");

    assert(repr(evaluate("1 | 2 ^ 3 & 1")) == "3");
    assert(repr(evaluate("1 << 4")) == "16");
    assert(repr(evaluate("16 >> 2")) == "4");
    assert(repr(evaluate("~0")) == "-1");
    assert(repr(evaluate("1 ..< 4")) == "1..<4");
    assert(repr(evaluate("1 ..= 3")) == "1..<4");
    assert(repr(evaluate("$[1 + 2]")) == "\"3\"");
    assert(repr(evaluate("@[[1, 2, 3]]")) == "[\"1\", \"2\", \"3\"]");

    assert(repr(evaluate("[0, 1, 2, 3][1:3]")) == "[1, 2]");
    assert(repr(evaluate("[0, 1, 2, 3][:2]")) == "[0, 1]");
    assert(repr(evaluate("[0, 1, 2, 3][2:]")) == "[2, 3]");
    assert(repr(evaluate("'abcd'[1:3]")) == "\"bc\"");
    assert(repr(evaluate("'abcd'[-1]")) == "\"d\"");

    mem.declareLocal("items", evaluate("[1, 2, 3]", mem));
    assignPlace("items[1]", Value.integer(42), mem);
    assert(repr(mem.get("items")) == "[1, 42, 3]");

    mem.declareLocal("record", evaluate("{old: 1}", mem));
    assignPlace("record.new", Value.integer(2), mem);
    assert(repr(evaluate("record.new", mem)) == "2");

    import std.exception : assertThrown;
    assertThrown!ParseError(evaluate("&record.new", mem));
    assertThrown!ParseError(evaluate("&items[0]", mem));
    assertThrown!YshTypeError(evaluate("(&record).new", mem));

    assignPlace("x", Value.integer(99), mem);
    assert(repr(evaluate("x", mem)) == "99");
}
